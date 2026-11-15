import 'package:flutter/material.dart';

import '../services/app_exit.dart';

/// ENGINE-ORPHAN 6: while the app closes itself and its owned control cleanup is still running (or could not
/// finish), a plain notice covers the app so the user knows why it has not closed yet. In every stage it offers
/// "계속 쓰기" (cancel this exit and return to the app; the cleanup continues and closes nothing when it ends); while
/// blocked it also offers "다시 닫기" (keep the one exit waiting for the same cleanup) — it never traps the user.
class AppExitCleanupOverlay extends StatelessWidget {
  const AppExitCleanupOverlay({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AppExitCleanup?>(
      valueListenable: AppExit.cleanup,
      child: child,
      builder: (context, state, child) {
        if (state == null) return child!;
        final text = state == AppExitCleanup.blocked
            ? AppExit.blockedText
            : AppExit.cleaningText;
        return Stack(
          children: [
            child!,
            const Positioned.fill(
              child: ModalBarrier(dismissible: false, color: Colors.black54),
            ),
            Center(
              child: Material(
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (state == AppExitCleanup.cleaning) ...[
                            const SizedBox.square(
                              dimension: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 12),
                          ],
                          Flexible(
                            child: Text(
                              text,
                              key: const Key('appExitCleanupText'),
                            ),
                          ),
                        ],
                      ),
                      // P3-D: "계속 쓰기" in EVERY stage — the barrier never leaves the user without a way out.
                      const SizedBox(height: 12),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextButton(
                            key: const Key('appExitContinue'),
                            onPressed: AppExit.dismissBlocked,
                            child: const Text(AppExit.continueLabel),
                          ),
                          if (state == AppExitCleanup.blocked) ...[
                            const SizedBox(width: 8),
                            FilledButton(
                              key: const Key('appExitRetry'),
                              onPressed: AppExit.retryBlockedExit,
                              child: const Text(AppExit.retryLabel),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
