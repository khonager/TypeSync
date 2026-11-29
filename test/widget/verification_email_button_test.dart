import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:typesync/features/profile/widgets/verification_email_button.dart';

void main() {
  testWidgets('a recent send disables verification until the countdown ends', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    final retryAt = DateTime.now().add(const Duration(seconds: 2));
    const message = 'We already sent you a verification email.';
    var requests = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VerificationEmailButton(
            onPressed: () => requests++,
            retry: (retryAt: retryAt, message: message),
          ),
        ),
      ),
    );

    final button = find.byWidgetPredicate((widget) => widget is TextButton);
    expect(find.text(message), findsOneWidget);
    expect(find.textContaining('Try again in 0:0'), findsOneWidget);
    expect(tester.widget<TextButton>(button).onPressed, isNull);

    await tester.runAsync(() async {
      final remaining = retryAt.difference(DateTime.now());
      if (remaining > Duration.zero) {
        await Future<void>.delayed(remaining);
      }
    });
    await tester.pump(const Duration(seconds: 2));

    expect(find.text(message), findsNothing);
    await tester.tap(find.text('Verify email'));
    expect(requests, 1);
  });
}
