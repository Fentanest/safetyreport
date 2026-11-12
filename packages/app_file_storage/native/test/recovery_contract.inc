static void recovery_contract(uint64_t root) {
  uint64_t dead, next, third, pending, write, guard, released, d, ex, borrow, ticket;
  const uint8_t *host = (const uint8_t *)"abcdef0123456789";
  uint64_t hn = strlen((const char *)host);
  sr_claim_info claim, takeover, last_result;
  sr_closed_resource receipt = {.id = 41, .role = SR_PENDING};
  OK(sr_owner_register(&dead)); OK(sr_owner_register(&next)); OK(sr_owner_register(&third));
  OK(sr_lease_acquire_tagged(dead, root, BYTES("receipt.lock"), SR_CONNECTION, 0,
      SR_PENDING, host, hn, 41, &pending));
  OK(sr_lease_acquire(dead, 0, NULL, 0, SR_ACTIVITY, pending, &write));
  uint64_t count, detaching, claims;
  assert(sr_registry_snapshot(NULL, 0, &count, &detaching, &claims) == ENOBUFS);
  assert(count == 2 && !detaching && !claims);
  sr_lease_info rows[2];
  OK(sr_registry_snapshot(rows, 2, &count, &detaching, &claims));
  assert(count == 2 && rows[0].id == write && rows[1].id == pending &&
         rows[1].role == SR_PENDING && rows[1].resource == 41 &&
         !strcmp(rows[1].host, (const char *)host) && !strcmp(rows[1].path, "receipt.lock"));

  assert(sr_lease_tag(dead, pending, SR_HANDLE, BYTES("ffffffff"), 99) == EINVAL);
  OK(sr_lease_tag(dead, pending, SR_HANDLE, host, hn, 99));
  OK(sr_claim_begin(next, root, BYTES("receipt.lock"), &claim));
  coordinator_busy(sr_claim_begin(third, root, BYTES("receipt.lock"), &takeover));
  coordinator_busy(sr_claim_begin(next, root, BYTES("receipt.lock"), &takeover));
  coordinator_busy(sr_reclaim_finish(next, claim.claim, dead, root, BYTES("receipt.lock"), host, hn, &receipt, 1, &released));
  OK(sr_owner_enter(dead, &ticket)); coordinator_busy(sr_owner_detach(dead));
  coordinator_busy(sr_reclaim_finish(next, claim.claim, dead, root, BYTES("receipt.lock"), host, hn, &receipt, 1, &released));
  OK(sr_lease_release(dead, ticket));
  // A late reservation receipt does not close a now-tagged SQLite handle.
  OK(sr_reclaim_finish(next, claim.claim, dead, root, BYTES("receipt.lock"), host, hn, &receipt, 1, &released));
  assert(!released);
  receipt.role = SR_HANDLE; receipt.id = 99;
  OK(sr_reclaim_finish(next, claim.claim, dead, root, BYTES("receipt.lock"), BYTES("ffffffff"), &receipt, 1, &released));
  assert(!released);
  // A dead claimant is taken over with the same helper operation id.
  OK(sr_owner_detach(next));
  OK(sr_claim_begin(third, root, BYTES("receipt.lock"), &takeover));
  assert(takeover.takeover && takeover.operation == claim.operation && takeover.claim != claim.claim);
  coordinator_busy(sr_reclaim_finish(next, claim.claim, dead, root, BYTES("receipt.lock"), host, hn, &receipt, 1, &released));
  OK(sr_reclaim_finish(third, takeover.claim, dead, root, BYTES("receipt.lock"), host, hn, &receipt, 1, &released));
  assert(released == 2); // real handle receipt also proves that handle's writes
  OK(sr_reclaim_finish(third, takeover.claim, dead, root, BYTES("receipt.lock"), host, hn, &receipt, 1, &released)); assert(!released);
  OK(sr_claim_done(third, takeover.claim, 2)); OK(sr_claim_done(third, takeover.claim, 2));
  OK(sr_claim_result(root, BYTES("receipt.lock"), &last_result));
  assert(last_result.revision == 1 && last_result.released_total == 2 && last_result.operation == claim.operation);
  OK(sr_claim_begin(third, root, BYTES("receipt.lock"), &claim));
  OK(sr_claim_result(root, BYTES("receipt.lock"), &last_result));
  assert(last_result.operation == takeover.operation); // active claim doesn't overwrite last result
  OK(sr_claim_done(third, claim.claim, -1));
  OK(sr_claim_result(root, BYTES("receipt.lock"), &last_result)); assert(last_result.revision == 1);
  OK(sr_unlink(root, BYTES("receipt.lock")));

  OK(sr_owner_register(&dead));
  OK(sr_lease_acquire(dead, root, BYTES("adopt.lock"), SR_DRAIN, 0, &d));
  OK(sr_lease_acquire(dead, 0, NULL, 0, SR_EXCHANGE, d, &ex));
  OK(sr_lease_acquire_tagged(dead, 0, NULL, 0, SR_BORROWED, ex, SR_SCOPE, host, hn, 41, &borrow));
  OK(sr_lease_acquire_tagged(third, root, BYTES("other.lock"), SR_CONNECTION, 0, SR_RAW, host, hn, 41, &guard));
  OK(sr_owner_detach(dead));
  OK(sr_claim_begin(third, root, BYTES("adopt.lock"), &claim));
  uint64_t adopted_drain, adopted_exchange;
  coordinator_busy(sr_exchange_adopt(third, claim.claim, dead, root, BYTES("adopt.lock"), &adopted_drain, &adopted_exchange));
  receipt.role = SR_PENDING; receipt.id = 41;
  OK(sr_reclaim_finish(third, claim.claim, dead, root, BYTES("adopt.lock"), host, hn, &receipt, 1, &released)); assert(released == 1);
  OK(sr_lease_check(third, guard)); // same host/id in another family untouched
  uint64_t observer = open_file(root, "adopt.lock", SR_LOCK_FILE);
  busy(sr_range(observer, 0, SR_SHARED)); busy(sr_range(observer, 1, SR_SHARED));
  OK(sr_exchange_adopt(third, claim.claim, dead, root, BYTES("adopt.lock"), &adopted_drain, &adopted_exchange));
  assert(adopted_drain == d && adopted_exchange == ex);
  busy(sr_range(observer, 0, SR_SHARED)); busy(sr_range(observer, 1, SR_SHARED));
  assert(sr_lease_release(dead, ex) == ENOENT);
  OK(sr_lease_check(third, ex));
  OK(sr_lease_release(third, ex)); OK(sr_lease_release(third, d));
  OK(sr_range(observer, 0, SR_EXCLUSIVE)); OK(sr_close(observer));
  OK(sr_claim_done(third, claim.claim, 1)); OK(sr_lease_release(third, guard));
  OK(sr_owner_detach(third)); assert(slots == NULL);
  OK(sr_unlink(root, BYTES("adopt.lock"))); OK(sr_unlink(root, BYTES("other.lock")));
  puts("PASS reservation/handle late ACK / exact host+resource receipts / claim takeover / results / borrowed close / OFD-preserving adopt");
}
