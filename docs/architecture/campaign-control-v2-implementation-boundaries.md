# Retained control v2 — Optional Link implementation boundaries

Astra RV-DESIGN-OPTLINK-CONTROL and OPTLINK-CONTROL-IMPL supersede the stopped broad
proof design. Common schema, codec copy and fixtures live in contracts/campaign-control-v2.
No new protocol version/server API/crawler. Remove product methods and their
references; preserve original shared auth/write and real completion protections.

| Owner | Exclusive files / work | Required interface |
|---|---|---|
| Kotlin f8ba6c2b | community_attestation Android control/ledger/V2/input; product worker/scheduler/delivery removal/tombstones; CommunityBackgroundWorker/Plugin lifecycle; native tests | Retained framing and actual auth/write/close; no scheduler admission dependency or fixed campaign roots. Native admission fence + final ref/queue check/GC one serial boundary. |
| CONTROL Dart a2e3aa12 | control channel/transport/executor/ownership; common bootstrap extraction; auth_product_adapters/auth_commit_fence; campaign/challenge/catchup removal; product_authority.dart incl NormalProductAuthority; CONTROL worker dispatch | All retained methods typed v2, v1 fallback0/client-created roots0. Original cleanup intent/pending, private auth preparation vs active work. Public writer API preserved; UPLOAD consumes it. |
| Swift 1ff8176a (iMac, orchestrator resumes after contract) | ledger/plugin/durable store reduced v2/terminal history; supported common-control native tests | Same reduced schema/codec, no campaign/evaluation/outcome/proof completion. iOS background/Play Integrity sharing policy not expanded. |
| OWNER (Muse) | secure_storage_migration.dart, direct owner SDK/local identity/official-account comparison and local DB/import owner boundary | Personal reset stays independent; CONTROL provides protected shared-reset API only for actual obligations. Never deleteAll through a live shared duty or treat read failure as empty. |
| FLOW (Muse) | main/setup/gate/onboarding, report-provider starts, notification access, SharingStatusService composition | mayQueryServer before first auth/native query, actual isSharingActive for normal data/worker; local owner/DB/current revisions still checked. lazy native attach + early retired-task dispatch + personal secure reset establish unselected0. |
| UPLOAD f612138b | normal v3 source_queue/app_runtime/upload/persistence/capture and full-crawl job | Existing NormalProductAuthority 544c3ee5 run/atomic/state/stateIn/currentInTx, original fixed work/access revisions and fresh per-chunk AccountOpFence; no internal Native direct calls or parallel edits of product_authority.dart. |
| Contract owner | shared schema/fixtures/generated schema; docs | One definition; platform owners regenerate their derived file after merge. No broad observation port/second body CAS. |

slice_units.dart is fully removed: corrected 67-file partition is56 deleted/4
extracted/7 common. Extract bootstrap/DB-incarnation and rethrowSqlAuthorityFailure
first. Retained control files also lose planner/OwnerDue/WorkObs/evaluation/outcome/
retry/claimed-product completion APIs. Tests do not justify a dead product caller.

First actual vertical slice: common bootstrap -> driver reserve/enter -> child
reserve/enter -> actual write permit/SQL/end -> child/driver end, original consumer
handling and ACK/replay/Retired in **real Kotlin+SQLite and Dart**. Common transport
busy cases use enterOrCoalesceDriver/Coalesced rather than removed evaluation.
Then protected entry/close/release and failure cleanup, old-task early return,
unselected0,100,008 auth-write results,20k same-process recovery,1000 normal roots.

_releaseOwn cannot swallow releaseStop failure. Every close/abandon/release retry
keeps its original typed intent/owner; failed/unconfirmed release stays pending and
released is set only after confirmation. Native finish/dispose/timeout/WM results
alone do not prove actual end. Source Future/child/raw I/O and existing related
storage lease/close confirmation remain authoritative under the single original
owner/native admission closure boundary. No caller bool-only replacement.

Native campaign task classification precedes get/attach/log/DB/bootstrap. Native
and plugin legacy fallbacks cannot create new evaluation/work. Cancel only exact
retired names/tags; ordinary upload/personal login/notification work persists.

The adapter uses mayQueryServer for private auth/policy preparation, not normal
JSON. Normal sharing requires the composed real checker and original AuthTicket/
scope/current revisions. Never create a default checker then force unknown=true.
priorConsentEvidence is local-only and stable across background readers. A late
server result cannot revive a changed account/DB. Original cleanup may finish when
sharing is denied, without fresh auth bootstrap/normal execution grants.

Before final integration each owner compares its **final** diff with v2.7.5 and
explains every retained change. Sonnet reviews a fixed commit in a separate worktree.
The shared asset check is not a Native runtime/soak/iMac PASS.

## Original engine/Worker completion connection

OWNED-COMPLETION.md/schema optlink-2 define native memory CompletionSession binding,
ready/status plus one finishOwnedScope lifecycle notification. Kotlin supplies
NativeCompletionSession and one shared channel/Worker serial barrier; CONTROL Dart
collects actual private proof after related close confirmation (legacy mode included)
and supplies the finish encoder. Swift consumes the same engine-mode completion.
FLOW alone wires the supplied before-engine-dispose callback in AppExit/main; no
contract-owner edits to those files. Native timeout/destroy/outcome do not authorize GC.

Native treats session/capability/epoch mismatches, live/pending resources and queue
barriers independently; never-attached worker completion must prove native root absence
without get(). A root stays across ordinary auth/protection/write units. See EXECUTORS.md:
native owner executes native-only cases; Dart owns all true integration cases. No scalar
host verdict substitutes for SharingStatusService/NormalProductAuthority/gateway.
