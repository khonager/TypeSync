/// Authentication Service
///
/// Handles user authentication via Firebase Auth including
/// login, registration, password reset, and session management.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart' as firebase;
import 'package:firedart/firedart.dart' as fd;
import 'package:firedart/auth/user_gateway.dart' as fd;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../firebase_options.dart';
import '../models/user.dart';
import 'auth_persistence_diagnostics.dart';
import 'diagnostics_service.dart';

typedef VerificationEmailRetry = ({DateTime retryAt, String message});

/// Service for managing user authentication
///
/// Provides methods for sign in, sign up, sign out, and
/// password recovery. Maintains current user state.
class AuthService extends ChangeNotifier {
  static const String customAuthDomain = 'typesync.khonager.de';
  static const String customAuthBaseUrl = 'https://$customAuthDomain';
  static const String finishSignUpPath = '/finishSignUp';
  static const String loginPath = '/login';
  static const String _pendingEmailLinkEmailKey = 'pending_email_link_email';

  final DiagnosticsService _diagnostics = DiagnosticsService.instance;
  final AuthPersistenceDiagnostics _authPersistenceDiagnostics =
      AuthPersistenceDiagnostics.instance;
  final http.Client _httpClient = http.Client();

  // Firebase Auth instance (lazy initialization)
  firebase.FirebaseAuth? _auth;
  FirebaseFirestore? _firestore;

  // Firedart instances for Linux fallback
  fd.FirebaseAuth? _fdAuth;
  StreamSubscription<firebase.User?>? _firebaseAuthSubscription;
  StreamSubscription<bool>? _firedartAuthSubscription;

  // Lazy getters for Firebase instances
  firebase.FirebaseAuth get _firebaseAuth {
    _auth ??= firebase.FirebaseAuth.instance;
    return _auth!;
  }

  FirebaseFirestore get _firebaseFirestore {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
      // On Linux, we should ideally use Firedart for Firestore too,
      // but the app currently uses cloud_firestore FirebaseFirestore type.
      // If Firebase.initializeApp worked, this might work.
      // If it didn't, this will throw.
      return FirebaseFirestore.instance;
    }
    _firestore ??= FirebaseFirestore.instance;
    return _firestore!;
  }

  fd.FirebaseAuth get _firedartAuth {
    try {
      _fdAuth ??= fd.FirebaseAuth.instance;
      return _fdAuth!;
    } catch (e) {
      // If FirebaseAuth.instance throws because it hasn't been initialized,
      // we need to handle it gracefully.
      if (kDebugMode) {
        debugPrint('Firedart FirebaseAuth instance access failed: $e');
      }
      rethrow;
    }
  }

  // Current user data
  User? _currentUser;

  // Guest mode flag
  bool _isGuestMode = false;

  // Sync enabled preference (for logged-in users)
  bool _syncEnabled = true;

  // Workspace mode preference (for logged-in users)
  bool _localOnlyMode = false;

  // Loading state
  bool _isLoading = false;

  // Initialization state (whether we've determined the initial auth state)
  bool _isInitialized = false;

  // Error state
  String? _errorMessage;
  bool _hasError = false;
  ({String userId, VerificationEmailRetry retry})? _verificationEmailRetry;
  String? _guestWorkspaceId;
  String? _pendingGuestImportWorkspaceId;
  String? _pendingEmailLinkEmail;
  bool _nativePersistenceRepairAttempted = false;

  // UUID generator for guest IDs
  final Uuid _uuid = const Uuid();

  // ===========================================
  // GETTERS
  // ===========================================

  /// Current authenticated user (null if not logged in)
  User? get currentUser => _currentUser;

  /// Whether a user is currently authenticated (including guest)
  bool get isAuthenticated => _currentUser != null;

  /// Whether the current user is a guest
  bool get isGuestMode => _isGuestMode;

  /// Whether sync is enabled (only relevant for logged-in users)
  bool get syncEnabled => _syncEnabled;

  /// Whether local-only workspace mode is enabled.
  bool get localOnlyMode => _localOnlyMode;

  /// Whether cloud sync should actively run.
  bool get effectiveSyncEnabled => _syncEnabled && !_localOnlyMode;

  /// Loading state for async operations
  bool get isLoading => _isLoading;

  /// Whether the initial auth state has been determined
  bool get isInitialized => _isInitialized;

  /// Current error message (null if no error)
  String? get errorMessage => _errorMessage;

  /// Whether there's an active error
  bool get hasError => _hasError;
  String? get guestWorkspaceId => _guestWorkspaceId;
  String? get pendingGuestImportWorkspaceId => _pendingGuestImportWorkspaceId;
  String? get pendingEmailLinkEmail => _pendingEmailLinkEmail;

  VerificationEmailRetry? get verificationEmailRetry {
    final state = _verificationEmailRetry;
    return state != null && state.userId == _currentUser?.id
        ? state.retry
        : null;
  }

  /// User ID for local storage (Firebase UID for logged-in users, guest ID for guests)
  String? get userId {
    if (_isGuestMode && _currentUser != null) {
      return _currentUser!.id;
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
      return _firedartAuth.isSignedIn ? _firedartAuth.userId : null;
    }
    return _auth?.currentUser?.uid;
  }

  /// Local storage workspace ID. When local-only mode is enabled for a logged-in
  /// user, this points to an isolated local workspace.
  String? get storageUserId {
    final uid = userId;
    if (uid == null) return null;
    if (isLoggedIn && _localOnlyMode) {
      return 'local_$uid';
    }
    return uid;
  }

  /// Whether user is logged in (not guest)
  bool get isLoggedIn => isAuthenticated && !_isGuestMode;

  // ===========================================
  // CONSTRUCTOR
  // ===========================================

  AuthService() {
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    // Preferences must be loaded before the first auth event is handled. In
    // particular, a persisted guest workspace may only be restored after
    // Firebase has finished restoring its own native session and reports that
    // there is no signed-in user.
    await _loadPreferences();

    try {
      if (Firebase.apps.isNotEmpty) {
        // Firebase documents that the first event is emitted only after native
        // credentials have been restored. Treat this stream as the single
        // source of truth instead of racing it with currentUser checks and
        // preference-loading timers.
        final authStateChanges = _firebaseAuth.authStateChanges();
        _firebaseAuthSubscription = authStateChanges.listen(
          (firebaseUser) => unawaited(_onAuthStateChanged(firebaseUser)),
          onError: _onFirebaseAuthStateError,
        );
      } else if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
        await _initializeFiredartAuth();
      } else {
        await _restoreInitialGuestOrSignedOut();
      }
    } catch (e) {
      await _restoreInitialGuestOrSignedOut();
      _diagnostics.warning(
        'AuthService',
        'AUTH_FLOW auth initialization failed: $e',
      );
      if (kDebugMode) {
        debugPrint(
          'Firebase Auth not available: ${e.toString().split(':').first}',
        );
      }
    }
  }

  /// Load preferences from SharedPreferences
  Future<void> _loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _syncEnabled = prefs.getBool('sync_enabled') ?? true;
      _localOnlyMode = prefs.getBool('local_only_mode') ?? false;
      _guestWorkspaceId = prefs.getString('guest_workspace_id');
      _pendingGuestImportWorkspaceId =
          prefs.getString('pending_guest_import_workspace_id');
      _pendingEmailLinkEmail = prefs.getString(_pendingEmailLinkEmailKey);

      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW prefs loaded syncEnabled=$_syncEnabled localOnly=$_localOnlyMode guestWorkspace=$_guestWorkspaceId pendingGuestImport=$_pendingGuestImportWorkspaceId pendingEmailLink=$_pendingEmailLinkEmail isAuthenticated=$isAuthenticated',
      );
    } catch (e) {
      debugPrint('Error loading preferences: $e');
    }
  }

  /// Save sync enabled preference
  Future<void> _saveSyncEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('sync_enabled', enabled);
      _syncEnabled = enabled;
      notifyListeners();
    } catch (e) {
      debugPrint('Error saving sync preference: $e');
    }
  }

  Future<void> _saveLocalOnlyMode(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('local_only_mode', enabled);
      _localOnlyMode = enabled;
      notifyListeners();
    } catch (e) {
      debugPrint('Error saving local-only preference: $e');
    }
  }

  // ===========================================
  // AUTHENTICATION METHODS
  // ===========================================

  /// Sign in with email and password
  ///
  /// Returns true if sign in was successful, false otherwise.
  /// Check [errorMessage] for failure details.
  Future<bool> signIn({
    required String email,
    required String password,
  }) async {
    _setLoading(true);
    _clearError();
    final previousGuestWorkspaceId = _guestWorkspaceId;
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW signIn requested email=${email.trim()} guestMode=$_isGuestMode previousGuestWorkspace=$previousGuestWorkspaceId',
    );

    try {
      // Handle Linux fallback
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
        await _firedartAuth.signIn(email.trim(), password);
        final fdUser = await _firedartAuth.getUser();

        // Load full user data from Firestore using Firedart
        _isGuestMode = false;
        await _setPendingGuestImportWorkspace(
          previousGuestWorkspaceId,
          fdUser.id,
        );
        await _clearGuestWorkspacePreference();
        await _loadUserData(fdUser.id);

        _diagnostics.info(
          'AuthService',
          'AUTH_FLOW Linux signIn completed user=${fdUser.id} storageUserId=$storageUserId pendingGuestImport=$_pendingGuestImportWorkspaceId',
        );

        _setLoading(false);
        notifyListeners();
        return true;
      }

      await _repairNativeAuthPersistenceIfNeeded();

      // Attempt Firebase sign in
      final credential = await _firebaseAuth.signInWithEmailAndPassword(
        email: email.trim(),
        password: password,
      );

      // Load user data from Firestore
      if (credential.user != null) {
        await _authPersistenceDiagnostics.markSignedIn(credential.user!.uid);
        _isGuestMode = false;
        await _setPendingGuestImportWorkspace(
          previousGuestWorkspaceId,
          credential.user!.uid,
        );
        await _clearGuestWorkspacePreference();
        await _loadUserData(credential.user!.uid);
        _diagnostics.info(
          'AuthService',
          'AUTH_FLOW signIn completed user=${credential.user!.uid} storageUserId=$storageUserId pendingGuestImport=$_pendingGuestImportWorkspaceId',
        );
      }

      _setLoading(false);
      return true;
    } on firebase.FirebaseAuthException catch (e) {
      // Handle specific Firebase auth errors
      _diagnostics.warning(
        'AuthService',
        'AUTH_FLOW signIn failed code=${e.code} message=${e.message ?? 'unknown'} email=${email.trim()}',
      );
      _setError(_mapFirebaseError(e.code));
      _setLoading(false);
      return false;
    } catch (e) {
      // Firedart errors might come here
      _diagnostics.error(
        'AuthService',
        'AUTH_FLOW signIn unexpected failure email=${email.trim()} error=$e',
      );
      _setError(
        e.toString().contains('INVALID_PASSWORD')
            ? 'Incorrect password.'
            : 'An unexpected error occurred. Please try again.',
      );
      _setLoading(false);
      return false;
    }
  }

  /// Register a new user with email and password
  ///
  /// Creates both a Firebase Auth account and a Firestore user document.
  Future<bool> register({
    required String email,
    required String password,
    String? displayName,
  }) async {
    _setLoading(true);
    _clearError();
    final previousGuestWorkspaceId = _guestWorkspaceId;
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW register requested email=${email.trim()} guestMode=$_isGuestMode previousGuestWorkspace=$previousGuestWorkspaceId',
    );

    try {
      // Handle Linux fallback
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
        await _firedartAuth.signUp(email.trim(), password);
        final fdUser = await _firedartAuth.getUser();
        _isGuestMode = false;
        await _setPendingGuestImportWorkspace(
          previousGuestWorkspaceId,
          fdUser.id,
        );
        await _clearGuestWorkspacePreference();

        // Create user object for Firestore
        final user = User(
          id: fdUser.id,
          email: email.trim(),
          displayName: displayName,
          createdAt: DateTime.now(),
          lastSignIn: DateTime.now(),
          emailVerified: true, // Firedart fallback
        );

        // Save to Firestore via Firedart
        final fdFirestore = fd.Firestore.instance;
        await fdFirestore
            .collection('users')
            .document(fdUser.id)
            .set(user.toJson());

        _currentUser = user;
        notifyListeners();

        _diagnostics.info(
          'AuthService',
          'AUTH_FLOW Linux register completed user=${fdUser.id} storageUserId=$storageUserId pendingGuestImport=$_pendingGuestImportWorkspaceId',
        );

        _setLoading(false);
        return true;
      }

      await _repairNativeAuthPersistenceIfNeeded();

      // Create Firebase Auth account
      final credential = await _firebaseAuth.createUserWithEmailAndPassword(
        email: email.trim(),
        password: password,
      );

      if (credential.user != null) {
        await _authPersistenceDiagnostics.markSignedIn(credential.user!.uid);
        _isGuestMode = false;
        await _setPendingGuestImportWorkspace(
          previousGuestWorkspaceId,
          credential.user!.uid,
        );
        await _clearGuestWorkspacePreference();
        // Update display name if provided
        if (displayName != null && displayName.isNotEmpty) {
          await credential.user!.updateDisplayName(displayName);
        }

        // Create user document in Firestore
        final user = User(
          id: credential.user!.uid,
          email: email.trim(),
          displayName: displayName,
          createdAt: DateTime.now(),
          lastSignIn: DateTime.now(),
          emailVerified: credential.user!.emailVerified,
        );

        await _firebaseFirestore
            .collection('users')
            .doc(credential.user!.uid)
            .set(user.toJson());

        _currentUser = user;
        notifyListeners();

        _diagnostics.info(
          'AuthService',
          'AUTH_FLOW register completed user=${credential.user!.uid} storageUserId=$storageUserId pendingGuestImport=$_pendingGuestImportWorkspaceId',
        );

        // Send email verification
        await resendVerificationEmail();
      }

      _setLoading(false);
      return true;
    } on firebase.FirebaseAuthException catch (e) {
      _diagnostics.warning(
        'AuthService',
        'AUTH_FLOW register failed code=${e.code} message=${e.message ?? 'unknown'} email=${email.trim()}',
      );
      _setError(_mapFirebaseError(e.code));
      _setLoading(false);
      return false;
    } catch (e) {
      _diagnostics.error(
        'AuthService',
        'AUTH_FLOW register unexpected failure email=${email.trim()} error=$e',
      );
      _setError('Registration failed. Please try again: $e');
      _setLoading(false);
      return false;
    }
  }

  /// Sign in as guest (local-only mode)
  Future<void> signInAsGuest() async {
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW signInAsGuest requested previousGuestWorkspace=$_guestWorkspaceId',
    );
    await _startGuestSession();
  }

  /// Continue without sync while keeping the current local workspace.
  Future<void> continueAsGuest({String? workspaceId}) async {
    _setLoading(true);
    _clearError();
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW continueAsGuest requested workspaceOverride=$workspaceId currentUserId=$userId storageUserId=$storageUserId guestMode=$_isGuestMode',
    );

    try {
      if (!_isGuestMode) {
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
          _firedartAuth.signOut();
        } else {
          await _firebaseAuth.signOut();
        }
        await _authPersistenceDiagnostics.markExplicitlySignedOut(
          reason: 'continue-as-guest',
        );
      }

      await _startGuestSession(workspaceId: workspaceId, setLoading: false);
    } catch (e) {
      _setError('Failed to continue in guest mode.');
      _setLoading(false);
    }
  }

  Future<void> _startGuestSession({
    String? workspaceId,
    bool setLoading = true,
    bool persistWorkspace = true,
  }) async {
    if (setLoading) {
      _setLoading(true);
      _clearError();
    }

    try {
      // Generate a guest user ID
      final guestId = workspaceId ?? 'guest_${_uuid.v4()}';

      // Create a guest user object
      _currentUser = User(
        id: guestId,
        email: 'guest@local',
        displayName: 'Guest',
        createdAt: DateTime.now(),
        lastSignIn: DateTime.now(),
        emailVerified: false,
      );

      _isGuestMode = true;
      _isInitialized = true;
      if (persistWorkspace) {
        await _saveGuestWorkspaceId(guestId);
      }
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW guest session started workspace=$guestId persistWorkspace=$persistWorkspace pendingGuestImport=$_pendingGuestImportWorkspaceId',
      );
      _setLoading(false);
      notifyListeners();
    } catch (e) {
      _setError('Failed to sign in as guest.');
      _setLoading(false);
    }
  }

  /// Toggle sync enabled/disabled (only for logged-in users)
  Future<void> setSyncEnabled(bool enabled) async {
    if (_isGuestMode) {
      // Guests can't sync anyway
      return;
    }
    await _saveSyncEnabled(enabled);
  }

  /// Toggle isolated local workspace mode for logged-in users.
  Future<void> setLocalOnlyMode(bool enabled) async {
    if (_isGuestMode) {
      return;
    }
    await _saveLocalOnlyMode(enabled);
  }

  /// Sign out the current user
  Future<void> signOut() async {
    _setLoading(true);

    try {
      if (!_isGuestMode) {
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
          _firedartAuth.signOut();
        } else {
          await _firebaseAuth.signOut();
        }
        await _authPersistenceDiagnostics.markExplicitlySignedOut(
          reason: 'user-sign-out',
        );
      }
      _currentUser = null;
      _isGuestMode = false;
      notifyListeners();
    } catch (e) {
      _setError('Sign out failed. Please try again.');
    }

    _setLoading(false);
  }

  /// Send password reset email
  Future<bool> resetPassword(String email) async {
    _setLoading(true);
    _clearError();

    try {
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW requesting password reset email',
      );
      await _postEmailFunction(
        'send_password_reset_email_http',
        {
          'email': email.trim(),
          ..._buildEmailActionPayload(
            path: loginPath,
            handleCodeInApp: false,
            queryParameters: const {'mode': 'resetPassword'},
          ),
        },
      );
      _setLoading(false);
      return true;
    } catch (e) {
      _diagnostics.error(
        'AuthService',
        'AUTH_FLOW password reset email failed: $e',
      );
      _setError(_mapEmailFunctionError(e));
      _setLoading(false);
      return false;
    }
  }

  /// Send magic link to email
  Future<bool> sendSignInLinkToEmail(String email) async {
    _setLoading(true);
    _clearError();

    try {
      final normalizedEmail = email.trim();
      await _savePendingEmailLinkEmail(normalizedEmail);
      await _postEmailFunction(
        'send_sign_in_link_email_http',
        {
          'email': normalizedEmail,
          ..._buildEmailActionPayload(
            path: finishSignUpPath,
            handleCodeInApp: true,
            queryParameters: {'email': normalizedEmail},
          ),
        },
      );

      _setLoading(false);
      return true;
    } catch (e) {
      _setError(_mapEmailFunctionError(e));
      _setLoading(false);
      return false;
    }
  }

  /// Resend email verification
  Future<bool> resendVerificationEmail() async {
    if (verificationEmailRetry?.retryAt.isAfter(DateTime.now()) ?? false) {
      return false;
    }

    final uid = _currentUser?.id;
    _setLoading(true);
    _clearError();

    try {
      final idToken = await _currentIdToken();
      if (idToken == null || idToken.isEmpty) {
        _setError('You need to be signed in to verify your email.');
        return false;
      }

      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW requesting verification email delivery',
      );

      final response = await _postEmailFunction(
        'send_verification_email_http',
        _buildEmailActionPayload(
          path: loginPath,
          handleCodeInApp: false,
          queryParameters: const {'mode': 'verifyEmail'},
        ),
        idToken: idToken,
      );
      if (response['alreadyVerified'] == true) {
        if (_currentUser?.id == uid) {
          await refreshCurrentUser();
          if (_currentUser?.id == uid && _currentUser?.emailVerified != true) {
            _setError(
              'Your email is already verified. Reopen Profile to refresh.',
            );
          }
        }
        return false;
      }

      if (uid != null) {
        _rememberVerificationEmailRetry(
          uid,
          _verificationRetrySeconds(response) ?? 60,
          'Verification email sent. Check your inbox and spam folder.',
        );
      }
      return true;
    } on _EmailFunctionException catch (e) {
      final body = _decodeFunctionBody(e.response);
      final retrySeconds = _verificationRetrySeconds(body);
      final message = body['error'];
      if (e.response.statusCode == 429 &&
          uid != null &&
          retrySeconds != null &&
          message is String &&
          message.isNotEmpty) {
        _rememberVerificationEmailRetry(uid, retrySeconds, message);
      } else if (e.response.statusCode == 401) {
        _setError('Your session expired. Please sign in again and try again.');
      } else {
        _setError(
          message is String && message.isNotEmpty
              ? _mapEmailFunctionError(e)
              : _verificationEmailSendFailed,
        );
      }
      return false;
    } catch (e) {
      _diagnostics.error(
        'AuthService',
        'AUTH_FLOW verification email delivery failed: $e',
      );
      _setError(
        _mapEmailFunctionError(e, fallback: _verificationEmailSendFailed),
      );
      return false;
    } finally {
      _setLoading(false);
    }
  }

  static const _verificationEmailSendFailed =
      "We couldn't send the verification email. Please try again.";

  int? _verificationRetrySeconds(Map<String, dynamic> body) {
    final seconds = body['retryAfterSeconds'];
    return seconds is int && seconds > 0 ? seconds : null;
  }

  void _rememberVerificationEmailRetry(
    String uid,
    int seconds,
    String message,
  ) {
    if (_currentUser?.id == uid) {
      _verificationEmailRetry = (
        userId: uid,
        retry: (
          retryAt: DateTime.now().add(Duration(seconds: seconds)),
          message: message,
        ),
      );
    }
  }

  bool isSignInLink(String emailLink) {
    if (!kIsWeb) {
      return false;
    }

    return _firebaseAuth.isSignInWithEmailLink(emailLink);
  }

  Future<bool> completeSignInWithEmailLink({
    required String email,
    String? emailLink,
  }) async {
    _setLoading(true);
    _clearError();

    try {
      final normalizedEmail = email.trim();
      final resolvedEmailLink =
          emailLink ?? (kIsWeb ? Uri.base.toString() : '');

      if (resolvedEmailLink.isEmpty || !isSignInLink(resolvedEmailLink)) {
        _setError('This sign-in link is invalid or has expired.');
        _setLoading(false);
        return false;
      }

      final previousGuestWorkspaceId = _guestWorkspaceId;
      final credential = await _firebaseAuth.signInWithEmailLink(
        email: normalizedEmail,
        emailLink: resolvedEmailLink,
      );

      if (credential.user != null) {
        await _authPersistenceDiagnostics.markSignedIn(credential.user!.uid);
        _isGuestMode = false;
        await _setPendingGuestImportWorkspace(
          previousGuestWorkspaceId,
          credential.user!.uid,
        );
        await _clearGuestWorkspacePreference();
        await _loadUserData(
          credential.user!.uid,
          firebaseUser: credential.user,
        );
      }

      await _clearPendingEmailLinkEmail();
      _setLoading(false);
      return true;
    } on firebase.FirebaseAuthException catch (e) {
      _setError(_mapFirebaseError(e.code));
      _setLoading(false);
      return false;
    } catch (e) {
      _setError('Failed to complete email sign-in. Please try again.');
      _setLoading(false);
      return false;
    }
  }

  /// Reload the authenticated user so email verification and profile data stay fresh.
  Future<bool> refreshCurrentUser() async {
    if (_currentUser == null || _isGuestMode) {
      return false;
    }

    try {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
        final fdUser = await _firedartAuth.getUser();
        await _onFiredartAuthChanged(fdUser);
        return true;
      }

      final firebaseUser = _firebaseAuth.currentUser;
      if (firebaseUser == null) {
        return false;
      }

      await firebaseUser.reload();
      final reloadedUser = _firebaseAuth.currentUser;
      if (reloadedUser == null) {
        return false;
      }

      await _loadUserData(reloadedUser.uid, firebaseUser: reloadedUser);
      return true;
    } catch (e) {
      _setError('Failed to refresh account details.');
      return false;
    }
  }

  /// Delete the authenticated account and its cloud data.
  Future<bool> deleteAccount() async {
    if (_currentUser == null || _isGuestMode) {
      _setError('No signed-in account to delete.');
      return false;
    }

    _setLoading(true);
    _clearError();

    try {
      final uid = userId;
      final idToken = await _currentIdToken();
      if (uid == null || idToken == null || idToken.isEmpty) {
        _setError('No signed-in account to delete.');
        _setLoading(false);
        return false;
      }

      // Firestore and Storage rules intentionally prevent a client from
      // deleting arbitrary data. Perform the complete cleanup in a verified
      // Cloud Function so Storage deletion cannot abort before Auth deletion.
      await _postAccountDeletionFunction(idToken);

      try {
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
          _firedartAuth.signOut();
        } else {
          await _firebaseAuth.signOut();
        }
      } catch (error) {
        // The server has already removed the account. A local sign-out failure
        // must not report the deletion itself as failed.
        _diagnostics.warning(
          'AuthService',
          'AUTH_FLOW local sign-out after account deletion failed: $error',
        );
      }
      await _authPersistenceDiagnostics.markExplicitlySignedOut(
        reason: 'account-deleted',
      );

      _currentUser = null;
      _isGuestMode = false;
      _setLoading(false);
      notifyListeners();
      return true;
    } on firebase.FirebaseAuthException catch (e) {
      _setError(_mapFirebaseError(e.code));
      _setLoading(false);
      return false;
    } catch (error) {
      final message = error.toString();
      final normalized = message.startsWith('Exception: ')
          ? message.substring('Exception: '.length)
          : message;
      if (normalized.contains('Missing bearer token') ||
          normalized.contains('Invalid auth token')) {
        _setError('Your session expired. Please sign in again and try again.');
      } else if (normalized.contains('Unable to reach')) {
        _setError(
          'Unable to reach the account service. Check your internet connection and try again.',
        );
      } else if (normalized.contains('took too long')) {
        _setError(
          'Account deletion took too long. Please check your connection and try again.',
        );
      } else {
        _setError('Failed to delete account. Please try again.');
      }
      _diagnostics.error(
        'AuthService',
        'AUTH_FLOW account deletion failed: $error',
      );
      _setLoading(false);
      return false;
    }
  }

  /// Update user profile
  Future<bool> updateProfile({
    String? displayName,
    String? photoUrl,
  }) async {
    if (_currentUser == null) return false;

    _setLoading(true);
    _clearError();

    try {
      // Handle Linux fallback
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
        final fdFirestore = fd.Firestore.instance;
        final updates = <String, dynamic>{};
        if (displayName != null) updates['displayName'] = displayName;
        if (photoUrl != null) updates['photoUrl'] = photoUrl;

        await fdFirestore
            .collection('users')
            .document(_currentUser!.id)
            .update(updates);

        // Update local user
        _currentUser = _currentUser!.copyWith(
          displayName: displayName ?? _currentUser!.displayName,
          photoUrl: photoUrl ?? _currentUser!.photoUrl,
        );

        notifyListeners();
        _setLoading(false);
        return true;
      }

      // Update Firebase Auth profile
      if (displayName != null) {
        await _firebaseAuth.currentUser?.updateDisplayName(displayName);
      }
      if (photoUrl != null) {
        await _firebaseAuth.currentUser?.updatePhotoURL(photoUrl);
      }

      // Update Firestore document
      final updates = <String, dynamic>{};
      if (displayName != null) updates['displayName'] = displayName;
      if (photoUrl != null) updates['photoUrl'] = photoUrl;

      await _firebaseFirestore
          .collection('users')
          .doc(_currentUser!.id)
          .update(updates);

      // Update local user
      _currentUser = _currentUser!.copyWith(
        displayName: displayName ?? _currentUser!.displayName,
        photoUrl: photoUrl ?? _currentUser!.photoUrl,
      );

      notifyListeners();
      _setLoading(false);
      return true;
    } catch (e) {
      _setError('Failed to update profile: $e');
      _setLoading(false);
      return false;
    }
  }

  // ===========================================
  // PRIVATE METHODS
  // ===========================================

  /// Clears an unreadable Android Firebase Auth cache before the next login.
  ///
  /// Firebase Auth 23.2.1 encrypted its Android preferences with a device-local
  /// key while Android Auto Backup could restore the encrypted preferences on
  /// another device. In that state Firebase emits an initial null user on every
  /// cold start. A native sign-out clears that damaged disk cache; the login
  /// that immediately follows can then persist a fresh session.
  Future<void> _repairNativeAuthPersistenceIfNeeded() async {
    if (_nativePersistenceRepairAttempted ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android ||
        !_authPersistenceDiagnostics.suspectedUnexpectedSignOut) {
      return;
    }

    _nativePersistenceRepairAttempted = true;
    _diagnostics.warning(
      'AuthService',
      'AUTH_FLOW repairing unreadable Android Firebase Auth persistence before sign-in',
    );

    try {
      await _firebaseAuth.signOut();
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW Android Firebase Auth persistence repair completed',
      );
    } catch (error) {
      // Do not block a valid interactive login if Firebase cannot clear an
      // already-signed-out cache. The current SDK may still replace it when
      // the new credential is persisted.
      _diagnostics.warning(
        'AuthService',
        'AUTH_FLOW Android Firebase Auth persistence repair failed: $error',
      );
    }
  }

  /// Handle auth state changes
  Future<void> _onAuthStateChanged(firebase.User? firebaseUser) async {
    _authPersistenceDiagnostics.recordNativeAuthState(firebaseUser?.uid);
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW firebase auth state changed user=${firebaseUser?.uid} guestMode=$_isGuestMode initialized=$_isInitialized',
    );
    if (firebaseUser != null) {
      await _authPersistenceDiagnostics.markSignedIn(firebaseUser.uid);
      _isGuestMode = false;
      _setCurrentUserFromFirebase(firebaseUser);
      _isInitialized = true;
      notifyListeners();

      // A real Firebase session always wins over an old guest-workspace
      // preference left by an earlier app version.
      if (_guestWorkspaceId != null) {
        await _clearGuestWorkspacePreference();
      }

      // Firebase Auth has already established the session at this point.
      // Firestore only supplies additional profile fields and must not decide
      // whether the user is authenticated.
      await _loadUserData(firebaseUser.uid, firebaseUser: firebaseUser);
    } else if (!_isGuestMode) {
      if (!_isInitialized) {
        await _restoreInitialGuestOrSignedOut();
        return;
      }

      _currentUser = null;
      _isInitialized = true;
      notifyListeners();
    }
  }

  void _onFirebaseAuthStateError(Object error, StackTrace stackTrace) {
    _diagnostics.error(
      'AuthService',
      'AUTH_FLOW Firebase auth state listener failed: $error',
    );
    if (!_isInitialized) {
      unawaited(_restoreInitialGuestOrSignedOut());
    }
  }

  Future<void> _initializeFiredartAuth() async {
    if (_firedartAuth.isSignedIn) {
      await _onFiredartAuthChanged(await _firedartAuth.getUser());
    } else {
      await _restoreInitialGuestOrSignedOut();
    }

    _firedartAuthSubscription = _firedartAuth.signInState.listen(
      (signedIn) async {
        if (signedIn) {
          await _onFiredartAuthChanged(await _firedartAuth.getUser());
        } else {
          await _onFiredartAuthChanged(null);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        _diagnostics.error(
          'AuthService',
          'AUTH_FLOW Firedart auth state listener failed: $error',
        );
      },
    );
  }

  Future<void> _restoreInitialGuestOrSignedOut() async {
    if (_isInitialized) return;

    final guestWorkspaceId = _guestWorkspaceId;
    if (guestWorkspaceId != null && guestWorkspaceId.isNotEmpty) {
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW restoring guest workspace=$guestWorkspaceId after auth initialization',
      );
      await _startGuestSession(
        workspaceId: guestWorkspaceId,
        persistWorkspace: false,
      );
      return;
    }

    _currentUser = null;
    _isGuestMode = false;
    _isInitialized = true;
    notifyListeners();
  }

  void _setCurrentUserFromFirebase(firebase.User firebaseUser) {
    final existingUser = _currentUser;
    if (existingUser != null && existingUser.id == firebaseUser.uid) {
      _currentUser = existingUser.copyWith(
        email: firebaseUser.email ?? existingUser.email,
        displayName: firebaseUser.displayName ?? existingUser.displayName,
        photoUrl: firebaseUser.photoURL ?? existingUser.photoUrl,
        emailVerified: firebaseUser.emailVerified,
        lastSignIn: DateTime.now(),
      );
      return;
    }

    _currentUser = User(
      id: firebaseUser.uid,
      email: firebaseUser.email ?? '',
      displayName: firebaseUser.displayName,
      photoUrl: firebaseUser.photoURL,
      createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
      lastSignIn: firebaseUser.metadata.lastSignInTime ?? DateTime.now(),
      emailVerified: firebaseUser.emailVerified,
    );
  }

  /// Load user data from Firestore
  Future<void> _loadUserData(String uid, {firebase.User? firebaseUser}) async {
    try {
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW loading user data uid=$uid platform=${defaultTargetPlatform.name}',
      );
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
        final fdFirestore = fd.Firestore.instance;
        final doc = await fdFirestore.collection('users').document(uid).get();

        if (doc.map.isNotEmpty) {
          _currentUser = User.fromJson(doc.map);

          // Update last sign in
          await fdFirestore.collection('users').document(uid).update({
            'lastSignIn': DateTime.now().toIso8601String(),
          });
        } else {
          // Create user document if it doesn't exist
          final fdUser = await _firedartAuth.getUser();
          final user = User(
            id: uid,
            email: fdUser.email!,
            displayName: fdUser.displayName,
            createdAt: DateTime.now(),
            lastSignIn: DateTime.now(),
            emailVerified: true,
          );

          await fdFirestore
              .collection('users')
              .document(uid)
              .set(user.toJson());
          _currentUser = user;
        }
      } else {
        final doc = await _firebaseFirestore.collection('users').doc(uid).get();
        final activeFirebaseUser = firebaseUser ?? _firebaseAuth.currentUser;

        if (doc.exists) {
          final firestoreUser = User.fromJson(doc.data()!);
          final emailVerified =
              activeFirebaseUser?.emailVerified ?? firestoreUser.emailVerified;

          _currentUser = firestoreUser.copyWith(
            email: activeFirebaseUser?.email ?? firestoreUser.email,
            displayName:
                activeFirebaseUser?.displayName ?? firestoreUser.displayName,
            photoUrl: activeFirebaseUser?.photoURL ?? firestoreUser.photoUrl,
            emailVerified: emailVerified,
          );

          // Update last sign in
          await _firebaseFirestore.collection('users').doc(uid).update({
            'lastSignIn': DateTime.now().toIso8601String(),
            'emailVerified': emailVerified,
            'email': activeFirebaseUser?.email ?? firestoreUser.email,
            'displayName':
                activeFirebaseUser?.displayName ?? firestoreUser.displayName,
            'photoUrl': activeFirebaseUser?.photoURL ?? firestoreUser.photoUrl,
          });
        } else {
          // Create user document if it doesn't exist (e.g., after auth migration)
          final firebaseUser = activeFirebaseUser!;
          final user = User(
            id: uid,
            email: firebaseUser.email!,
            displayName: firebaseUser.displayName,
            photoUrl: firebaseUser.photoURL,
            createdAt: DateTime.now(),
            lastSignIn: DateTime.now(),
            emailVerified: firebaseUser.emailVerified,
          );

          await _firebaseFirestore
              .collection('users')
              .doc(uid)
              .set(user.toJson());
          _currentUser = user;
        }
      }

      notifyListeners();
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW user data loaded uid=$uid currentUser=${_currentUser?.id} storageUserId=$storageUserId guestMode=$_isGuestMode',
      );
    } catch (e) {
      _diagnostics.warning(
        'AuthService',
        'AUTH_FLOW profile enrichment failed uid=$uid; keeping Firebase session: $e',
      );
      debugPrint('Error loading user data: $e');
    }
  }

  Future<void> _onFiredartAuthChanged(fd.User? fdUser) async {
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW firedart auth state changed user=${fdUser?.id} guestMode=$_isGuestMode initialized=$_isInitialized',
    );
    if (fdUser != null && !_isGuestMode) {
      _currentUser = User(
        id: fdUser.id,
        email: fdUser.email ?? '',
        displayName: fdUser.displayName,
        createdAt: DateTime.now(),
        lastSignIn: DateTime.now(),
        emailVerified: true,
      );
    } else if (fdUser == null && !_isGuestMode) {
      _currentUser = null;
    }
    _isInitialized = true;
    notifyListeners();
  }

  @override
  void dispose() {
    _firebaseAuthSubscription?.cancel();
    _firedartAuthSubscription?.cancel();
    _httpClient.close();
    super.dispose();
  }

  /// Map Firebase error codes to user-friendly messages
  String _mapFirebaseError(String code) {
    switch (code) {
      case 'invalid-credential':
      case 'invalid-login-credentials':
        return 'Email or password is incorrect.';
      case 'user-not-found':
        return 'No account found with this email.';
      case 'wrong-password':
        return 'Incorrect password.';
      case 'email-already-in-use':
        return 'An account already exists with this email.';
      case 'weak-password':
        return 'Password is too weak. Use at least 6 characters.';
      case 'invalid-email':
        return 'Invalid email address.';
      case 'user-disabled':
        return 'This account has been disabled.';
      case 'too-many-requests':
        return 'Too many attempts. Please try again later.';
      case 'operation-not-allowed':
        return 'Email/password sign in is not enabled.';
      case 'network-request-failed':
        return 'Network error. Check your connection.';
      case 'requires-recent-login':
        return 'Please sign in again to continue.';
      default:
        return 'Authentication failed. Please try again.';
    }
  }

  void _setLoading(bool value) {
    _isLoading = value;
    notifyListeners();
  }

  void _setError(String message) {
    _errorMessage = message;
    _hasError = true;
    notifyListeners();
  }

  void _clearError() {
    _errorMessage = null;
    _hasError = false;
  }

  /// Clear error state manually
  void clearError() {
    _clearError();
    notifyListeners();
  }

  firebase.ActionCodeSettings _buildActionCodeSettings({
    required String path,
    required bool handleCodeInApp,
    Map<String, String>? queryParameters,
  }) {
    final uri = Uri.parse(customAuthBaseUrl).replace(
      path: path,
      queryParameters: queryParameters,
    );

    return firebase.ActionCodeSettings(
      url: uri.toString(),
      handleCodeInApp: handleCodeInApp,
      linkDomain: customAuthDomain,
      androidPackageName: 'de.khonager.typesync',
      androidMinimumVersion: '1',
      androidInstallApp: handleCodeInApp,
      iOSBundleId: DefaultFirebaseOptions.ios.iosBundleId,
    );
  }

  Map<String, dynamic> _buildEmailActionPayload({
    required String path,
    required bool handleCodeInApp,
    Map<String, String>? queryParameters,
  }) {
    final settings = _buildActionCodeSettings(
      path: path,
      handleCodeInApp: handleCodeInApp,
      queryParameters: queryParameters,
    );

    return {
      'url': settings.url,
      'handleCodeInApp': settings.handleCodeInApp,
      'linkDomain': customAuthDomain,
      'androidPackageName': settings.androidPackageName,
      'androidMinimumVersion': settings.androidMinimumVersion,
      'androidInstallApp': settings.androidInstallApp,
      'iOSBundleId': settings.iOSBundleId,
    };
  }

  Uri _functionUri(String functionName) {
    return Uri.https(
      'us-central1-${DefaultFirebaseOptions.currentPlatform.projectId}.cloudfunctions.net',
      functionName,
    );
  }

  Future<void> _postAccountDeletionFunction(String idToken) async {
    final uri = _functionUri('delete_account');
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW requesting server-side account deletion',
    );

    late http.Response response;
    try {
      response = await _httpClient
          .post(
            uri,
            headers: {
              'Authorization': 'Bearer $idToken',
              'Content-Type': 'application/json',
            },
            body: '{}',
          )
          .timeout(const Duration(seconds: 60));
    } on TimeoutException {
      throw Exception('The account service took too long to respond.');
    } on http.ClientException {
      throw Exception('Unable to reach the account service.');
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(_extractFunctionError(response));
    }

    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW server-side account deletion succeeded',
    );
  }

  Future<Map<String, dynamic>> _postEmailFunction(
    String functionName,
    Map<String, dynamic> payload, {
    String? idToken,
  }) async {
    final uri = _functionUri(functionName);
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW posting email function=$functionName uri=$uri',
    );

    late http.Response response;
    try {
      response = await _httpClient
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              if (idToken != null && idToken.isNotEmpty)
                'Authorization': 'Bearer $idToken',
            },
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw Exception(
        'The email service took too long to respond. Please try again.',
      );
    } on http.ClientException {
      throw Exception(
        'Unable to reach the email service. Check your internet connection and try again.',
      );
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW email function succeeded function=$functionName status=${response.statusCode}',
      );
      return _decodeFunctionBody(response);
    }

    final extractedError = _extractFunctionError(response);
    _diagnostics.warning(
      'AuthService',
      'AUTH_FLOW email function failed function=$functionName status=${response.statusCode} error=$extractedError',
    );
    throw _EmailFunctionException(response, extractedError);
  }

  Map<String, dynamic> _decodeFunctionBody(http.Response response) {
    try {
      final body = jsonDecode(response.body);
      if (body is Map<String, dynamic>) {
        return body;
      }
    } on FormatException {
      // Older endpoints and infrastructure errors may return plain text.
    }
    return const {};
  }

  String _extractFunctionError(http.Response response) {
    final error = _decodeFunctionBody(response)['error'];
    if (error is String && error.isNotEmpty) {
      return error;
    }
    if (response.body.isNotEmpty) {
      return response.body;
    }

    return 'HTTP ${response.statusCode}';
  }

  String _mapEmailFunctionError(Object error, {String? fallback}) {
    final message = error.toString();
    final normalized = message.startsWith('Exception: ')
        ? message.substring('Exception: '.length)
        : message;

    if (normalized.contains('Invalid email address')) {
      return 'Invalid email address.';
    }
    if (normalized.contains('Authenticated user email is required')) {
      return 'You need to be signed in to verify your email.';
    }
    if (normalized.contains('Missing bearer token') ||
        normalized.contains('Invalid auth token')) {
      return 'Your session expired. Please sign in again and try again.';
    }
    if (normalized.contains('Unable to reach the email service')) {
      return 'Unable to reach the email service. Check your internet connection and try again.';
    }
    if (normalized.contains('took too long to respond')) {
      return 'The email service took too long to respond. Please try again.';
    }
    if (normalized.contains('Failed to send sign-in email')) {
      return 'Failed to send magic link. Please try again.';
    }
    if (normalized.contains('Failed to create sign-in email')) {
      return 'Failed to send magic link. Please try again.';
    }
    if (normalized.contains('Failed to send password reset email')) {
      return 'Failed to send reset email. Please try again.';
    }
    if (normalized.contains('Failed to create password reset email')) {
      return 'Failed to send reset email. Please try again.';
    }
    if (normalized.contains('Failed to send verification email')) {
      return _verificationEmailSendFailed;
    }
    if (normalized.contains('Failed to create verification email')) {
      return "We couldn't create a verification link. Please try again.";
    }

    return fallback ?? normalized;
  }

  Future<String?> _currentIdToken() async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
      if (!fd.FirebaseAuth.initialized || !_firedartAuth.isSignedIn) {
        return null;
      }
      return _firedartAuth.tokenProvider.idToken;
    }

    return _firebaseAuth.currentUser?.getIdToken();
  }

  Future<void> _savePendingEmailLinkEmail(String email) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_pendingEmailLinkEmailKey, email);
    _pendingEmailLinkEmail = email;
    notifyListeners();
  }

  Future<void> _clearPendingEmailLinkEmail() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_pendingEmailLinkEmailKey);
    _pendingEmailLinkEmail = null;
    notifyListeners();
  }

  Future<void> clearPendingGuestImportWorkspace() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('pending_guest_import_workspace_id');
    _pendingGuestImportWorkspaceId = null;
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW cleared pending guest import workspace',
    );
    notifyListeners();
  }

  Future<void> clearGuestWorkspaceId() async {
    await _clearGuestWorkspacePreference();
    notifyListeners();
  }

  Future<void> _saveGuestWorkspaceId(String workspaceId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('guest_workspace_id', workspaceId);
    _guestWorkspaceId = workspaceId;
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW saved guest workspace workspace=$workspaceId',
    );
  }

  Future<void> _setPendingGuestImportWorkspace(
    String? workspaceId,
    String targetUserId,
  ) async {
    if (workspaceId == null ||
        workspaceId.isEmpty ||
        workspaceId == targetUserId) {
      _diagnostics.info(
        'AuthService',
        'AUTH_FLOW skipped pending guest import workspace=$workspaceId targetUser=$targetUserId',
      );
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pending_guest_import_workspace_id', workspaceId);
    _pendingGuestImportWorkspaceId = workspaceId;
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW set pending guest import workspace=$workspaceId targetUser=$targetUserId',
    );
  }

  Future<void> _clearGuestWorkspacePreference() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('guest_workspace_id');
    _guestWorkspaceId = null;
    _diagnostics.info(
      'AuthService',
      'AUTH_FLOW cleared guest workspace preference',
    );
  }
}

class _EmailFunctionException implements Exception {
  const _EmailFunctionException(this.response, this.message);

  final http.Response response;
  final String message;

  @override
  String toString() => message;
}
