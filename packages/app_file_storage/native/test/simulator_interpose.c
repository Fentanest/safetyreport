/* Simulator-only external SIGKILL gates. Not linked into the product or its
 * storage core. The external runner injects this dylib into a dedicated test
 * entrypoint; ordinary apps have neither the dylib nor DYLD injection. */
#include <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR
#error simulator_test_only
#endif
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

static pthread_mutex_t gate_mutex=PTHREAD_MUTEX_INITIALIZER;
static char gate_phase[64],gate_target[PATH_MAX],gate_parent[PATH_MAX],gate_marker[PATH_MAX];
static int gate_armed,gate_renamed;
__attribute__((visibility("default")))
int32_t sr_test_fault_arm(const char *phase,const char *target,const char *marker) {
  if(!phase || !target || !marker || strlen(phase)>=sizeof(gate_phase) || strlen(target)>=PATH_MAX || strlen(marker)>=PATH_MAX)return EINVAL;
  pthread_mutex_lock(&gate_mutex);
  strcpy(gate_phase,phase);strcpy(gate_target,target);strcpy(gate_parent,target);strcpy(gate_marker,marker);
  char *slash=strrchr(gate_parent,'/');if(slash)*slash=0;
  gate_armed=1;gate_renamed=0;
  pthread_mutex_unlock(&gate_mutex);return 0;
}
// dyld excludes this replacement image from its own interposition. Direct
// references call libsystem; dlsym(RTLD_NEXT) can resolve the interposed pointer
// again on Simulator and recurse before the Dart test entrypoint even starts.
static void stop_for_external_kill(void) {
  int fd=open(gate_marker,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC,0600);
  if(fd<0)_exit(91);
  char body[256];int n=snprintf(body,sizeof(body),"{\"phase\":\"%s\",\"native\":true}\n",gate_phase);
  if(write(fd,body,(size_t)n)!=n || fsync(fd) || close(fd))_exit(92);
  // This wait never releases a product lease or fabricates a close receipt.
  // Only the host's real SIGKILL/process exit can end it.
  for(;;)pause();
}
static int take_gate(const char *phase) {
  int take=gate_armed && !strcmp(gate_phase,phase);
  if(take)gate_armed=0;
  return take;
}
static int test_fsync(int fd) {
  int before=0,after=0;
  pthread_mutex_lock(&gate_mutex);
  if(gate_armed && gate_renamed) {
    char path[PATH_MAX];struct stat s;
    if(!fstat(fd,&s) && S_ISDIR(s.st_mode) && !fcntl(fd,F_GETPATH,path) && !strcmp(path,gate_parent)) {
      before=take_gate("parent_sync_before");
      if(!before && !strcmp(gate_phase,"parent_sync_after"))after=1;
    }
  }
  pthread_mutex_unlock(&gate_mutex);
  if(before)stop_for_external_kill();
  int result=fsync(fd);
  if(after && !result) {
    pthread_mutex_lock(&gate_mutex);int take=take_gate("parent_sync_after");pthread_mutex_unlock(&gate_mutex);
    if(take)stop_for_external_kill();
  }
  return result;
}
static int test_renameat(int from_fd,const char *from,int to_fd,const char *to) {
  int match=0,before=0;
  pthread_mutex_lock(&gate_mutex);
  if(gate_armed) {
    char parent[PATH_MAX],full[PATH_MAX];
    if(!fcntl(to_fd,F_GETPATH,parent) && strlen(parent)+strlen(to)+2<sizeof(full)) {
      snprintf(full,sizeof(full),"%s/%s",parent,to);
      match=!strcmp(full,gate_target);
      if(match)before=take_gate("rename_before");
    }
  }
  pthread_mutex_unlock(&gate_mutex);
  if(before)stop_for_external_kill();
  int result=renameat(from_fd,from,to_fd,to);
  if(match && !result) {
    pthread_mutex_lock(&gate_mutex);gate_renamed=1;int after=take_gate("rename_after");pthread_mutex_unlock(&gate_mutex);
    if(after)stop_for_external_kill();
  }
  return result;
}
__attribute__((used)) static struct {const void *replacement,*replacee;} interpose[]
__attribute__((section("__DATA,__interpose")))={
  {(const void *)&test_fsync,(const void *)&fsync},
  {(const void *)&test_renameat,(const void *)&renameat},
};

/* Independent test observation, including unlinked FDs. No core registry read. */
__attribute__((visibility("default")))
int32_t sr_test_file_inode(const char *path,uint64_t *device,uint64_t *inode) {
  struct stat s;if(lstat(path,&s))return errno;
  *device=(uint64_t)(uint32_t)s.st_dev;*inode=s.st_ino;return 0;
}
__attribute__((visibility("default")))
int32_t sr_test_inode_fds(uint64_t device,uint64_t inode,uint64_t *count) {
  struct rlimit limit;if(getrlimit(RLIMIT_NOFILE,&limit))return errno;
  if(limit.rlim_cur>INT_MAX)return ENOTSUP;
  *count=0;
  for(int fd=0;fd<(int)limit.rlim_cur;fd++){
    struct stat s;if(!fstat(fd,&s) && (uint64_t)(uint32_t)s.st_dev==device && s.st_ino==inode)++*count;
  }
  return 0;
}
__attribute__((visibility("default")))
int32_t sr_test_inode_classes(uint64_t device,uint64_t inode,uint64_t *count,uint64_t *bad) {
  struct rlimit limit;if(getrlimit(RLIMIT_NOFILE,&limit))return errno;
  if(limit.rlim_cur>INT_MAX)return ENOTSUP;
  *count=0;*bad=0;
  for(int fd=0;fd<(int)limit.rlim_cur;fd++) {
    struct stat s;
    if(!fstat(fd,&s) && (uint64_t)(uint32_t)s.st_dev==device && s.st_ino==inode) {
      ++*count;
      // Observation only: never set protection or infer closure from F_GETPATH.
      if(fcntl(fd,F_GETPROTECTIONCLASS)!=3)++*bad;
    }
  }
  return 0;
}
