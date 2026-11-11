/* Host fixtures for the pre-existing legacy/fake-native ledger suites only.
 * Never linked to the product. Actual Darwin owner/receipt proof uses the
 * production coordinator in the separate native and two-engine tests. */
#include "../sr_storage.c"
__attribute__((visibility("default")))
int32_t sr_test_release_legacy_locks(const char *prefix,uint64_t *count) {
  if(!prefix || !count)return EINVAL;
  *count=0;
  uint64_t *ids=NULL;size_t n=0;
  pthread_mutex_lock(&handles_mutex);
  for(sr_handle_entry *h=handles;h;h=h->next) {
    char name[PATH_MAX];
    if(h->root || fcntl(h->fd,F_GETPATH,name))continue;
    size_t len=strlen(prefix),sn=strlen(".file-storage-connection.lock"),nn=strlen(name);
    if(strncmp(name,prefix,len) || (name[len] && name[len]!='/') || nn<sn || strcmp(name+nn-sn,".file-storage-connection.lock"))continue;
    uint64_t *next=realloc(ids,(n+1)*sizeof(*ids));
    if(!next){pthread_mutex_unlock(&handles_mutex);free(ids);return ENOMEM;}
    ids=next;ids[n++]=h->id;
  }
  pthread_mutex_unlock(&handles_mutex);
  int error=0;
  for(size_t i=0;i<n;i++){int closed=sr_close(ids[i]);if(!closed)++*count;else if(!error)error=closed;}
  free(ids);return error;
}
