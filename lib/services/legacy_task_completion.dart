// ENGINE-ORPHAN 6 (campaign-control-v2 optlink-4.8) — controlled completion of a legacy WorkManager task.
// The plugin destroys the task's engine as soon as the task callback returns (true, false or an exception)
// or the stop handler completes. So the engine is handed back ONLY after the original owned control
// cleanup actually completed. "Retry this work" (false) and "the engine may now be destroyed" are separate:
// the work result is decided by the dispatch, the hand-back by the owned disposal. A pending/blocked
// cleanup is never turned into false/exception; it simply keeps the engine (forced loss is the separate
// native rundown path).
/// Awaits the CONTROL owned disposal's `done` (which succeeds only on actual completion) and reports
/// whether it completed. Production: `() async => (await beginOwnedControlDisposal(...).done).complete`.
typedef OwnedDisposalDone = Future<bool> Function();

/// Runs [dispatch], then waits for the owned disposal to ACTUALLY complete before returning the task
/// result or rethrowing the dispatch's original error. Never returns while cleanup is unconfirmed.
Future<bool> completeLegacyTask({
  required Future<String> Function() dispatch,
  required OwnedDisposalDone disposalDone,
  void Function(Object error)? onDispatchError,
}) async {
  String result = 'bootstrap_failed';
  Object? failure;
  StackTrace? failureStack;
  try {
    result = await dispatch();
  } catch (error, stack) {
    failure = error;
    failureStack = stack;
    onDispatchError?.call(error);
  }
  // `done` succeeds only on actual completion; blocked/unconfirmed keeps this Future pending.
  if (!await disposalDone()) {
    // done is specified to complete only when complete; anything else is an invariant violation.
    throw StateError('owned_disposal_not_complete');
  }
  if (failure is Error) Error.throwWithStackTrace(failure, failureStack!);
  return result != 'unknown_task' && result != 'bootstrap_failed';
}

/// WorkManager onTaskStopped: seal the original scope (same operation as the task's own return path) and
/// wait for its actual completion; the plugin tears the engine down only after this returns.
Future<void> stopLegacyTask({required OwnedDisposalDone disposalDone}) async {
  if (!await disposalDone()) throw StateError('owned_disposal_not_complete');
}
