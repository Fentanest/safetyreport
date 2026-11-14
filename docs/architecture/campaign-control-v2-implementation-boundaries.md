# Campaign control v2 implementation boundaries

The single contract owner maintains `contracts/campaign-control-v2/schema.json`,
`golden-transitions.json` and their README. Kotlin, Dart and Swift consume those
same assets. Runtime adapter spines and host validation are listed there.
Changing a method/field/semantic state requires a shared asset change before
platform-specific behavior. No v1 mutating fallback or separate mock contract.

| Owner | Exclusive implementation files | Shared interface / review |
|---|---|---|
| (가) Kotlin (sol-hotfix-ledger-kotlin) | community_attestation Android CampaignLedger.kt, CampaignInput.kt, CampaignControl.kt, CampaignWakeWorker.kt, CampaignBootstrapChannel.kt, CampaignBodyLifetime.kt, CommunityBackgroundWorker.kt, CommunityAttestationPlugin.kt; new CampaignEvaluationScheduler.kt, CampaignControlRecoveryWorker.kt and native attachment/sequencer files; app NotificationWork.kt proof bridge | Exact schema; root/lane/nonce/consumer; durable outcome; storage proof bridge registration; Android native tests. Does not edit Dart/Swift implementation files. |
| (나) Dart (separate Sol) | control_channel.dart, ownership.dart, control_ports.dart, control_executor.dart; new request/transport and WorkerResourceScope; slice_runner.dart, prepared_auth_unit.dart, auth_product_adapters.dart, campaign_lifecycle.dart, slice_wiring.dart, auth_commit_fence.dart request ports; background_login_check.dart, worker_finish.dart, notification_background.dart; community_store.dart worker-scope link; new storage proof facade files | Owns notification registration and later lifetime code in the same file. Owns Dart adapter/runtime tests. Contract assets remain single-owner. auth_product_lifecycle.dart and community_auth_service.dart stay with preparing owner until its commit is integrated. |
| (다) Swift (separate Sol, iMac) | CampaignLedger.swift, CampaignDurableStore.swift, CommunityAttestationPlugin.swift and new v2 native codec/attachment files; Swift platform harness | Same schema/goldens; iMac compile + native transitions/durable persistence. Preserves unsupported WM/background wake policy, no Android-only scheduling feature addition. |
| Storage proof bridge | New app_file_storage Android/iOS facade/native bridge and existing manager read-only hook files owned exclusively by (나) Dart/storage; Dart owner supplies scope contract, Kotlin owner consumes native proof | Existing native storage lease/activity managers are authoritative. Do not modify their release semantics or DB format. Failed/unknown is not closed. Owner is now explicitly (나); Kotlin/Swift consume the API and must not edit those hooks concurrently. Native registry contract is resource-observation-port.json. |
| local_db_service.dart thin hook | **New-install owner / one designated integration owner only** | Dart storage owner provides a patch/API for scoped join/typed close result in new files. Integrator applies the thin connection once. New-install worktree diff against v2.7.5 for this file was empty when inspected; recheck at integration, not a promise of future non-overlap. |
| Preparing (this Sol, approved early work) | auth_product_lifecycle.dart, community_auth_service.dart, community_account_card.dart and focused tests | Lifecycle installed event/scope key must be integrated before Dart worker changes. No gate/main routing edits. Gate hook belongs to new-install/integration owner. |
| Local diagnostics (this Sol, approved early work) | new DTO file + runtime_diagnostics.dart and diagnostic serialization tests | Platform owners emit authoritative counters after commit. Missing metrics remain unavailable; never fill zero. |
| New install (other owner) | community_gate.dart, gate_state.dart, community_onboarding_screen.dart, official_account_change.dart, main.dart routing; local_db_service.dart thin hook if needed | Owner-null transient access guard and A taken -> B switch integration. This Sol does not edit those files. |
| SMS recognition (other owner) | NotificationService.kt, NotificationSources.kt, SMS extractor, ProcessingInboxStore, standalone_auto_sync_service.dart notification processing | Parser/inbox behavior separate from native control/notification entry registration. This Sol does not edit those files. |

Dart worker ownership starts after the approved notification-entry early commit is
integrated. Never let two agents edit notification_background.dart concurrently.
The common vectors have one owner; each platform owns only its adapter/harness.

## First vertical slice (early integration gate)

1. Kotlin registers attachment/root + fixed producers/two lanes; Dart gets native
   status/capability. All actor binding uses the same schema and codec vectors.
2. issueIntentTicket (lane-bound) -> stage requestEvaluation -> execute -> original
   consumer metadata registration -> consumeRequest -> ACK. Test real MethodChannel
   and SQLite state, not only FakeNative. All entries share one engine broker.
3. Run both lanes (settle bootstrap/end or unused-resource NotRun), reply loss,
   ACK loss, nonce conflict, cross-lane consume denial, GC then old replay denial.
   Actual stored receipt/cursor and body/allocation counters are the evidence.
4. Connect R2 endUnitWithOutcome/NotRun and R3 actual resource proof, scheduler R4;
   then migrate all other call sites while platform workers continue in parallel.
5. Run all golden scenarios with real adapters, 20k/100k, old DB/valid old WM ticket,
   new-install and notification pending integration. Swift compiles and runs on iMac
   alongside this work, before coherent Dart/native main/dev integration.

Prepared native entry and business-body start are distinct latches. NotRun requires
suppressed product body + actual preparation/children ended; native Running alone
cannot authorize it. NoProgress/backoff is unchanged by NotRun. A close wrapper,
engine destruction or WM success never substitutes for actual domain proofs.

## Early work status and execution evidence

Schema/codec/fixture integrity checks do not execute the unimplemented B runtime.
The mandatory adapter interfaces must run every scenario with no silent skips once
connected. Host vectors may inject faults/seed storage, never feed expected values
into the native implementation. Runtime and platform verification are reported
separately from asset validation.

## Revision 4 integration clarifications

The native status/laneSnapshot replies include authoritative lane acceptedThrough,
nextSeq/head state/exhaustion. Both producers observe these, never substitute an
intentOrdinal/local ++seq. After native NotPreparedThisIntent with unassigned proof,
Dart re-reads the lane and first-stages its same ticket/nonce at native nextSeq.
Scenarios 18/19 are part of the early Kotlin/Dart vertical integration gate.

All drivers consume scenario.platforms[android|ios], merge its seed and execute
its override steps. iOS scenarios 10/11/15 explicitly assert unsupported ticket
repair/no background wake/preserved demand and next foreground drain. No skips and
no new iOS background capability. Kotlin owns Android recovery, Swift owns the
existing unsupported-policy projection, common assets remain this contract owner.

## Revision 5 proof port ownership and call sites

- (가) sol-hotfix-ledger-kotlin: native operation UUID/co2 registration in allocation/
  direct claim, decideBusinessBody per-operation CAS/bd2, scope seal/current-receipt
  verifier in CampaignLedger/Control. Consumes app_file_storage public port only.
- (나) Dart/storage: PreparedAuthUnit product-body latch/gateway, original OperationRecord
  nativeOperationId/cap binding, real Future join/managed HTTP host, all new Android/iOS
  app_file_storage facade/bridge plus DatabaseBridge/coordinator/private-file/raw-worker
  read hooks. Does not change manager release semantics/DB formats. The thin
  local_db_service.dart hook still belongs to the new-install/designated integrator.
- (다) Swift: same native operation/body CAS/receipt verifier, consumes the S1 read-hook
  port defined in PROOF-BOUNDARY.md. No iOS scheduling/background feature addition.
- This contract owner: schema/proof port/codec/goldens, no further product native edits.

Call order: native attachment binds resource owners **before** root I/O; native
allocation registers operation; consumer confirms exact returned native ID/cap;
PreparedAuthUnit's gateway mirrors the native start/suppress CAS before business
body/skip; actual Future/children owners finish; native scope seal+authoritative
snapshot; NotRun/end/close re-verify current receipts. Raw op-N/closed bools are not
proof. Native body-grant replay never invokes another body. Source-owned HTTP
completion is distinct from a caller's closeRoot claim; all physical entry paths
must be covered. Tests 20–26 are integration gates, not permission to default-zero.

finishPlan terminal reducer confirms both driver/planner release and omits the
finally releasePlanner call; nonterminal result retains that release obligation and
pins the driver until its ACK. Both native and Dart owners agreed this ordering.
