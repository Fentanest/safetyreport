// Campaign coordinator (A2-1): shared slice scheduling without UI/runtime.
//
// Pure Dart: no banner/notification/FGS/collection calls, no lifecycle or
// HTTP wiring (stage 1). App launch/resume/periodic check all funnel into
// [onAppEvent]; JWT campaign status evaluation is separated from the
// consent / 10-count gate by construction (different functions, no shared
// inputs).
library;

import 'campaign_store.dart';
import 'run_key.dart';

/// Trigger that woke the coordinator. All three share one code path.
enum CampaignAppEvent { launch, resume, periodicCheck }

/// Fixed per-slice budgets shared by all campaign work.
class CampaignSliceBudget {
  const CampaignSliceBudget({
    this.timeBudget = const Duration(seconds: 30),
    this.maxRequests = 4,
  });

  final Duration timeBudget;
  final int maxRequests;
}

/// Side effects the coordinator is allowed to record in tests. Production
/// wiring (notifications etc.) is intentionally absent in stage 1; the
/// coordinator never calls banner/notification/FGS/full-collection APIs.
abstract class CampaignSideEffects {
  void banner(String message);
  void notify(String message);
  void startForeground();
  void collectAll();
}

/// No-op implementation used in production stage 1.
class NoCampaignSideEffects implements CampaignSideEffects {
  @override
  void banner(String message) {}

  @override
  void notify(String message) {}

  @override
  void startForeground() {}

  @override
  void collectAll() {}
}

/// Recording fake for tests: every scheduling path must leave all counters 0.
class RecordingCampaignSideEffects implements CampaignSideEffects {
  int banners = 0;
  int notifies = 0;
  int foregrounds = 0;
  int collectAlls = 0;

  int get total => banners + notifies + foregrounds + collectAlls;

  @override
  void banner(String message) => banners++;

  @override
  void notify(String message) => notifies++;

  @override
  void startForeground() => foregrounds++;

  @override
  void collectAll() => collectAlls++;
}

/// One claimable unit of campaign work. `runId` comes from the W4-owned
/// [CampaignRunIdResolver] and is required: the contract mandates run_id
/// whenever campaign_generation is present, so a null resolution means
/// "run not ready" and no slice is issued (P3-2).
class CampaignSlicePlan {
  const CampaignSlicePlan({
    required this.key,
    required this.runId,
    required this.budget,
    required this.scheduledStart,
  });

  final CampaignRunKey key;
  final String runId;
  final CampaignSliceBudget budget;
  final DateTime scheduledStart;
}

/// Input to the JWT campaign status check. Deliberately contains no
/// consent / count fields: the separation from the consent·10-count gate is
/// structural, not just a comment.
class CampaignStatusInput {
  const CampaignStatusInput({
    required this.generation,
    required this.state,
    required this.operation,
    required this.uploadAllowed,
  });

  final int generation;
  final String state;
  final String operation;
  final String uploadAllowed;
}

class CampaignCoordinator {
  CampaignCoordinator({
    required this.store,
    required this.resolver,
    required this.sideEffects,
    this.budget = const CampaignSliceBudget(),
    this.leaseDuration = const Duration(minutes: 5),
  });

  final CampaignStore store;
  final CampaignRunIdResolver resolver;
  final CampaignSideEffects sideEffects;
  final CampaignSliceBudget budget;
  final Duration leaseDuration;

  /// Shared entry point for launch / resume / periodic check.
  /// Records the signal durably and returns a slice plan when the run is
  /// due, holding the lease. Never touches UI/notifications.
  Future<CampaignSlicePlan?> onAppEvent(
    CampaignAppEvent event,
    CampaignRunKey key, {
    required DateTime now,
    required String owner,
  }) async {
    final outcome = await store.observeSignal(key, now: now);
    if (outcome == CampaignSignalOutcome.staleIgnored ||
        outcome == CampaignSignalOutcome.duplicateIgnored) {
      final record = await store.loadRun(key);
      if (record == null || record.state == CampaignStates.complete) {
        return null;
      }
      return _claimIfDue(record.key, now: now, owner: owner);
    }
    return _claimIfDue(key, now: now, owner: owner);
  }

  Future<CampaignSlicePlan?> _claimIfDue(
    CampaignRunKey key, {
    required DateTime now,
    required String owner,
  }) async {
    final record = await store.loadRun(key);
    if (record == null) return null;
    if (record.state == CampaignStates.complete ||
        record.state == CampaignStates.superseded) {
      return null;
    }
    final recordCreated = record.createdAt;
    final scheduledStart = recordCreated.add(campaignStartDelay(key));
    if (now.toUtc().isBefore(scheduledStart)) return null;
    if (record.nextRetryAt != null && now.toUtc().isBefore(record.nextRetryAt!)) {
      return null;
    }
    if (record.leaseOwner != null &&
        record.leaseOwner != owner &&
        record.leaseUntil != null &&
        record.leaseUntil!.isAfter(now.toUtc())) {
      return null;
    }
    // Resolve run_id (W4-owned) before taking the lease: a null resolution
    // means the v3 lane has no run yet, so this run waits instead of
    // issuing a slice the contract would reject (P3-2). The value is
    // carried on the plan, never persisted by this package (B2).
    final runId = await resolver.resolveRunId(key);
    if (runId == null) return null;
    final acquired = await store.acquireLease(key, owner, leaseDuration, now: now);
    if (!acquired) return null;
    return CampaignSlicePlan(key: key, runId: runId, budget: budget, scheduledStart: scheduledStart);
  }

  /// JWT campaign status check: consent / 10-count gate inputs are not
  /// accepted here at all. Returns the server-provided upload allowance for
  /// campaign operations only.
  static String evaluateCampaignStatus(CampaignStatusInput input) {
    if (input.generation < 1) return 'denied';
    if (input.uploadAllowed == 'allowed') return 'allowed';
    return 'denied';
  }

  /// 7-day rule: elapsed time alone never completes a run. Completion
  /// requires a verified server certificate via [CampaignStore.markCompleteCertified].
  static bool autoCompleteDue(DateTime createdAt, DateTime now) =>
      CampaignStore.autoCompleteAllowed(createdAt, now);
}
