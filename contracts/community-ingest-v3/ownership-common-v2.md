# D88 ownership final contract (server-fixed): seven resolution kinds, preview/CAS, own exclusions + reupload snapshot

Canonical design: `.team/reports/ownership-final-astra.md` (sha256 `5227c3e7…1373`). This file fixes **the wire/SQL interface only**; `ownership-common-v2.rpc.json`, `ownership-common-*.schema.json`, `ownership-official-*.schema.json` and `ownership-common-v2.examples.json` are the machine-readable form. Examples are synthetic.

## Resolution kinds (API) — old names are removed

| `resolution_kind` | scope type | effect (one DB transaction) | typed confirmation |
|---|---|---|---|
| `hold` | `case` | memo/audit/case revision only; no A/B data or restriction change | none (`null`) |
| `release_only` | `reports` | clears selected wrong blocking evidence (narrow clearance); excludes nothing; A claim/fact untouched | none |
| `exclude_both` | `reports` | the one disputed report X (verified alias closure) is excluded for A **and** B; claims `operator_excluded`; accounts and other reports kept | none |
| `award_to_a` | `reports` | A keeps X; **B's X only** is excluded. Correcting an earlier opposite decision re-queues A's own raw | none |
| `award_to_b` | `reports` | A's claim released and **A's X only** excluded; B's retained raw becomes an owned candidate and is queued for normal parsing (`recheck_reports`), or a `reupload_required` row is written when B's raw is gone. A's bytes/signature/ACK are never copied to B | none |
| `move_account` | `dataset` | delete A's facts of that dataset, tombstone, revoke connection, release binding, claims follow (same helper as `internal_account_release_official_account`). B's other datasets untouched | `A의 해당 공유 신고를 삭제하고 연결을 이전합니다` |
| `suspend_forged_account` | `dataset` | move_account effect **plus** A profile suspended, all active grants revoked (operator reason), `auth.sessions` deleted (refresh tokens cascade), raw/parsed cleanup by the revocation trigger. A must have no other dataset/binding/active claim. **No Auth user or Kakao deletion code.** | `A를 정지하고 공유 신고를 삭제합니다` |

Old strings (`maintain`, `keep`, `keep_both`, `false_positive`, `keep_a`, `transfer`, `purge`, `purge_lite`, `exclude_and_release`, `corrected_and_release`) are unknown kinds: schema rejects them, SQL returns `ownership_kind_unavailable`, there is no adapter.

Except for `hold`, B is released only when no blocking evidence remains (`b_released`). Otherwise the case stays open (`remaining_evidence > 0`).

## RPCs (args and order in `ownership-common-v2.rpc.json`)

`ops.ownership_case_open_list_v2` 3, `ownership_case_lookup_v2` 2, `ownership_case_preview_v2` **7**, `ownership_case_resolve_v2` **9**, `ownership_resolution_status_v2` **2**, `public.internal_community_ownership_status_v2` 3, plus the non-case official-account release path: `ops.official_account_binding_lookup` 2 (added to the final design for the “ID hash → current binding” step), `ops.release_official_account_preview` **5**, `ops.release_official_account` **7**. All ops RPCs recheck `ops_admins` and the verified opaque `community_ops.session_ref`. No RPC performs an external HTTP/Auth/Kakao call.

Scope: `{type:case}` | `{type:reports, claim_refs[1..100], evidence_refs[1..100], corrects_operation_id?}` | `{type:dataset, source_party_ref, dataset_key}`. The server verifies kind↔scope, that every selected evidence belongs to the case, and that all selected evidence share **one** blocked-side report (the single X). A resolved case may be corrected only through `reports` scope with `corrects_operation_id` of its latest operation and current revisions; past audit/receipts are never overwritten and deleted raw is never auto-restored.

Preview computes impact without changing business data (a preview row and an audit read are allowed). It binds actor + `session_ref`, case/evidence/claim/content/binding/control revisions, the canonical scope, impact counts and reason digest, with a one-use `preview_token`+`confirmation_nonce` (5 minutes). `typed_text_required` is non-null only for `move_account`, `suspend_forged_account` (and the official release); the request `confirmation.typed_text` must equal it, otherwise it must be `null`. Resolve rechecks everything (case revision, each claim revision, delete inventory); stale → `ownership_preview_stale`, expired → `ownership_preview_expired`, missing/mismatched confirmation → `ownership_confirmation_required`, wrong case revision → `ownership_revision_conflict`; mutation 0 in all of them. `operation_id == resolve request_id` is the idempotency receipt: same actor/request/payload returns the stored result, a different payload is `request_conflict`; a lost response is recovered with `ownership_resolution_status_v2`.

Lock order is fixed: account advisory 3903 (sorted by user id) → auth/profile/grant/policy rows → identity locks (sorted) → raw/queue rows. No external side effect in the transaction.

## Answers fixed for the mobile client

- **`account_control_revision` is restored (D90).** The withdrawal in 9120787 is not approved. Every new business mutation carries `account_control_revision` (decimal string): the caller's own `account_upload.revision` taken from a complete own ownership-status snapshot **after** its exclusions/reupload lists were applied. It is signed on the signed routes (`/community-ingest-v3`, campaign manifest, manifest commit, reconcile, challenge respond), is part of the authenticated body and request digest of the unsigned `challenge/received` and of the v2 raw upload, and the server compares it for exact equality in the final write transaction (after the account lock, after exact-replay lookup and the current blocked check). Stale, missing or future revisions return 403 `ownership_refresh_required`; nothing is written. The server revision also increases when the account's exclusions or reupload requirements change, even while allowed. Exact stored ACK replays are returned unchanged. See `account_control_binding` in `ownership-common-v2.rpc.json`.
- **D112 legacy v2 exception (user decisions D47 and D113, 15-day grace).** The only route where ACR is not required is the v2 raw upload (`POST /community-ingest`, protocol 2), and only when ALL hold: the envelope has no `account_control_revision` key, `client_version` parses as `major.minor.patch` (optional `+build`) and is below 2.7.0 (released 2.6.x never sends the field). Such a body is accepted as legacy: the D90 revision check is skipped, the account block is NOT (403 `ownership_blocked` with `account_upload`), and per-event exclusions are still enforced at commit. A present field (even stale), a client at 2.7.0 or newer, or an unparsable version keeps the D90 behavior (403 `ownership_refresh_required`). v3 routes and every other mutation are unchanged. There is no expiry in SQL: the exception ends with the D+15 cutover (`retire_v2` / required mobile version `enforce_from`), after which Edge answers 426 `client_upgrade_required` before the RPC is reached.
- **`reupload_required[].content_revision`** is the minimum `source_revision` for the new event of that report (events with `source_revision >= content_revision`, new `event_id`/sequence). A same-revision event is accepted and parsed normally (SQL-tested); the requirement disappears only after the report is accepted. Re-reading status never creates events.

## Case note (external-action memo, D89)

`ops.ownership_case_note_add(p_actor, p_case_id, p_note, p_request_id)` (4 args) appends a server audit entry (author, time, 1–500 char note) to an open **or resolved** case. It changes no case/restriction revision and no data, so it never invalidates a preview and never releases B. Idempotent by `request_id` (= `operation_id`): same payload replays the stored receipt, a different payload is `request_conflict`. Notes appear in lookup `history` as `kind:"note"`. Use it for “A's Auth user deleted manually in Supabase on <time>”.

## Repeat-bypass closure (D89, server-internal, no wire change)

(1) A contributions-delete / binding release / official-account change does not clear an unresolved dispute: the disputed dataset and its report identities stay restricted for re-binding and re-upload until the case is resolved. (2) A private **HMAC-SHA256 of the Auth identity provider subject** (server secret key, never the raw identifier, never in any DTO/log) is stored with the restriction, so a deleted Auth user or a new UID with the same Kakao subject cannot reset an unresolved restriction; `suspend_forged_account` records it so the same Kakao account stays suspended after the operator deletes the Auth user manually.

## Own status (`POST /community-ingest-v3/ownership-status`)

Closed DTO. `account_upload` keeps the frozen five fields. `exclusions` and `reupload_required` are paged snapshots sharing `exclusions_revision` (either list changing bumps it). Request carries `snapshot_revision` (null on the first page), `after_exclusion_id`, `after_reupload_id`; response `next_exclusion_id`, `next_reupload_id`; `has_more` is true if either list has more. A changed snapshot returns `ownership_snapshot_changed`; discard the partial snapshot and start over. `reupload_required` items hold only the caller's own `report_ref`, required `content_revision`, `identity_version` (1), `reason: operator_award_to_b` and the original requirement `revision`. Re-reading never creates a new event. A server re-queue (raw still stored) never produces a `reupload_required` row. Receipt reasons stay generic policy/quality. Exact stored success ACKs are unchanged.

## claim ↔ tombstone

`private.community_ownership_accept` ignores and releases (claim `deleted`, aliases inactive, audit kept) an alias→active-claim whose **own owner/dataset/source-key** has a `community_fact_tombstones` or `community_dataset_fact_tombstones` row, in the same identity-locked transaction, so K1 delete → K2 rebinding accepts the eligible report with no `scope_mismatch`/UNIQUE conflict. Another owner's or dataset's tombstone never releases a claim. Open cases/restrictions are not auto-resolved by data deletion; the lookup shows `source_data_deleted:true`.

## Official-account release without a case

`official_account_binding_lookup(dataset_key)` → `release_official_account_preview(dataset_key, expected_user, reason, request_id)` → `release_official_account(…, preview_id, confirmation, request_id)` with typed text `A의 해당 공유 신고를 삭제하고 연결을 해제합니다`. It wraps `internal_account_release_official_account`; it does not create a case/claim and does not unblock B. A changed owner/binding/count returns `official_binding_changed`.

## Gate

`deployment_ready` stays `false` in the rpc.json until the reviewed server candidate is accepted. Consumers must still check installed arities and a live `ready:true` response. Prepared or WIP strings alone never open a gate. Not implemented by design (2.7.x): effect feed, settlement, erasure jobs, Kakao unlink, Auth admin delete.

## Account-change recovery

The account-change routes use the protected dataset release under the account and report locks. The release affects the confirmed old dataset only. Its dataset tombstones also cover stored reports that had reached the parser queue without becoming facts. An old upload session is revoked and new writes under it are refused. Exact stored ACK replay remains governed by the upload contract. The transaction retains current-dataset data, other users' data, open disputes, exclusions and reupload requirements. Normal upload authorization is required for a new connection. See [account API](../community-ingest/account-api.md#안전신문고-계정-변경-마무리).

The same-account check reads existing writer, consent, withdrawal, dispute and binding state in one database snapshot. Its result can settle the matching local pending record after user confirmation. Report data, the active writer, consent and ownership controls stay in force. Uploads from a different device go through normal writer authorization. See [account API](../community-ingest/account-api.md#안전신문고-계정-변경-마무리).
