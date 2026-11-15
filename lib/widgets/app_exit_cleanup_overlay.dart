import 'package:flutter/material.dart';

import '../services/app_exit.dart';

/// ENGINE-ORPHAN 6: while the app closes itself and its owned control cleanup is still running (or could not
/// finish), a plain notice covers the app so the user knows why it has not closed yet.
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
                  child: Row(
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
                        child: Text(text, key: const Key('appExitCleanupText')),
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
