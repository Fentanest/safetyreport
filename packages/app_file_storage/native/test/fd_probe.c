/* Test-only independent FD observer. Never linked into the product core. */
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdlib.h>
#include <libproc.h>
__attribute__((visibility("default")))
int32_t sr_test_file_inode(const char *path, uint64_t *device, uint64_t *inode) {
  struct stat s;
  if (lstat(path, &s)) return errno;
  *device = (uint64_t)(uint32_t)s.st_dev; *inode = s.st_ino; return 0;
}
__attribute__((visibility("default")))
int32_t sr_test_inode_fds(uint64_t device, uint64_t inode, uint64_t *count) {
  // Host-only libproc enumerates descriptors independently of the storage
  // registry. Grow until the enumeration fits; a full buffer is never counted
  // as a complete successful snapshot. fstat also observes unlinked files.
  size_t capacity=256;
  struct proc_fdinfo *fds=NULL;
  int bytes;
  for(;;) {
    if(capacity > INT_MAX/sizeof(*fds)) { free(fds);return EOVERFLOW; }
    struct proc_fdinfo *next=realloc(fds,capacity*sizeof(*fds));
    if(!next) { free(fds);return ENOMEM; } fds=next;
    do { bytes=proc_pidinfo(getpid(),PROC_PIDLISTFDS,0,fds,(int)(capacity*sizeof(*fds))); }
    while(bytes<0 && errno==EINTR);
    if(bytes<=0) { int error=errno?errno:EIO;free(fds);return error; }
    if((size_t)bytes<capacity*sizeof(*fds))break;
    capacity*=2;
  }
  *count=0;
  for(size_t i=0;i<(size_t)bytes/sizeof(*fds);i++) {
    struct stat s;
    if(!fstat(fds[i].proc_fd,&s) && (uint64_t)(uint32_t)s.st_dev==device && s.st_ino==inode) ++*count;
  }
  free(fds);return 0;
}
