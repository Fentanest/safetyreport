# Normal writer API boundary — Astra §8

product_authority.dart is CONTROL Dart-owned. UPLOAD consumes the retained public
businessUnits.withUnit -> AuthCommitFence.captureTicket/withAuthWrite -> original
Transaction + AuthWriteContext. No internal native port, naked executor, empty ticket,
new transaction/writer or recreated opaque AuthTicket. Existing legacy migration
authority is preserved, not globally replaced with the new normal adapter.

Before raw HTTP freeze the original operation: owner/login/auth generation,
DB-incarnation/local/dataset/grant/connection/writer epoch, cancellation,
work_generation and access_denial_revision. AuthScopeSnapshot alone lacks the
last two revisions; do not adopt fresh values after HTTP to resurrect the old job.
Every DB publication chunk compares the original values and current immutable scope
inside the same tx, before and after, with a **new live** AccountOpFence obtained in
that chunk's personal_sync admission. Never reuse a fence from a released zone.
Queue/link/ACK commit or roll back together in that original executor.

Do not hold personal_sync during HTTP. Existing account change acquires
personal_sync -> native stop/drain/protected. A normal adapter must not hold a native
unit and wait indefinitely for personal_sync in the opposite order. Either preserve
the existing narrow order in a DB chunk, or fail the acquisition promptly, finish
actual owned native work, preserve the original attempt/request outcome as busy,
and retry under the original fencing. No success/empty-count fallback or waiting
inside SQL. Related native/raw HTTP drain required by a real account change stays.

Tests: shared HTTP latch while personal_sync absent and personal save progresses1;
late writes0 after auth/binding/DB or **only** cancellation/work_generation or access
revision changes; personal_sync owner draining native work cannot deadlock the adapter;
identical transaction/executor, before/after failure rolls back queue/link/ACK. Shared
preparation uses mayQueryServer; normal execution uses actual isSharingActive plus
all original scope checks. A sharing bool is not a ticket or a post-HTTP fence.

## Implemented API anchor

Dart 544c3ee55c456d6aeb15001240bed6d796bdad9f provides NormalProductAuthority:
run<T>({store, owner, readSession, isSharingActive, body}); atomic<T>(action),
state(scope), stateIn(originalTransaction,scope), currentInTx(executor). This is
CONTROL Dart's file; UPLOAD consumes it, not a duplicate writer.

run captures _NormalOperation under a short original personal_sync admission
before native admission/HTTP, then releases that lease. It retains original authStamp,
DB/scope and workGeneration/accessRevision. atomic rejects concurrent/stale/closed
use, promptly returns normal_admission_busy when personal_sync is held, and attempts
one live admission. It builds the new AccountOpFence in that zone and runs existing
withAuthWrite before/after guards in the original tx. The outer native operation's
actual HTTP/body still must finish before native End; busy DB publication preserves
the original attempt/result rather than waiting or adopting new revisions. This
anchor describes the provided API, not a claim of final integration PASS.
