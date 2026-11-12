#ifndef SR_STORAGE_H
#define SR_STORAGE_H
#include <stdint.h>

#if defined(__GNUC__)
#define SR_EXPORT __attribute__((visibility("default"), used))
#else
#define SR_EXPORT
#endif

/* ABI 1. All exports are nonvariadic. Return 0 or a captured POSIX errno.
 * Handles are opaque process-local monotonically allocated IDs, never FDs.
 * Each successful open owns one handle. Close returns EBUSY without consuming
 * while an IO call is in flight; otherwise it consumes even on close IO error.
 * Callers must stop admission before retrying close and use the coordinator's
 * engine barrier before treating close as an owner recovery receipt.
 * All buffers are caller-owned and used only for the duration of the call.
 * Paths are UTF-8 byte spans without NUL, relative to a pinned trusted root.
 * Only root_open canonicalizes aliases. Descendant symlinks are forbidden.
 * Call from an IO worker, not the UI isolate. No operation waits for a lock.
 * Rename/unlink require the caller's exclusive family lease; this file layer
 * alone is not the owner/receipt coordinator and cannot admit SQLite opens.
 */
enum { SR_READ = 1, SR_CREATE_EXCLUSIVE = 2, SR_LOCK_FILE = 3,
       SR_DIRECTORY = 4 };
enum { SR_UNLOCK = 0, SR_SHARED = 1, SR_EXCLUSIVE = 2 };
typedef struct {
  uint64_t device, inode, size, links;
  uint32_t kind; /* SR_READ (regular) or SR_DIRECTORY */
  uint32_t reserved;
} sr_identity;

SR_EXPORT uint32_t sr_storage_abi_version(void);
/* Latched uncertain-close failure. No new admission/positive receipt until restart. */
SR_EXPORT void sr_storage_uncertain(void);
SR_EXPORT int32_t sr_sqlite_child_acquire(uint64_t,uint64_t,const uint8_t *,uint64_t,uint64_t,uint64_t *);
SR_EXPORT int32_t sr_storage_health(void);
/* 1 = lock contention, 2 = unsupported capability, 3 = other IO/policy error. */
SR_EXPORT uint32_t sr_error_kind(int32_t);
SR_EXPORT int32_t sr_root_open(const uint8_t *, uint64_t, uint64_t *);
SR_EXPORT int32_t sr_open(uint64_t, const uint8_t *, uint64_t, uint32_t,
                          uint64_t *);
SR_EXPORT int32_t sr_close(uint64_t);
/* iOS: observed protection class (3 = until first unlock). macOS: ENOTSUP. */
SR_EXPORT int32_t sr_protection_class(uint64_t, uint32_t *);
SR_EXPORT int32_t sr_stat(uint64_t, sr_identity *);
SR_EXPORT int32_t sr_matches(uint64_t, const uint8_t *, uint64_t, uint64_t);
SR_EXPORT int32_t sr_read(uint64_t, uint8_t *, uint64_t, uint64_t *);
SR_EXPORT int32_t sr_write(uint64_t, const uint8_t *, uint64_t);
SR_EXPORT int32_t sr_sync(uint64_t); /* file fsync + FULLFSYNC; directory fsync */
SR_EXPORT int32_t sr_range(uint64_t, uint32_t, uint32_t);
SR_EXPORT int32_t sr_mkdir(uint64_t, const uint8_t *, uint64_t);
SR_EXPORT int32_t sr_rename(uint64_t, const uint8_t *, uint64_t,
                            const uint8_t *, uint64_t);
SR_EXPORT int32_t sr_unlink(uint64_t, const uint8_t *, uint64_t);
/* Owner barrier and lease ABI. Tokens are opaque, never lock handles. A detach
 * returning EBUSY has closed admission; the last ticket completion marks it
 * detached. Detach never closes SQLite or releases leases. No TTL recovery.
 * A release is idempotent for the same owner, including after detach.
 * This primitive layer does NOT yet authorize product database opens. */
enum { SR_CONNECTION = 1, SR_DRAIN = 2, SR_EXCHANGE = 3,
       SR_ACTIVITY = 4, SR_WRITE_EXCLUSIVE = 5, SR_ADMISSION = 6, SR_BORROWED = 7 };
SR_EXPORT int32_t sr_owner_register(uint64_t *);
SR_EXPORT int32_t sr_owner_enter(uint64_t, uint64_t *);
SR_EXPORT int32_t sr_owner_detach(uint64_t);
/* 0 admitting, 1 barrier pending, 2 detached. */
SR_EXPORT int32_t sr_owner_state(uint64_t, uint32_t *);
SR_EXPORT int32_t sr_lease_acquire(uint64_t, uint64_t, const uint8_t *, uint64_t,
                                  uint32_t, uint64_t, uint64_t *);
SR_EXPORT int32_t sr_lease_check(uint64_t, uint64_t);
SR_EXPORT int32_t sr_lease_release(uint64_t, uint64_t);

enum { SR_HANDLE = 1, SR_PENDING = 2, SR_RAW = 3, SR_SCOPE = 4, SR_WRITE_TAG = 5 };
SR_EXPORT int32_t sr_lease_acquire_tagged(uint64_t, uint64_t, const uint8_t *, uint64_t,
    uint32_t, uint64_t, uint32_t, const uint8_t *, uint64_t, int64_t, uint64_t *);
SR_EXPORT int32_t sr_lease_tag(uint64_t, uint64_t, uint32_t, const uint8_t *, uint64_t, int64_t);

typedef struct {
  uint64_t claim, operation, revision, released_total;
  int64_t released, at;
  uint32_t takeover, reserved;
} sr_claim_info;
typedef struct { int64_t id; uint32_t role, reserved; } sr_closed_resource;
typedef struct {
  uint64_t id, owner, parent, root_device, root_inode, lock_device, lock_inode;
  int64_t resource;
  uint32_t kind, role, state, reserved;
  char host[65], path[1024];
} sr_lease_info;
SR_EXPORT int32_t sr_claim_begin(uint64_t, uint64_t, const uint8_t *, uint64_t, sr_claim_info *);
SR_EXPORT int32_t sr_claim_result(uint64_t, const uint8_t *, uint64_t, sr_claim_info *);
SR_EXPORT int32_t sr_claim_done(uint64_t, uint64_t, int64_t);
SR_EXPORT int32_t sr_reclaim_finish(uint64_t, uint64_t, uint64_t, uint64_t,
  const uint8_t *, uint64_t, const uint8_t *, uint64_t, const sr_closed_resource *, uint64_t, uint64_t *);
SR_EXPORT int32_t sr_exchange_adopt(uint64_t, uint64_t, uint64_t, uint64_t,
  const uint8_t *, uint64_t, uint64_t *, uint64_t *);
/* Enumerations are observational snapshots, never evidence authorizing release.
 * Every mutation above revalidates under the process registry mutex. */
SR_EXPORT int32_t sr_registry_list(uint64_t, sr_lease_info *);
SR_EXPORT int32_t sr_registry_counts(uint64_t *, uint64_t *);
SR_EXPORT int32_t sr_registry_snapshot(sr_lease_info *, uint64_t, uint64_t *, uint64_t *, uint64_t *);

SR_EXPORT int32_t sr_io_worker_register(uint64_t, uint64_t *);
SR_EXPORT int32_t sr_io_worker_root(uint64_t, const uint8_t *, uint64_t, uint64_t *);
SR_EXPORT int32_t sr_io_worker_open(uint64_t, uint64_t, const uint8_t *, uint64_t, uint32_t, uint64_t *);
SR_EXPORT int32_t sr_io_worker_close(uint64_t, uint64_t);
/* Called by an independent exit observer, AFTER actual worker/creator exit.
 * Never convert an uncertain close to an owner/SQLite recovery receipt. */
SR_EXPORT int32_t sr_io_worker_reap(uint64_t);
SR_EXPORT int32_t sr_owner_creator_exit(uint64_t);

SR_EXPORT int32_t sr_tree_create(uint64_t,uint64_t,const uint8_t *,uint64_t,const uint8_t *,uint64_t,uint32_t,uint8_t *,uint64_t,uint64_t *);
SR_EXPORT int32_t sr_tree_begin(uint64_t,uint64_t,const uint8_t *,uint64_t,uint32_t,const uint64_t *,uint64_t,uint64_t *);
SR_EXPORT int32_t sr_tree_end(uint64_t,uint64_t,uint64_t);
SR_EXPORT int32_t sr_tree_check(uint64_t,uint64_t,const uint8_t *,uint64_t,const uint64_t *,uint64_t,uint32_t);
SR_EXPORT int32_t sr_tree_remove_empty(uint64_t,uint64_t,const uint8_t *,uint64_t,uint64_t);
SR_EXPORT int32_t sr_tree_remove(uint64_t,uint64_t,const uint8_t *,uint64_t,uint64_t);
SR_EXPORT int32_t sr_private_activity_begin(uint64_t,uint64_t,const uint8_t *,uint64_t,uint64_t *);
SR_EXPORT int32_t sr_private_activity_end(uint64_t,uint64_t);
SR_EXPORT int32_t sr_io_worker_open_permitted(uint64_t,uint64_t,const uint8_t *,uint64_t,uint32_t,const uint64_t *,uint64_t,uint64_t *);
SR_EXPORT int32_t sr_io_worker_path(uint64_t,uint64_t,uint32_t,const uint8_t *,uint64_t,const uint8_t *,uint64_t,const uint64_t *,uint64_t);
#endif
