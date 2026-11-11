/* Test-only independent FD observer. Never linked into the product core. */
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
__attribute__((visibility("default")))
int32_t sr_test_file_inode(const char *path, uint64_t *device, uint64_t *inode) {
  struct stat s;
  if (lstat(path, &s)) return errno;
  *device = (uint64_t)(uint32_t)s.st_dev; *inode = s.st_ino; return 0;
}
__attribute__((visibility("default")))
int32_t sr_test_inode_fds(uint64_t device, uint64_t inode, uint64_t *count) {
  struct rlimit limit;
  if (getrlimit(RLIMIT_NOFILE, &limit)) return errno;
  if (limit.rlim_cur > INT_MAX) return ENOTSUP; /* no truncated observation */
  *count = 0;
  for (int fd = 0; fd < (int)limit.rlim_cur; ++fd) {
    struct stat s;
    if (!fstat(fd, &s) && (uint64_t)(uint32_t)s.st_dev == device && s.st_ino == inode) ++*count;
  }
  return 0;
}
