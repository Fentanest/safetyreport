# Campaign product activation (M6 P2-A/B)

`registerAuthProductConsumers` installs the same capability policy in app,
staging, the fixed native Worker, and the compatibility WorkManager dispatcher.
Registration creates callbacks only. It does not open a store, query status,
capture a ticket, or grant a writer. The scheduling entrypoints use `available`
to admit a read owner; the product never assigns `enabled = true`.

`enabled` remains the explicit legacy/test override. Setting it false also
removes the scheduling policy. Auth bootstrap/credential protection remains
registered independently. A registered policy does not itself authorize any
business unit: the Running native driver first resolves the actual subject and
server state. A v2 selection builds no units and no business writer.

## Subject and status

The status source calls the existing `CommunityAccountClient.status` with the
current connection ID and normal access token. It does not add an endpoint,
read private configuration files, or persist an unbound status authority.
The external identity is read outside SQL. Canonical auth and scope decoding
use the existing `AuthCommitFence.readAuthority` and `AuthScopeSnapshot.read`.
The before/after subject includes DB incarnation, auth generation, owner/login,
local dataset and all six physical scope values. A changing subject is stale,
not a reason to recapture/adopt a different request.

A v3 status also has to match the grant, account fingerprint, active writer epoch,
session binding and supplied official dataset. Its campaign generation/state/
purpose/time and session-issuance decision are decoded from the response.
No client generation, campaign constant or content hash supplies authority.
`can_issue_upload_session` is used before session creation; an already issued
upload session is not a prerequisite for asking for one.

| Scope/history | Observation | Product result |
| --- | --- | --- |
| Production, inactive | Valid advertisement contains 3, valid subject/status | v3; start new M2/N only from an active campaign and allowed operation |
| Production, inactive | Normal 3-less/empty list, absent/malformed/failed lookup | v2; slice business no-op, existing standalone legacy path retained |
| Production, active | Valid 3 advertisement | v3, never v2 fallback |
| Production, active | Normal 3-less/empty list other than auth fallback `[1]` | `ingest_stopped`, no legacy |
| Production, active | Lookup failure, malformed response, explicit capability-unavailable, auth fallback `[1]` | `capability_unavailable`, no legacy |
| Staging | Any advertisement, including absent/3-less | v3 routing (D24); missing status/operation does not grant network work |
| Any | Known ingest/local upload pause | Network units closed; admitted local recovery/GC remain reachable |
| Any | Campaign paused/completed/null | New M2/N work is denied/waits; this alone does not gate stored U-R/local/GC |

The inactive lookup-failure row explicitly retains the user's D23 decision.
Staging chooses a protocol without waiving account, scope, operation or proof
checks. A server lookup failure is distinct from an auth/native ownership failure;
those typed failures do not become an inactive v2 decision.

## Ticket and actual lifetime

For each admitted v3 unit, a small consumer port delegates capture/check/write
to the original ProductAuthFence. The opaque original ticket must match the
status subject; it is not replaced or reconstructed. All writer operations,
private WC validation, actual transaction settle and native Close remain owned
by the common core. The first successful ordinary writer transaction composes
the existing `v3_activation:owner/dataset` marker with its SQL action. Failure,
business false or lost admission rolls it back. Existing markers are not reset;
local dataset rotation cannot unseal the owner's dataset. Staging does not need
a production sticky marker.

Status I/O is tracked under the Running slice driver before unit preparation.
The concrete status client closes and joins the original full wire/body Future
even if the account client's logical timeout fired first. No SQL/permit is held
over HTTP, and a timeout does not authorize early native End.

A standalone `ConsentCatchup.dispatch` uses the registered protocol callback.
Its status read uses the existing tracked native standalone entry, then the
existing M2 entry consumes the decision. Unknown/coalesced availability maps to
`undetermined`/bounded wait, never the legacy closures. Owned cleanup exceptions
remain with their original owner; no observer adopts/ends the existing driver.
The directive callback and final due use the latest entry's immutable data and
perform no refresh, capture or writer invocation.

## Entry coverage and host evidence

- App and staging already call `registerAuthProductConsumers` before load/login.
- `runFixedCommunityBackground` does the same before Worker ready/dispatch.
- `backgroundTaskDispatcher` now registers inside each compatibility callback,
  before calling the old fixed-task dispatcher.
- Foreground/resume/periodic and claimed-wake product tests call registration
  and the real scheduling entrypoints, without directly installing protocol or
  directive callbacks. They use file SQLite, ProductAuthFence/core and native
  control reference transport, replacing only status/session/sign/HTTP boundaries.
- Standalone v2/v3, subject change, response-binding mismatch, sticky rotation,
  pause, lookup/auth distinction, coalesced read and actual timeout lifetime have
  separate assertions. Staging tests run with the actual staging flavor.

K20 expectations are recorded separately under D76 D-9 in the implementer's
status. No device-specific branch or attestation bypass is part of activation;
native admission, local unit progress and a successful integrity proof are
separate facts. Device/U2 execution remains a separate validation layer.
