# D251 V4 shared control history restart

Appendix to [CREATION-SCOPE.md](CREATION-SCOPE.md), section F7.

- **D251 V4 — shared control history restart.** Android SharingSetupScreen offers a restart after the
  ordinary five-target evaluation and request/transfer handling. The separate proof accepts only the
  original `control_family_lost` or `legacy_adoption_in_progress` readings with all four control
  family names absent. It requires verified installation history and either empty control lineage or
  the one matching pinned `NONE/PLANNED` plan. Fresh genesis, D370 open, another manifest, differing
  source identity, unsupported shapes and incomplete reads exclude the new offer.
- **All-scope obligations.** A verified private SQLite copy and nonmutating secure reads must establish
  idle across full-sync jobs, SQL runs and outbox, source queues and handoff, V3 client state, polling,
  raw capture and attestation/auth state. Only a verified terminal receipt ends its polling obligation.
  Matching is scoped to the stored scope and the event ID. Any unclassified persisted obligation
  keeps the offer and application closed.
- **Request and publication.** The existing confirmation slot also accepts integer `formatVersion: 2`.
  The fixed reason is `shared_control_history_blocked`. The nine keys are `formatVersion`,
  `restartId`, `eligibility`, `state`, `requestedAtSec`, `failedStarts`, `quarantineId`,
  `outcome`, and `sourceRef` (the canonical 64-character lower-case SHA-256 identity).
  Recheck the request, shared sources and obligations after the cold claim and writer drain.
  The authenticated foreground engine owns the auth latch, personal exchange and shared creation-slot
  lock while the OWNER publishes the new manifest. The confirmed request is the authority for a
  manifest with route `userRestart`, reason `user_confirmed_shared_control_history_restart`, and
  the same ID and `sourceRef`. Its entries exclude the four control files, and its list can be empty.
  Published manifests resume by their own ID and proof. An unconsumed complete manifest permits
  one existing D274 genesis. Ordinary v1 manifests continue to require a moved control file
  for genesis. Personal files, personal creation-scope records and work logs stay in place.
