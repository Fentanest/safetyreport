#include "sr_storage.h"
#include <errno.h>
#include <TargetConditionals.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#ifndef __APPLE__
#error This source requires the Darwin SDK; Linux/Android retain their implementation.
#endif

/* Compile-time seam for the standalone fault harness only. */
#ifndef SR_FULL_SYNC
#define SR_FULL_SYNC(fd) fcntl((fd), F_FULLFSYNC)
#endif
#ifndef SR_SET_PROTECTION
#define SR_SET_PROTECTION(fd, value) fcntl((fd), F_SETPROTECTIONCLASS, (value))
#endif

/* An uncertain close cannot become a positive file/owner receipt. Stop new
 * storage admission until process restart; never retry an ambiguous FD close. */
static _Atomic int storage_io_uncertain;
void sr_storage_uncertain(void) { storage_io_uncertain=1; }
int32_t sr_storage_health(void) { return storage_io_uncertain ? EIO : 0; }
static int checked_close(int fd) {
  int error = close(fd) ? errno : 0;
  if (error) storage_io_uncertain = 1;
  return error;
}

typedef struct sr_handle_entry {
  uint64_t id;
  int fd;
  int root;
  char *root_name;
  uint64_t active;
  struct sr_handle_entry *next;
} sr_handle_entry;
typedef struct sr_root_binding {
  char *path;
  dev_t device;ino_t inode;
  struct sr_root_binding *next;
} sr_root_binding;
static sr_root_binding *root_bindings;
static pthread_mutex_t handles_mutex = PTHREAD_MUTEX_INITIALIZER;
static sr_handle_entry *handles;
static uint64_t next_id = 1;

uint32_t sr_storage_abi_version(void) { return 1; }
uint32_t sr_error_kind(int32_t error) {
  if (error == EAGAIN || error == EACCES || error == EBUSY) return 1;
  if (error == ENOTSUP || error == ENOSYS) return 2;
  return 3;
}

/* Duplicates pin the open description during concurrent close. An unrelated
 * descriptor close therefore cannot release OFD locks. Never return an FD. */
static int pin(uint64_t id, int require_root, int *out) {
  int error = EBADF;
  pthread_mutex_lock(&handles_mutex);
  for (sr_handle_entry *e = handles; e; e = e->next) {
    if (e->id != id) continue;
    if (require_root && !e->root) break;
    int fd = fcntl(e->fd, F_DUPFD_CLOEXEC, 0);
    error = fd < 0 ? errno : 0;
    if (!error && require_root) {
      char actual[PATH_MAX];
      if (fcntl(fd, F_GETPATH, actual)) error = errno;
      else if (!e->root_name || strcmp(actual, e->root_name)) error = ESTALE;
      if (error) checked_close(fd);
    }
    if (!error) { *out = fd; ++e->active; }
    break;
  }
  pthread_mutex_unlock(&handles_mutex);
  return error;
}
static int unpin(uint64_t id, int fd) {
  int error=checked_close(fd);
  pthread_mutex_lock(&handles_mutex);
  for (sr_handle_entry *e = handles; e; e = e->next) {
    if (e->id == id) { --e->active; break; }
  }
  pthread_mutex_unlock(&handles_mutex);
  return error;
}
static int finish_pin(uint64_t id,int fd,int error) {
  int closed=unpin(id,fd);
  return error?error:closed;
}
/* Darwin protection class C is CompleteUntilFirstUserAuthentication. Set and
 * read back on the checked FD, never reopen a validated pathname in Foundation.
 * macOS has no iOS data-protection contract; it must not claim this capability.
 */
static int protect(int fd) {
#if TARGET_OS_IOS
  const int until_first_unlock = 3;
  int r;
  do { r = SR_SET_PROTECTION(fd, until_first_unlock); } while (r < 0 && errno == EINTR);
  if (r < 0) return errno;
  int actual = fcntl(fd, F_GETPROTECTIONCLASS);
  if (actual < 0) return errno;
  return actual == until_first_unlock ? 0 : EIO;
#else
  (void)fd;
  return 0;
#endif
}
int32_t sr_protection_class(uint64_t id, uint32_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  int fd; int error = pin(id, 0, &fd);
  if (error) return error;
#if TARGET_OS_IOS
  int actual = fcntl(fd, F_GETPROTECTIONCLASS);
  if (actual < 0) error = errno;
  else *out = (uint32_t)actual;
#else
  error = ENOTSUP;
#endif
  return finish_pin(id,fd,error);
}

static int keep(int fd, int root, uint64_t *out) {
  sr_handle_entry *e = calloc(1, sizeof(*e));
  if (!e) { checked_close(fd); return ENOMEM; }
  if (root) {
    char actual[PATH_MAX];
    if (fcntl(fd, F_GETPATH, actual)) { int error = errno; free(e); checked_close(fd); return error; }
    e->root_name = strdup(actual);
    if (!e->root_name) { free(e); checked_close(fd); return ENOMEM; }
  }
  pthread_mutex_lock(&handles_mutex);
  if(root) {
    struct stat identity;
    int error=fstat(fd,&identity)?errno:0;
    sr_root_binding *b=root_bindings;
    while(b && strcmp(b->path,e->root_name))b=b->next;
    if(!error && b && (b->device!=identity.st_dev || b->inode!=identity.st_ino))error=ESTALE;
    if(!error && !b) {
      b=calloc(1,sizeof(*b));
      if(!b)error=ENOMEM;
      else {
        b->path=strdup(e->root_name);
        if(!b->path){free(b);error=ENOMEM;}
        else {b->device=identity.st_dev;b->inode=identity.st_ino;b->next=root_bindings;root_bindings=b;}
      }
    }
    if(error) {
      pthread_mutex_unlock(&handles_mutex);free(e->root_name);free(e);checked_close(fd);return error;
    }
  }
  if (next_id == UINT64_MAX) {
    pthread_mutex_unlock(&handles_mutex);
    free(e->root_name); free(e); checked_close(fd); return EOVERFLOW;
  }
  e->id = next_id++; e->fd = fd; e->root = root; e->active = 0;
  e->next = handles; handles = e; *out = e->id;
  pthread_mutex_unlock(&handles_mutex);
  return 0;
}
static int path_copy(const uint8_t *bytes, uint64_t n, int absolute, char **out) {
  if (!bytes || !n || n >= PATH_MAX || memchr(bytes, 0, (size_t)n)) return EINVAL;
  if ((bytes[0] == '/') != absolute) return EINVAL;
  for (uint64_t i = 0; i < n;) {
    uint32_t c = bytes[i++], min = 0; unsigned more = 0;
    if (c < 0x80) continue;
    if (c >= 0xc2 && c <= 0xdf) { c &= 0x1f; more = 1; min = 0x80; }
    else if (c >= 0xe0 && c <= 0xef) { c &= 0x0f; more = 2; min = 0x800; }
    else if (c >= 0xf0 && c <= 0xf4) { c &= 7; more = 3; min = 0x10000; }
    else return EINVAL;
    if (n - i < more) return EINVAL;
    while (more--) {
      uint8_t b = bytes[i++];
      if ((b & 0xc0) != 0x80) return EINVAL;
      c = (c << 6) | (b & 0x3f);
    }
    if (c < min || c > 0x10ffff || (c >= 0xd800 && c <= 0xdfff)) return EINVAL;
  }
  char *s = malloc((size_t)n + 1);
  if (!s) return ENOMEM;
  memcpy(s, bytes, (size_t)n); s[n] = 0;
  if (!absolute) {
    const char *part = s;
    for (const char *c = s;; ++c) {
      if (*c && *c != '/') continue;
      size_t len = (size_t)(c - part);
      if (!len || (len == 1 && part[0] == '.') ||
          (len == 2 && part[0] == '.' && part[1] == '.')) {
        free(s); return EINVAL;
      }
      if (!*c) break;
      part = c + 1;
    }
  }
  *out = s; return 0;
}
int32_t sr_root_open(const uint8_t *bytes, uint64_t n, uint64_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  char *path = NULL;
  int error = path_copy(bytes, n, 1, &path);
  if (error) return error;
  char canonical[PATH_MAX];
  if (!realpath(path, canonical)) { error = errno; free(path); return error; }
  free(path);
  int fd = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) return errno;
  error = protect(fd);
  if (error) { checked_close(fd); return error; }
  return keep(fd, 1, out);
}
/* Walk from a pinned root; return pinned parent plus final component. */
static int parent(uint64_t root, const uint8_t *bytes, uint64_t n,
                  int *out, char **storage, char **leaf) {
  int error = path_copy(bytes, n, 0, storage);
  if (error) return error;
  int fd;
  error = pin(root, 1, &fd);
  if (error) { free(*storage); return error; }
  struct stat root_stat;
  if (fstat(fd, &root_stat)) {
    error = finish_pin(root,fd,errno); free(*storage); return error;
  }
  char *part = *storage, *slash;
  while ((slash = strchr(part, '/'))) {
    *slash = 0;
    int child = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    error = child < 0 ? errno : 0;
    if (!error) {
      struct stat child_stat;
      if (fstat(child, &child_stat)) error = errno;
      else if (child_stat.st_dev != root_stat.st_dev) error = EXDEV;
    }
    int previous_closed=checked_close(fd);
    if (!error) error=previous_closed;
    if (error) {
      if (child>=0) checked_close(child);
      /* The original descriptor was already closed by this walk. */
      pthread_mutex_lock(&handles_mutex);
      for (sr_handle_entry *e = handles; e; e = e->next) {
        if (e->id == root) { --e->active; break; }
      }
      pthread_mutex_unlock(&handles_mutex);
      free(*storage); return error;
    }
    fd = child; part = slash + 1;
  }
  *out = fd; *leaf = part; return 0;
}
static int checked_stat(int fd, struct stat *s) {
  if (fstat(fd, s)) return errno;
  if (!S_ISREG(s->st_mode) && !S_ISDIR(s->st_mode)) return EINVAL;
  /* A pinned, replaced inode may have nlink==0 and must remain observable. */
  if (S_ISREG(s->st_mode) && s->st_nlink > 1) return EMLINK;
  return 0;
}
int32_t sr_open(uint64_t root, const uint8_t *bytes, uint64_t n,
                uint32_t purpose, uint64_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  int flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;
  switch (purpose) {
    case SR_READ: flags |= O_RDONLY; break;
    case SR_CREATE_EXCLUSIVE: flags |= O_RDWR | O_CREAT | O_EXCL; break;
    case SR_LOCK_FILE: flags |= O_RDWR | O_CREAT; break;
    case SR_DIRECTORY: flags |= O_RDONLY | O_DIRECTORY; break;
    default: return EINVAL;
  }
  char *storage, *leaf; int dir;
  int error = parent(root, bytes, n, &dir, &storage, &leaf);
  if (error) return error;
  int fd = openat(dir, leaf, flags, 0600);
  error = fd < 0 ? errno : 0;
  if (!error) {
    struct stat s, named;
    error = checked_stat(fd, &s);
    if (!error && ((purpose == SR_DIRECTORY) != S_ISDIR(s.st_mode))) error = EINVAL;
    if (!error && fstatat(dir, leaf, &named, AT_SYMLINK_NOFOLLOW)) error = errno;
    if (!error && (s.st_dev != named.st_dev || s.st_ino != named.st_ino)) error = ESTALE;
  }
  if (!error) error = protect(fd);
  error=finish_pin(root,dir,error); free(storage);
  if (error) { if (fd >= 0) checked_close(fd); return error; }
  return keep(fd, 0, out);
}
int32_t sr_close(uint64_t id) {
  pthread_mutex_lock(&handles_mutex);
  sr_handle_entry **p = &handles;
  while (*p && (*p)->id != id) p = &(*p)->next;
  sr_handle_entry *e = *p;
  if (e && e->active) {
    pthread_mutex_unlock(&handles_mutex); return EBUSY;
  }
  if (e) *p = e->next;
  pthread_mutex_unlock(&handles_mutex);
  if (!e) return EBADF;
  /* close is never retried: EINTR does not establish ownership of the FD. */
  int error = checked_close(e->fd);
  free(e->root_name); free(e); return error;
}
int32_t sr_stat(uint64_t id, sr_identity *out) {
  if (!out) return EINVAL;
  memset(out, 0, sizeof(*out));
  int fd; int error = pin(id, 0, &fd);
  if (error) return error;
  struct stat s;
  error = checked_stat(fd, &s);
  if (!error) {
    out->device = (uint64_t)(uint32_t)s.st_dev; out->inode = s.st_ino;
    out->size = (uint64_t)s.st_size; out->links = s.st_nlink;
    out->kind = S_ISDIR(s.st_mode) ? SR_DIRECTORY : SR_READ;
  }
  return finish_pin(id,fd,error);
}
int32_t sr_matches(uint64_t root, const uint8_t *bytes, uint64_t n, uint64_t id) {
  uint64_t other;
  int error = sr_open(root, bytes, n, SR_READ, &other);
  if (error) return error;
  sr_identity a, b;
  error = sr_stat(id, &a);
  if (!error) error = sr_stat(other, &b);
  if (!error && (a.device != b.device || a.inode != b.inode)) error = ESTALE;
  int closed = sr_close(other);
  return error ? error : closed;
}
int32_t sr_read(uint64_t id, uint8_t *buffer, uint64_t n, uint64_t *count) {
  if (!count || (!buffer && n) || n > SSIZE_MAX) return EINVAL;
  *count = 0;
  int fd; int error = pin(id, 0, &fd);
  if (error) return error;
  ssize_t got;
  do { got = read(fd, buffer, (size_t)n); } while (got < 0 && errno == EINTR);
  error = got < 0 ? errno : 0;
  if (!error) *count = (uint64_t)got;
  return finish_pin(id,fd,error);
}
int32_t sr_write(uint64_t id, const uint8_t *buffer, uint64_t n) {
  if ((!buffer && n) || n > SSIZE_MAX) return EINVAL;
  int fd; int error = pin(id, 0, &fd);
  if (error) return error;
  uint64_t done = 0;
  while (done < n) {
    ssize_t put = write(fd, buffer + done, (size_t)(n - done));
    if (put < 0 && errno == EINTR) continue;
    if (put <= 0) { error = put < 0 ? errno : EIO; break; }
    done += (uint64_t)put;
  }
  return finish_pin(id,fd,error);
}
/* Namespace changes need the same cache flush as file contents. Unsupported
 * directory FULLFSYNC is an error, never an fsync-only success. */
static int durable_sync(int fd) {
  int r;
  do { r = fsync(fd); } while (r && errno == EINTR);
  if (r) return errno;
  do { r = SR_FULL_SYNC(fd); } while (r && errno == EINTR);
  return r ? errno : 0;
}
int32_t sr_sync(uint64_t id) {
  int fd; int error = pin(id, 0, &fd);
  if (error) return error;
  struct stat s;
  error = checked_stat(fd, &s);
  if (!error) error = durable_sync(fd);
  return finish_pin(id,fd,error);
}
int32_t sr_range(uint64_t id, uint32_t offset, uint32_t mode) {
  if (offset > 2 || mode > SR_EXCLUSIVE) return EINVAL;
  int fd; int error = pin(id, 0, &fd);
  if (error) return error;
  struct flock lock = {0};
  lock.l_type = mode == SR_UNLOCK ? F_UNLCK : mode == SR_SHARED ? F_RDLCK : F_WRLCK;
  lock.l_whence = SEEK_SET; lock.l_start = offset; lock.l_len = 1;
  int r; do { r = fcntl(fd, F_OFD_SETLK, &lock); } while (r && errno == EINTR);
  error = r ? errno : 0;
  return finish_pin(id,fd,error);
}
int32_t sr_mkdir(uint64_t root, const uint8_t *bytes, uint64_t n) {
  char *storage, *leaf; int dir;
  int error = parent(root, bytes, n, &dir, &storage, &leaf);
  if (error) return error;
  if (mkdirat(dir, leaf, 0700)) error = errno;
  if (!error) {
    int child = openat(dir, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (child < 0) error = errno;
    else {
      error = protect(child);
      if (!error) error = durable_sync(child);
      int closed=checked_close(child);if(!error) error=closed;
    }
  }
  if (!error) error = durable_sync(dir);
  error=finish_pin(root,dir,error); free(storage); return error;
}
static int check_leaf(int dir, const char *leaf, int missing) {
  struct stat s;
  if (fstatat(dir, leaf, &s, AT_SYMLINK_NOFOLLOW)) return missing && errno == ENOENT ? 0 : errno;
  if (!S_ISREG(s.st_mode)) return EINVAL;
  return s.st_nlink != 1 ? EMLINK : 0;
}
int32_t sr_rename(uint64_t root, const uint8_t *from, uint64_t fn,
                  const uint8_t *to, uint64_t tn) {
  char *a, *al, *b, *bl; int ad, bd;
  int error = parent(root, from, fn, &ad, &a, &al);
  if (error) return error;
  error = parent(root, to, tn, &bd, &b, &bl);
  if (!error) {
    error = check_leaf(ad, al, 0);
    if (!error) error = check_leaf(bd, bl, 1);
    if (!error && renameat(ad, al, bd, bl)) error = errno;
    if (!error) error = durable_sync(bd);
    if (!error) error = durable_sync(ad);
    error=finish_pin(root,bd,error); free(b);
  }
  error=finish_pin(root,ad,error); free(a); return error;
}
int32_t sr_unlink(uint64_t root, const uint8_t *bytes, uint64_t n) {
  char *storage, *leaf; int dir;
  int error = parent(root, bytes, n, &dir, &storage, &leaf);
  if (error) return error;
  error = check_leaf(dir, leaf, 0);
  if (!error && unlinkat(dir, leaf, 0)) error = errno;
  if (!error) error = durable_sync(dir);
  error=finish_pin(root,dir,error); free(storage); return error;
}

static int tree_gate_check(uint64_t,const uint8_t *,uint64_t,uint64_t,const uint64_t *,uint64_t,int);
static void tree_owner_finished(uint64_t);
#include "sr_coordinator.inc"

#include "sr_io_workers.inc"

#include "sr_owned_trees.inc"
