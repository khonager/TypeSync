import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/services/auth_service.dart';

class VerificationEmailButton extends StatefulWidget {
  const VerificationEmailButton({
    required this.onPressed,
    required this.retry,
    super.key,
  });

  final VoidCallback? onPressed;
  final VerificationEmailRetry? retry;

  @override
  State<VerificationEmailButton> createState() =>
      _VerificationEmailButtonState();
}

class _VerificationEmailButtonState extends State<VerificationEmailButton>
    with WidgetsBindingObserver {
  Timer? _tick;
  bool _visible = false;
  int _remainingSeconds = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = ModalRoute.isCurrentOf(context) ?? true;
    _updateCountdown();
  }

  @override
  void didUpdateWidget(VerificationEmailButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.retry != oldWidget.retry) {
      _updateCountdown();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(_updateCountdown);
  }

  void _updateCountdown() {
    _tick?.cancel();
    final remaining =
        widget.retry?.retryAt.difference(DateTime.now()) ?? Duration.zero;
    if (remaining <= Duration.zero) {
      _remainingSeconds = 0;
      return;
    }

    final remainingMicros = remaining.inMicroseconds;
    _remainingSeconds =
        (remainingMicros - 1) ~/ Duration.microsecondsPerSecond + 1;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (_visible &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed)) {
      final nextTick = remainingMicros -
          (_remainingSeconds - 1) * Duration.microsecondsPerSecond;
      _tick = Timer(Duration(microseconds: nextTick), () {
        setState(_updateCountdown);
      });
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final waiting = _remainingSeconds > 0;
    final minutes = _remainingSeconds ~/ 60;
    final seconds = (_remainingSeconds % 60).toString().padLeft(2, '0');

    return Column(
      children: [
        TextButton.icon(
          onPressed: waiting ? null : widget.onPressed,
          icon: const Icon(Icons.warning, size: 16),
          label:
              Text(waiting ? 'Try again in $minutes:$seconds' : 'Verify email'),
          style: TextButton.styleFrom(
            foregroundColor: Colors.orange,
            disabledForegroundColor:
                waiting ? Theme.of(context).colorScheme.onSurfaceVariant : null,
          ),
        ),
        if (waiting)
          Text(
            widget.retry!.message,
            textAlign: TextAlign.center,
          ),
      ],
    );
  }
}
