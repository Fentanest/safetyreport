# Ownership restriction: mobile D77 / D80 / D83

Inputs: canonical `.team/reports/ownership-block-astra.md` SHA-256
`45ef87dda0b7830126ab046cfe25d6dc271a39baa39493e1190a1c9317911ed4`;
D80 inquiry URL and D83 official-sync correction; server support-summary contract
at community-map commit `1f701a6985268dcd8330f9a6e11d5809e56172b5`, under
`contracts/community-ingest-v3/ownership-support-summary*`.
The example fixture is copied verbatim from that commit; it contains synthetic values.

## Control and transport

`OwnershipUploadGate` consumes only authenticated live status/receipts/403 control.
Storage ACKs remain immutable and are not control authority. The cache is scoped
by canonical DB incarnation and authenticated owner, independent of dataset and
login-instance rotation. Every application rechecks the captured login/authority;
a late response for another account or DB cannot publish control. Block is monotonic
by decimal-string revision; only a strictly higher authenticated **status** allowed
revision releases it. Receipts and support-summary responses cannot release it.
Unknown/missing control, a lower revision or clearing user pause cannot release it.

The original entered unit writer performs community SQL; a normal false CAS is
boxed as data, not confused with the writer's rollback signal. Foreground and
legacy consumers pin stable auth/DB/context/work-generation before use. No
credential writes, second driver/ticket, new End API or forced engine completion
is introduced. In-flight HTTP and SQL futures retain their existing owner until
settlement/commit/Close. Later mutation is held while ACK/receipt reads remain
possible. Status reads count against the existing HTTP budget (including retries);
no request/time/participant budget is increased.

A missing/unrecognised 403, including HTML and nonretryable error bodies, is a
queue hold. It preserves the exact canonical pending request, event/origin and
head. Only a validated, current, request-bound ownership rejection proving no
storage permits transport-envelope renewal: the same event/content/origin and
rejected request archive survive. `ownership_excluded` is a definitive per-event
rejection, not a whole-request transient failure; it is shown separately from
attested `not_public/ownership_review`. An interim parse-pending receipt must not
be displayed as a completed ownership review.

`ownershipUploadAdmission` is the read-only handoff for sol-m1c's canRun wiring;
see `ownership-admission.md`. This branch does not edit product_slice_units,
slice_wiring, slice_runner, consent_catchup, control or auth sources.

## Screen, support summary and inquiry URL

The upload panel shows a separate restriction card, inquiry ID/copy, blocked time,
status refresh and optional summary preview/export. It never displays the other
account. An auth-state change clears the old view immediately. Every asynchronous
load and external action rechecks the bound account before using the summary.

The authenticated support endpoint uses the fixed request/response DTO. Unknown
keys at every level are rejected; max three evidence items and 32768 UTF-8 bytes.
Only masked report suffix, report day, verified structured sido/sigungu and server
case-HMAC fingerprint are exported. Raw plate, address/coordinates, photo, account,
dataset/device/session IDs, tokens and global hashes have no export field. No local
hash substitutes for the server fingerprint. Preview supports removing optional
fields and whole evidence items. Inquiry can fall back to a minimal summary from
owned control when the support service cannot be reached.

D80 URL uses the fixed GitHub form with `template`, `inquiry-id`, `app-version`,
`masked-summary`. The compact allowlist JSON is encoded once. Only an encoded
summary value of **at most 7000 characters** is included; above that, omit that
parameter and guide: **양식의 요약 파일 첨부 칸에 첨부**. The future separate form
field `masked-summary-file` does not replace the URL key. No automatic issue
submission, attachment or upload is performed. Browser failure keeps the ID and
file-export path available.

Temporary JSON lives only under a random app-cache subdirectory. Share/save is
explicit. Completion, cancellation and errors remove it; a live 24-hour timer and
startup cleanup enforce the cache lifetime. A user-saved copy is user-owned and
is not claimed to have been deleted.

## D83 official synchronization

The single `SyncOperationAdmission.run` entry rejects confirmed account restriction
before the official manual/automatic body starts, with
`SyncAdmissionReason.ownershipBlocked`. Both callers show
`공유 업로드 보류 — 운영자 문의`. Unknown upload status does not replace existing
local authentication checks. Existing asynchronous ownership safe points consult
the same predicate and latch the existing stopRequested/cancelled path. Pending
HTTP is still joined; no separate abort mechanism is added. Reads of data already
on the phone remain available. Denial/release does not delete or reset personal
data, original pending queue, last_sync/cursor, ACK or receipt.

## D84 resolution extension

`allowed` represents only current upload admission, not a resolution operation.
This mobile code calls no release RPC and does not infer transfer, purge or
keep_both from allowed. In particular it performs no automatic data migration,
account deletion, queue/cursor reset or forced re-sync on release. Resolution-kind
business actions require the fixed server v2 contract before implementation.
Canonical D84 `.team/reports/ownership-resolution-astra.md` is now complete
(SHA-256 `7e4b8783704476609c3e663c04cec3b12c87df64151fe2842d284c9fb85fd214`)
and was read in full. Its §7 requires guarded effect/cursor application before
upload/official-sync admission, and purge requires a distinct full-rescan plan.
Its §9 explicitly requires sol-i21 to freeze the migration/DTO first. Commit
`1f701a69` has none of the v2 effect schemas/envelope revision fields. This v1
implementation is therefore **not D84 complete** and must not be deployed as a
plain-unblock substitute for v2; v2 fixed schema/examples remain a dependency. Do not repurpose the current closed support-summary DTO as a
resolution response or silently accept unknown fields.

## Regression evidence and remaining device gate

- `test/community/ownership`: real SQLite control/restart/login isolation,
  unknown-403 queue preservation, fixed support fixture/closed DTO/canary/size,
  D80 encoding and 7000/7001 boundary, cache cleanup, original unit native SQL
  lifetime, pending HTTP/SQL join, and real manual/automatic sync entry tests.
- `test/widgets/ownership_upload_card_test.dart`: required copy/buttons and
  optional-field/evidence preview/cancel.
- `test/community/campaign/control/product_registry_test.dart`: unchanged
  maxRequests=4; first slice retains ACK/receipt/manifest, retry floor respected;
  next slice reaches the same frozen commit with no raw/receipt/manifest replay.
  Native permits/participants close/end in both slices and existing pause/writer
  reachability assertions remain.

Host evidence does not prove server ownership claims/audits/public statistics or
Integrity success. Design §9 U2 B7 still requires the authorized staging build,
server migrations and real user account switch. Existing staging seed and personal
backup/restore paths must first prove a one-record raw round trip under each
account's own binding; do not copy community.db, auth rows, queues or sessions
between A and B. The existing backup raw-BLOB round-trip and staging seed tests
are prerequisites, not device success evidence. If normal binding/raw restore
cannot supply X, report device end-to-end NOT_RUN; do not add a runtime injection
switch or bypass DB owner/official account/Integrity checks. No production/206
fixture insertion or real GitHub issue submission belongs to this host test run.
