/// The one upload lease length.
///
/// A sender renews this lease before every egress (and at the fences where the
/// remaining time is checked). The length therefore has to be longer than the
/// HTTP response upper bound, with room for one more request: an expired lease
/// means the previous owner has not been able to renew and a successor may
/// take over. It must stay short enough that a frozen process cannot block the
/// next run for minutes after the OS gives the app CPU again.
///
/// 120 s = two 30 s response windows + 60 s of local work. The invariant is
/// asserted in test/community/upload/upload_lease_boundary_test.dart.
const Duration uploadLeaseDuration = Duration(seconds: 120);

/// A read-only `current()` renews only when less than this is left. Every send
/// and every fenced write renews anyway.
const Duration uploadLeaseRenewBefore = Duration(seconds: 60);

/// The response upper bound shared by the v3 client and the ingest client.
/// Both clients use this as their default timeout, so the lease invariant is
/// tied to the value the senders actually use.
const Duration uploadRequestResponseLimit = Duration(seconds: 30);
