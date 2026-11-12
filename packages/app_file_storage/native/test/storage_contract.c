/* Standalone Darwin contract harness, synthetic data only. Include the same
 * production core with syscall fault seams confined to this translation unit. */
#include <assert.h>
#include <TargetConditionals.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
static int write_fault, sync_fault, rename_fault, full_sync_fault, close_fault;
static pthread_mutex_t test_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t test_condition = PTHREAD_COND_INITIALIZER;
static int paused, resume_write;
static ssize_t test_write(int fd, const void *p, size_t n) {
  if (write_fault == 5) {
    pthread_mutex_lock(&test_mutex);
    paused = 1; pthread_cond_broadcast(&test_condition);
    while (!resume_write) pthread_cond_wait(&test_condition, &test_mutex);
    pthread_mutex_unlock(&test_mutex);
  }
  if (write_fault == 1) { write_fault = 2; errno = EINTR; return -1; }
  if (write_fault == 2 && n > 3) n = 3;
  if (write_fault == 3) { errno = ENOSPC; return -1; }
  if (write_fault == 4) return 0;
  return write(fd, p, n);
}
static int test_close(int fd) {
  int result=close(fd);
  if(close_fault) { close_fault=0;errno=EIO;return -1; }
  return result;
}
static int test_sync(int fd) {
  if (sync_fault) { errno = EIO; return -1; }
  return fsync(fd);
}
static int test_rename(int ad, const char *a, int bd, const char *b) {
  if (rename_fault) { errno = EXDEV; return -1; }
  return renameat(ad, a, bd, b);
}
static int test_full_sync(int fd) {
  if (full_sync_fault) { errno = ENOTSUP; return -1; }
  return fcntl(fd, F_FULLFSYNC);
}
#if TARGET_OS_IOS
static int protection_fault;
static int test_set_protection(int fd, int value) {
  if (protection_fault) { errno = EACCES; return -1; }
  return fcntl(fd, F_SETPROTECTIONCLASS, value);
}
#define SR_SET_PROTECTION(fd, value) test_set_protection(fd, value)
#endif
#define SR_FULL_SYNC(fd) test_full_sync(fd)
#define close test_close
#define write test_write
#define fsync test_sync
#define renameat test_rename
#include "../sr_storage.c"
#undef close
#undef write
#undef fsync
#undef renameat

#define BYTES(s) (const uint8_t *)(s), strlen(s)
#define OK(call) do { int result = (call); if (result) { \
  fprintf(stderr, "%s:%d %s errno=%d\n", __FILE__, __LINE__, #call, result); abort(); \
} } while (0)
static uint64_t open_file(uint64_t root, const char *name, uint32_t purpose) {
  uint64_t h; OK(sr_open(root, BYTES(name), purpose, &h)); return h;
}
static void busy(int error) { assert(error == EAGAIN || error == EACCES); }
static void *writer_thread(void *arg) {
  uint64_t *id = arg; OK(sr_write(*id, BYTES("worker"))); return NULL;
}
/* Independent observation: never ask the product handle registry whether an
 * inode is still open, including an unlinked FD where F_GETPATH may fail. */
static int observed_fds(sr_identity identity) {
  int found = 0, limit = getdtablesize();
  for (int fd = 0; fd < limit; ++fd) {
    struct stat s;
    if (!fstat(fd, &s) && (uint64_t)(uint32_t)s.st_dev == identity.device &&
        s.st_ino == identity.inode) ++found;
  }
  return found;
}

static void coordinator_busy(int error) { assert(error == EBUSY || error == EAGAIN || error == EACCES); }
static void *coordinator_thread(void *context) {
  uint64_t root = *(uint64_t *)context;
  uint64_t owner; OK(sr_owner_register(&owner));
  for (int i = 0; i < 32; ++i) {
    uint64_t ticket, connection, activity;
    OK(sr_owner_enter(owner, &ticket));
    OK(sr_lease_acquire(owner, root, BYTES("parallel.lock"), SR_CONNECTION, 0, &connection));
    OK(sr_lease_acquire(owner, 0, NULL, 0, SR_ACTIVITY, connection, &activity));
    OK(sr_lease_release(owner, activity));
    OK(sr_lease_release(owner, connection));
    OK(sr_lease_release(owner, ticket));
  }
  OK(sr_owner_detach(owner)); return NULL;
}
static void coordinator_contract(uint64_t root) {
  uint64_t a, b, c1, c2, drain, exchange, activity, exclusive, ticket, denied;
  uint32_t state;
  OK(sr_owner_register(&a)); OK(sr_owner_register(&b)); assert(a && b && a != b);
  OK(sr_owner_enter(a, &ticket));
  OK(sr_lease_acquire(a, root, BYTES("owner.lock"), SR_CONNECTION, 0, &c1));
  OK(sr_lease_acquire(a, root, BYTES("owner.lock"), SR_CONNECTION, 0, &c2));
  OK(sr_lease_acquire(a, 0, NULL, 0, SR_ACTIVITY, c1, &activity));
  coordinator_busy(sr_lease_release(a, c1));
  coordinator_busy(sr_lease_acquire(a, 0, NULL, 0, SR_WRITE_EXCLUSIVE, c2, &denied));
  assert(denied == 0);
  OK(sr_lease_release(a, activity)); OK(sr_lease_release(a, activity));
  OK(sr_lease_acquire(a, 0, NULL, 0, SR_WRITE_EXCLUSIVE, c2, &exclusive));
  OK(sr_lease_acquire(b, root, BYTES("owner.lock"), SR_DRAIN, 0, &drain));
  coordinator_busy(sr_lease_acquire(b, 0, NULL, 0, SR_EXCHANGE, drain, &denied));
  coordinator_busy(sr_lease_acquire(a, root, BYTES("owner.lock"), SR_CONNECTION, 0, &denied));
  coordinator_busy(sr_owner_detach(a)); OK(sr_owner_state(a, &state)); assert(state == 1);
  coordinator_busy(sr_owner_enter(a, &denied));
  coordinator_busy(sr_lease_check(a, c1));
  OK(sr_lease_release(a, ticket)); OK(sr_owner_state(a, &state)); assert(state == 2);
  /* detach/barrier completion is NOT a SQLite-close receipt. */
  coordinator_busy(sr_lease_acquire(b, 0, NULL, 0, SR_EXCHANGE, drain, &denied));
  OK(sr_lease_release(a, c1));
  coordinator_busy(sr_lease_release(a, c2));
  OK(sr_lease_release(a, exclusive)); OK(sr_lease_release(a, c2));
  OK(sr_lease_acquire(b, 0, NULL, 0, SR_EXCHANGE, drain, &exchange));
  coordinator_busy(sr_lease_release(b, drain));
  assert(sr_lease_release(a, exchange) == ENOENT);
  OK(sr_lease_release(b, exchange)); OK(sr_lease_release(b, drain));
  OK(sr_owner_detach(b)); OK(sr_owner_detach(b));
  /* Same-owner drain must not upgrade its own connection lock. */
  OK(sr_owner_register(&a));
  OK(sr_lease_acquire(a, root, BYTES("owner.lock"), SR_CONNECTION, 0, &c1));
  OK(sr_lease_acquire(a, root, BYTES("owner.lock"), SR_DRAIN, 0, &drain));
  coordinator_busy(sr_lease_acquire(a, 0, NULL, 0, SR_EXCHANGE, drain, &denied));
  OK(sr_lease_release(a, c1));
  OK(sr_lease_acquire(a, 0, NULL, 0, SR_EXCHANGE, drain, &exchange));
  OK(sr_lease_release(a, exchange)); OK(sr_lease_release(a, drain));
  /* Replacing the lock inode while held fails even for a different owner. */
  OK(sr_lease_acquire(a, root, BYTES("owner.lock"), SR_CONNECTION, 0, &c1));
  OK(sr_owner_register(&b));
  OK(sr_rename(root, BYTES("owner.lock"), BYTES("old-owner.lock")));
  uint64_t replacement = open_file(root, "owner.lock", SR_LOCK_FILE);
  OK(sr_close(replacement));
  assert(sr_lease_check(a, c1) == ESTALE);
  assert(sr_lease_acquire(b, root, BYTES("owner.lock"), SR_CONNECTION, 0, &denied) == ESTALE);
  OK(sr_lease_release(a, c1));
  OK(sr_unlink(root, BYTES("owner.lock")));
  OK(sr_unlink(root, BYTES("old-owner.lock")));
  OK(sr_owner_detach(a)); OK(sr_owner_detach(b));
  pthread_t threads[4];
  for (unsigned i = 0; i < 4; ++i) assert(!pthread_create(&threads[i], NULL, coordinator_thread, &root));
  for (unsigned i = 0; i < 4; ++i) assert(!pthread_join(threads[i], NULL));
  assert(slots == NULL); /* No private lock/root FD retained after last ref. */
  OK(sr_unlink(root, BYTES("parallel.lock")));
  puts("PASS coordinator shared refs / child barriers / drain / detached lease retention / inode replacement");
}

static void io_worker_contract(uint64_t root, const char *path) {
  uint64_t owner, other, worker, worker_root, orphan, ticket, connection, drain, denied;
  uint32_t state;
  OK(sr_owner_register(&owner)); OK(sr_owner_register(&other));
  OK(sr_owner_enter(owner, &ticket));
  OK(sr_lease_acquire(owner, root, BYTES("io-owner.lock"), SR_CONNECTION, 0, &connection));
  OK(sr_io_worker_register(owner, &worker));
  OK(sr_io_worker_root(worker, BYTES(path), &worker_root));
  OK(sr_io_worker_open(worker, worker_root, BYTES("orphan-io"), SR_CREATE_EXCLUSIVE, &orphan));
  OK(sr_write(orphan, BYTES("preserve complete bytes")));
  OK(sr_sync(orphan));
  coordinator_busy(sr_owner_creator_exit(owner));
  OK(sr_owner_state(owner, &state)); assert(state == 1);
  coordinator_busy(sr_io_worker_open(worker, worker_root, BYTES("must-not-create"), SR_CREATE_EXCLUSIVE, &denied));
  OK(sr_lease_acquire(other, root, BYTES("io-owner.lock"), SR_DRAIN, 0, &drain));
  coordinator_busy(sr_lease_acquire(other, 0, NULL, 0, SR_EXCHANGE, drain, &denied));
  // Actual-exit receipt closes orphan file handles and only admission tickets.
  OK(sr_io_worker_reap(worker)); OK(sr_io_worker_reap(worker));
  OK(sr_owner_state(owner, &state)); assert(state == 2);
  sr_identity identity; assert(sr_stat(orphan, &identity) == EBADF);
  assert(sr_stat(worker_root, &identity) == EBADF);
  OK(sr_lease_release(owner, ticket)); // completion replay after observer cleanup
  coordinator_busy(sr_lease_acquire(other, 0, NULL, 0, SR_EXCHANGE, drain, &denied));
  OK(sr_lease_release(owner, connection)); OK(sr_lease_release(other, drain));
  uint64_t preserved = open_file(root, "orphan-io", SR_READ);
  OK(sr_stat(preserved, &identity)); assert(identity.size == strlen("preserve complete bytes"));
  OK(sr_close(preserved)); OK(sr_unlink(root, BYTES("orphan-io")));
  OK(sr_unlink(root, BYTES("io-owner.lock"))); OK(sr_owner_detach(other));
  puts("PASS actual file-worker exit receipt / orphan FD close / barrier completion / SQLite leases retained");
}

static void root_name_contract(uint64_t root, const char *path) {
  OK(sr_mkdir(root, BYTES("pinned-root")));
  char original[PATH_MAX], moved[PATH_MAX];
  assert(strlen(path) + 32 < PATH_MAX);
  snprintf(original, sizeof(original), "%s/pinned-root", path);
  snprintf(moved, sizeof(moved), "%s/moved-root", path);
  uint64_t pinned, denied;
  OK(sr_root_open(BYTES(original), &pinned));
  assert(rename(original, moved) == 0);
  assert(sr_open(pinned, BYTES("must-not-create"), SR_CREATE_EXCLUSIVE, &denied) == ESTALE);
  assert(mkdir(original, 0700) == 0);
  uint64_t replacement_root=0;
  assert(sr_root_open(BYTES(original),&replacement_root)==ESTALE && !replacement_root);
  assert(sr_open(pinned, BYTES("must-not-create"), SR_CREATE_EXCLUSIVE, &denied) == ESTALE);
  OK(sr_close(pinned));
  assert(rmdir(original) == 0 && rmdir(moved) == 0);
  puts("PASS pinned root rename/replacement rejects admission without touching either tree");
}

static void close_health_contract(uint64_t root) {
  pid_t child=fork();assert(child>=0);
  if(!child) {
    uint64_t owner,worker,h,ticket;
    OK(sr_owner_register(&owner));OK(sr_owner_enter(owner,&ticket));
    OK(sr_io_worker_register(owner,&worker));
    OK(sr_io_worker_open(worker,root,BYTES("close-fault"),SR_CREATE_EXCLUSIVE,&h));
    close_fault=1; // the internal read/write pin duplicate's close, not sr_close
    assert(sr_write(h,BYTES("preserved"))==EIO);
    assert(sr_storage_health()==EIO);
    assert(sr_owner_detach(owner)==EIO);
    assert(sr_owner_creator_exit(owner)==EIO);
    assert(sr_io_worker_reap(worker)==EIO);
    uint64_t denied;assert(sr_owner_enter(owner,&denied)!=0 && !denied);
    uint32_t state;OK(sr_owner_state(owner,&state));assert(state!=2);
    _exit(0); // only process exit clears uncertain descriptor ownership
  }
  int status;assert(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
  assert(sr_storage_health()==0); // independent parent process remains healthy
  OK(sr_unlink(root,BYTES("close-fault")));
  puts("PASS internal duplicate close IO error propagates / health latch / no owner or worker receipt / process isolation");
}

#include "recovery_contract.inc"
#include "owned_tree_contract.inc"

int main(void) {
  char template[] = "/tmp/sr-storage-contract-XXXXXX";
  char *path = mkdtemp(template); assert(path);
  uint64_t root; OK(sr_root_open(BYTES(path), &root));
  uint32_t protection = 99;
#if TARGET_OS_IOS
  OK(sr_protection_class(root, &protection)); assert(protection == 3);
#else
  assert(sr_protection_class(root, &protection) == ENOTSUP);
  assert(protection == 0);
#endif
  assert(sr_protection_class(UINT64_MAX, &protection) == EBADF);
  assert(sr_protection_class(root, NULL) == EINVAL);
  assert(sr_storage_abi_version() == 1);
  assert(sizeof(sr_identity) == 40);
  uint64_t h = 17;
  const char *invalid[] = {"", "/absolute", "../a", "a/..", "./a", "a//b", "a/"};
  for (size_t i = 0; i < sizeof(invalid)/sizeof(*invalid); ++i) {
    assert(sr_open(root, BYTES(invalid[i]), SR_READ, &h) == EINVAL); assert(h == 0);
  }
  assert(sr_open(root, (const uint8_t *)"a\0b", 3, SR_READ, &h) == EINVAL);
  assert(sr_open(root, (const uint8_t *)"\xc0\xaf", 2, SR_READ, &h) == EINVAL);
  assert(sr_open(root, (const uint8_t *)"\xed\xa0\x80", 3, SR_READ, &h) == EINVAL);
  assert(sr_root_open(BYTES("relative"), &h) == EINVAL);
  puts("PASS ABI / NUL / relative path policy / trusted root alias");

  OK(sr_mkdir(root, BYTES("nested")));
  uint64_t file = open_file(root, "nested/data", SR_CREATE_EXCLUSIVE);
#if TARGET_OS_IOS
  OK(sr_protection_class(file, &protection)); assert(protection == 3);
  uint64_t protected_dir = open_file(root, "nested", SR_DIRECTORY);
  OK(sr_protection_class(protected_dir, &protection)); assert(protection == 3);
  OK(sr_close(protected_dir));
  protection_fault = 1;
  assert(sr_open(root, BYTES("protection-failed"), SR_CREATE_EXCLUSIVE, &h) == EACCES);
  assert(h == 0); /* Never return a handle after protection failure. */
  protection_fault = 0;
  /* Failed creation is preserved, not silently deleted/replaced. */
  uint64_t preserved = open_file(root, "protection-failed", SR_READ);
  OK(sr_protection_class(preserved, &protection)); assert(protection == 3);
  OK(sr_close(preserved));
  OK(sr_unlink(root, BYTES("protection-failed")));
  puts("PASS iOS FD protection C: root / directory / file / failure preserves file and refuses handle");
#endif
  assert(sr_open(root, BYTES("nested/data"), SR_CREATE_EXCLUSIVE, &h) == EEXIST);
  write_fault = 1; OK(sr_write(file, BYTES("synthetic 한글\n"))); write_fault = 0;
  OK(sr_sync(file));
  sr_identity original; OK(sr_stat(file, &original));
  assert(original.size == strlen("synthetic 한글\n") && original.links == 1);
  OK(sr_matches(root, BYTES("nested/data"), file));
  uint64_t reader = open_file(root, "nested/data", SR_READ);
  uint8_t data[128]; uint64_t count;
  OK(sr_read(reader, data, sizeof(data), &count));
  assert(count == original.size && !memcmp(data, "synthetic 한글\n", count));
  OK(sr_read(reader, data, sizeof(data), &count)); assert(count == 0);
  OK(sr_close(reader)); assert(sr_close(reader) == EBADF);
  assert(sr_stat(reader, &original) == EBADF);
  puts("PASS checked FD / short write / EINTR / UTF-8 bytes / EOF / stale handle");

  write_fault = 3; assert(sr_write(file, BYTES("x")) == ENOSPC);
  write_fault = 4; assert(sr_write(file, BYTES("x")) == EIO); write_fault = 0;
  sync_fault = 1; assert(sr_sync(file) == EIO); sync_fault = 0;
  full_sync_fault = 1; assert(sr_sync(file) == ENOTSUP); full_sync_fault = 0;
  full_sync_fault = 1;
  assert(sr_sync(root) == ENOTSUP);
  assert(sr_mkdir(root, BYTES("fullsync-failed-dir")) == ENOTSUP);
  uint64_t sync_entry = open_file(root, "fullsync-source", SR_CREATE_EXCLUSIVE);
  OK(sr_close(sync_entry));
  assert(sr_rename(root, BYTES("fullsync-source"), BYTES("fullsync-target")) == ENOTSUP);
  assert(sr_unlink(root, BYTES("fullsync-target")) == ENOTSUP);
  full_sync_fault = 0;
  char failed_dir[PATH_MAX];
  snprintf(failed_dir, sizeof(failed_dir), "%s/fullsync-failed-dir", path);
  assert(rmdir(failed_dir) == 0);
  OK(sr_sync(file)); OK(sr_sync(root));
  puts("PASS ENOSPC / zero write / sync failure / FULLFSYNC unsupported fails closed / directory fsync");

  uint64_t worker_file = open_file(root, "worker", SR_CREATE_EXCLUSIVE);
  pthread_t thread; write_fault = 5;
  assert(pthread_create(&thread, NULL, writer_thread, &worker_file) == 0);
  pthread_mutex_lock(&test_mutex);
  while (!paused) pthread_cond_wait(&test_condition, &test_mutex);
  pthread_mutex_unlock(&test_mutex);
  assert(sr_close(worker_file) == EBUSY);
  pthread_mutex_lock(&test_mutex);
  resume_write = 1; pthread_cond_broadcast(&test_condition);
  pthread_mutex_unlock(&test_mutex);
  assert(pthread_join(thread, NULL) == 0); write_fault = 0;
  OK(sr_close(worker_file)); OK(sr_unlink(root, BYTES("worker")));
  puts("PASS concurrent IO keeps handle alive / close refuses before IO completion");

  char link_path[PATH_MAX], data_path[PATH_MAX], nested[PATH_MAX];
  snprintf(link_path, sizeof(link_path), "%s/link", path);
  snprintf(data_path, sizeof(data_path), "%s/nested/data", path);
  snprintf(nested, sizeof(nested), "%s/nested", path);
  assert(symlink(nested, link_path) == 0);
  assert(sr_open(root, BYTES("link/data"), SR_READ, &h) != 0);
  assert(unlink(link_path) == 0);
  assert(symlink(data_path, link_path) == 0);
  assert(sr_open(root, BYTES("link"), SR_READ, &h) != 0);
  assert(sr_unlink(root, BYTES("link")) == EINVAL);
  assert(unlink(link_path) == 0);
  assert(link(data_path, link_path) == 0);
  assert(sr_open(root, BYTES("nested/data"), SR_LOCK_FILE, &h) == EMLINK);
  assert(unlink(link_path) == 0);
  assert(mkfifo(link_path, 0600) == 0);
  assert(sr_open(root, BYTES("link"), SR_READ, &h) == EINVAL);
  assert(unlink(link_path) == 0);
  puts("PASS descendant symlink / final symlink / hard link / FIFO rejection");

  uint64_t replacement = open_file(root, "new", SR_CREATE_EXCLUSIVE);
  OK(sr_write(replacement, BYTES("replacement"))); OK(sr_sync(replacement));
  rename_fault = 1;
  assert(sr_rename(root, BYTES("new"), BYTES("nested/data")) == EXDEV);
  rename_fault = 0;
  OK(sr_matches(root, BYTES("nested/data"), file));
  OK(sr_matches(root, BYTES("new"), replacement));
  OK(sr_rename(root, BYTES("new"), BYTES("nested/data")));
  assert(sr_matches(root, BYTES("nested/data"), file) == ESTALE);
  sr_identity unlinked; OK(sr_stat(file, &unlinked)); assert(unlinked.links == 0);
  assert(observed_fds(unlinked) == 1);
  OK(sr_matches(root, BYTES("nested/data"), replacement));
  OK(sr_close(replacement)); OK(sr_close(file));
  assert(observed_fds(unlinked) == 0);
  puts("PASS EXDEV preserves both files / atomic replacement / independent unlinked FD observation");

  uint64_t a = open_file(root, "persistent.lock", SR_LOCK_FILE);
  uint64_t b = open_file(root, "persistent.lock", SR_LOCK_FILE);
  uint64_t c = open_file(root, "persistent.lock", SR_LOCK_FILE);
  for (uint32_t range = 0; range <= 2; ++range) {
    OK(sr_range(a, range, SR_SHARED)); OK(sr_range(b, range, SR_SHARED));
    busy(sr_range(c, range, SR_EXCLUSIVE));
    uint64_t unrelated = open_file(root, "persistent.lock", SR_LOCK_FILE);
    OK(sr_close(unrelated)); busy(sr_range(c, range, SR_EXCLUSIVE));
    OK(sr_range(a, range, SR_UNLOCK)); busy(sr_range(c, range, SR_EXCLUSIVE));
    OK(sr_range(b, range, SR_UNLOCK)); OK(sr_range(c, range, SR_EXCLUSIVE));
    OK(sr_range(c, range, SR_UNLOCK));
  }
  OK(sr_range(a, 1, SR_EXCLUSIVE));
  pid_t pid = fork(); assert(pid >= 0);
  if (pid == 0) {
    /* Inherited descriptor shares A's OFD; close that reference first. */
    OK(sr_close(a));
    uint64_t child = open_file(root, "persistent.lock", SR_LOCK_FILE);
    busy(sr_range(child, 1, SR_EXCLUSIVE)); OK(sr_close(child)); _exit(0);
  }
  int status; assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
  OK(sr_close(a)); OK(sr_range(c, 1, SR_EXCLUSIVE));
  OK(sr_close(b)); OK(sr_close(c));
  uint64_t persistent = open_file(root, "persistent.lock", SR_READ); OK(sr_close(persistent));
  puts("PASS three OFD ranges / independent opens / unrelated close / process conflict / owner close");

  int signal_pipe[2]; assert(pipe(signal_pipe) == 0);
  pid = fork(); assert(pid >= 0);
  if (!pid) {
    close(signal_pipe[0]);
    uint64_t child = open_file(root, "persistent.lock", SR_LOCK_FILE);
    OK(sr_range(child, 1, SR_EXCLUSIVE));
    assert(write(signal_pipe[1], "r", 1) == 1);
    for (;;) pause();
  }
  close(signal_pipe[1]); char ready;
  assert(read(signal_pipe[0], &ready, 1) == 1); close(signal_pipe[0]);
  uint64_t survivor = open_file(root, "persistent.lock", SR_LOCK_FILE);
  busy(sr_range(survivor, 1, SR_EXCLUSIVE));
  assert(kill(pid, SIGKILL) == 0);
  assert(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status));
  OK(sr_range(survivor, 1, SR_EXCLUSIVE)); OK(sr_close(survivor));
  puts("PASS real child SIGKILL releases only its OFD / subsequent acquisition");

  coordinator_contract(root);
  recovery_contract(root);
  io_worker_contract(root, path);
  root_name_contract(root, path);
  close_health_contract(root);
  owned_tree_contract(root,path);
  OK(sr_unlink(root, BYTES("persistent.lock")));
  OK(sr_unlink(root, BYTES("nested/data")));
  OK(sr_close(root));
  assert(rmdir(nested) == 0 && rmdir(path) == 0);
  puts("PASS cleanup / all native host contracts");
  return 0;
}
