# D77 ownership upload admission (mobile handoff)

Design: `.team/reports/ownership-block-astra.md` SHA-256 `45ef87dda0b7830126ab046cfe25d6dc271a39baa39493e1190a1c9317911ed4`.

Read-only API in `lib/community/ownership/admission.dart`:

```dart
Future<OwnershipAdmissionDecision> ownershipUploadAdmission({
  required CommunityStore store,
  AuthSessionReader? sessions,
});
```

The default reader is `ProductAuthSessionReader`; tests may supply a read-only reader. The caller supplies its already opened, bound store. The predicate opens no store, performs no HTTP/SQL writes, bootstrap or credential mutation, and mints no ticket/driver/End authority. It double-checks principal/login, canonical `meta.db_incarnation` and stable `auth_authority` across the read. The key is shared with the ownership control consumer via `ownershipUploadKey(dbUuid, ownerId)` and survives dataset/connection/login rotation for the same account/database.

`decision.mayEnter` is true **only** for `OwnershipAdmissionReason.allowed` (a valid cached server allowed control). It is an additional admission condition, never replacement authority: auth/DB-owner, user pause, consent, proof and live authenticated status before each next batch still apply. It must gate upload/evidence **server mutation** units; do not apply it to status/receipt reads, local viewing/cleanup or required End/join paths.

Non-admission enum reasons: `ownershipBlocked`, `statusUnknown`, `controlInvalid`, `authUnavailable`, `dbUnavailable`, `scopeChanged`, `storageUnavailable`. None clears a cached block or queue. In particular first-use/missing/corrupt control is not allowed: a separately permitted, bounded authenticated status check must populate a verified current control. Status/receipt reads must remain runnable while upload admission is blocked. Only the control consumer may accept a higher authenticated status allowed revision; a user UploadPause clear is unrelated.

Sol-m1c owns the `product_slice_units` / `slice_wiring` canRun integration. This handoff does not edit those files, `slice_runner`, `control`, `auth` or `consent_catchup`. An in-use original HTTP/SQL Future retains its existing M1f ownership and must still settle/join; this predicate is not a cancellation or engine-destruction API.

D83 supersedes design §5 for official sync: `SyncOperationAdmission.run` rejects a confirmed `ownershipBlocked` before the body or personal-sync lease starts, with typed `SyncAdmissionReason.ownershipBlocked`. Unknown upload admission does not change pre-existing local authentication rules. At existing asynchronous safe points the same read-only predicate latches the existing `stopRequested`/`Admission.cancelled` path; an original pending HTTP Future is still awaited. Manual/automatic callers show `공유 업로드 보류 — 운영자 문의`. Local viewing and account-change/recovery remain available; no queue, personal record, last-sync cursor, ACK or receipt is reset by denial or release.
