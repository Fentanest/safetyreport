# D77 campaign admission consumer

This consumes `ownershipUploadAdmission` from the fixed handoff commit
`d13d597765bf3fa2d47241a92ac3f08bf359e8ab`. Its implementation, reason semantics
and other ownership-owned files are unchanged.

`ProductSliceUnit.canRun` calls the predicate only for **U-N, U-R and U-C.recv**.
The user explicitly excluded U-M2: it performs local rebind/Pass/handoff rather
than a server mutation. U-C.local and U-G are also excluded. Existing status/
receipt reads, local viewing/cleanup and End/join paths are not gated by this
additional admission.

`CampaignSliceWiring.runSliceLazy` evaluates admission in the actual Running
driver after bound-store/status resolution and before returning descriptors to
the runner. A rejected descriptor is absent from native reserve/enter, ordinary
ticket preparation and its business body. Network/pause decorators are unwrapped
only to find the owning implementation. A custom registered descriptor using one
of the three server-mutation names also receives the predicate. Explicit
scheduling enable does not bypass ownership admission.

Every non-allowed reason remains denial: ownershipBlocked, statusUnknown,
controlInvalid, authUnavailable, dbUnavailable, scopeChanged and
storageUnavailable. Rejection adds only `admission:<unit>:<reason>` to the result
trace. It does not fabricate a unit handle or call recordUnitOutcome/End for an
unentered unit. No queue/control/credential/SQL writes are made by admission.

The independent bounded authenticated status read remains available before this
filter. A **verified cached control from the separate ownership consumer** is
still required: this code does not manufacture allowed state or accept an allowed
control from an unrelated response. First-use/missing/corrupt control blocks the
three units. Only the owning control consumer may persist a higher authenticated
allowed revision. Its follow-up implementation is outside the predicate handoff;
a status RPC by itself is not a cache update in this consumer.

This is additional admission, not upload authority or cancellation. Per-body
common auth, pause, consent, proof and before-next-batch live status enforcement
remain required. An already in-use original HTTP/SQL Future is not cancelled,
retired, or declared ended by this filter.

Host tests use the real product registration, common auth/native reference
lifetime and file SQLite. They seed a previously authenticated allowed control
only as an explicit external fixture prerequisite. Blocked/missing/corrupt
controls prove no reserve/enter for the three units, session/sign/data HTTP zero,
exact campaign/journal/outbox preservation, unchanged control, recorded reason,
and continued M2/local/GC entry. Separate tests preserve the predicate's original
query-only/total_changes invariants and scheduling-override denial.
