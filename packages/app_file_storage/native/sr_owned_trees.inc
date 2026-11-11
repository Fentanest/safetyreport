/* Temporary-tree ownership is process-local, like the owner/lease registry.
 * Unknown trees after process death are NOT adopted by prefix or by age.
 * Generic GC refuses DB files; only explicit proven-owned cleanup may remove
 * a DB staging tree, after every real SQLite lease and checked FD is gone. */
#include <dirent.h>

typedef struct sr_owned_tree {
  uint64_t owner, root_device, root_inode, device, inode;
  char *path;
  int database, active;
  struct sr_owned_tree *next;
} sr_owned_tree;
typedef struct sr_tree_gate {
  uint64_t id, owner, root_device, root_inode, busy;
  char *path;
  int directory, mode;
  struct sr_tree_gate *next;
} sr_tree_gate;
typedef struct sr_private_activity {
  uint64_t id, owner, root_device, root_inode;
  char *path;
  struct sr_private_activity *next;
} sr_private_activity;
static sr_owned_tree *owned_trees;
static sr_tree_gate *tree_gates;
static sr_private_activity *private_activities;

static int beneath(const char *parent, const char *path) {
  size_t n = strlen(parent);
  if(!n)return 1;
  return !strncmp(parent, path, n) && (!path[n] || path[n] == '/');
}
static int file_gate_contains(const char *base, const char *path) {
  if (!strcmp(base, path)) return 1;
  size_t n = strlen(base);
  if (strncmp(base, path, n)) return 0;
  return !strcmp(path+n, ".file-storage-part") || !strcmp(path+n, ".file-storage-write") || !strcmp(path+n, ".tmp");
}
static int database_gate_contains(const char *base,const char *path) {
  size_t n=strlen(base);
  if(strncmp(base,path,n))return 0;
  if(!path[n] || path[n]=='.')return 1;
  for(const char **suffix=(const char *[]){"-wal","-shm","-journal",NULL};*suffix;suffix++) {
    size_t sn=strlen(*suffix);
    if(!strncmp(path+n,*suffix,sn) && (!path[n+sn] || path[n+sn]=='.'))return 1;
  }
  return 0;
}
static char *database_gate_name(const char *name) {
  char *scope=strdup(name);if(!scope)return NULL;
  char *leaf=strrchr(scope,'/');leaf=leaf?leaf+1:scope;
  for(char *p=leaf;(p=strstr(p,".db"));p++) {
    if(!p[3] || p[3]=='.') {p[3]=0;break;}
    const char *tail=p+3;
    if(!strncmp(tail,"-wal",4) || !strncmp(tail,"-shm",4) || !strncmp(tail,"-journal",8)) {
      size_t sn=!strncmp(tail,"-journal",8)?8:4;
      if(!tail[sn] || tail[sn]=='.'){p[3]=0;break;}
    }
  }
  return scope;
}
static int gate_contains(sr_tree_gate *g, const char *path) {
  return g->directory ? beneath(g->path, path) : g->mode==1 ? database_gate_contains(g->path,path) : file_gate_contains(g->path, path);
}
static int same_root_id(sr_identity *root, uint64_t device, uint64_t inode) {
  return root->device == device && root->inode == inode;
}
static int permitted(sr_tree_gate *g, uint64_t owner, const uint64_t *ids, uint64_t n) {
  if (g->owner != owner) return 0;
  for (uint64_t i=0; i<n; ++i) if (ids[i] == g->id) return 1;
  return 0;
}
/* Called with coordinator_mutex held. A permit authorizes only its owner and
 * its exact subtree/file. SQLite connection admission always passes no permit. */
static int tree_gate_check(uint64_t root_id, const uint8_t *path, uint64_t n,
                          uint64_t owner, const uint64_t *ids, uint64_t count,
                          int connection) {
  char *name; int error=path_copy(path,n,0,&name);
  if(error) return error;
  sr_identity root; error=sr_stat(root_id,&root);
  if(error) { free(name);return error; }
  if(connection) {
    const char *suffix=".file-storage-connection.lock";
    size_t len=strlen(name),sn=strlen(suffix);
    if(len>=sn && !strcmp(name+len-sn,suffix)) name[len-sn]=0;
  }
  for(sr_tree_gate *g=tree_gates;g;g=g->next) {
    if(!same_root_id(&root,g->root_device,g->root_inode) || !gate_contains(g,name)) continue;
    if(!permitted(g,owner,ids,count)) { error=EBUSY;break; }
  }
  free(name);return error;
}
static void tree_owner_finished(uint64_t owner) {
  sr_tree_gate **g=&tree_gates;
  while(*g) {
    if((*g)->owner != owner || (*g)->busy) { g=&(*g)->next;continue; }
    sr_tree_gate *old=*g;*g=old->next;free(old->path);free(old);
  }
  sr_private_activity **a=&private_activities;
  while(*a) {
    if((*a)->owner != owner) { a=&(*a)->next;continue; }
    sr_private_activity *old=*a;*a=old->next;free(old->path);free(old);
  }
  for(sr_owned_tree *t=owned_trees;t;t=t->next) if(t->owner==owner) t->active=0;
}
static sr_owned_tree *owned_for(sr_identity *root, const char *name) {
  sr_owned_tree *best=NULL;
  for(sr_owned_tree *t=owned_trees;t;t=t->next)
    if(same_root_id(root,t->root_device,t->root_inode) && beneath(t->path,name) &&
       (!best || strlen(t->path)>strlen(best->path))) best=t;
  return best;
}
static int verify_tree(uint64_t root, sr_owned_tree *t) {
  uint64_t h=0;int error=sr_open(root,(const uint8_t *)t->path,strlen(t->path),SR_DIRECTORY,&h);
  if(!error) {
    sr_identity identity;error=sr_stat(h,&identity);
    if(!error && (identity.device!=t->device || identity.inode!=t->inode)) error=ESTALE;
    int closed=sr_close(h);if(!error) error=closed;
  }
  return error;
}
int32_t sr_tree_create(uint64_t owner, uint64_t root, const uint8_t *parent_path,
    uint64_t pn, const uint8_t *prefix, uint64_t fn, uint32_t database,
    uint8_t *out, uint64_t capacity, uint64_t *length) {
  if(!out || !length || !prefix || !fn || fn>128 || database>1) return EINVAL;
  *length=0;
  for(uint64_t i=0;i<fn;i++) if(!((prefix[i]>='a'&&prefix[i]<='z') ||
      (prefix[i]>='A'&&prefix[i]<='Z') || (prefix[i]>='0'&&prefix[i]<='9') || prefix[i]=='-' || prefix[i]=='_')) return EINVAL;
  char *parent_name=NULL;
  int error=pn?path_copy(parent_path,pn,0,&parent_name):0;
  if(error) return error;
  char relative[PATH_MAX];uint8_t random[16];arc4random_buf(random,sizeof(random));
  size_t len=0;
  if(pn) { memcpy(relative,parent_name,(size_t)pn);len=(size_t)pn;relative[len++]='/'; }
  free(parent_name);
  if(len+fn+33>=PATH_MAX || len+fn+32>capacity) return ENAMETOOLONG;
  memcpy(relative+len,prefix,(size_t)fn);len+=(size_t)fn;
  const char hex[]="0123456789abcdef";
  for(unsigned i=0;i<sizeof(random);i++) { relative[len++]=hex[random[i]>>4];relative[len++]=hex[random[i]&15]; }
  relative[len]=0;
  sr_owned_tree *t=calloc(1,sizeof(*t));if(!t) return ENOMEM;
  t->path=strdup(relative);if(!t->path) { free(t);return ENOMEM; }
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o=find_owner(owner);sr_identity ri;
  error=!o || o->closing?EBUSY:storage_io_uncertain?EIO:sr_stat(root,&ri);
  if(!error) error=tree_gate_check(root,(const uint8_t *)relative,len,owner,NULL,0,0);
  if(!error) error=sr_mkdir(root,(const uint8_t *)relative,len);
  uint64_t h=0;
  if(!error) error=sr_open(root,(const uint8_t *)relative,len,SR_DIRECTORY,&h);
  if(!error) {
    sr_identity identity;error=sr_stat(h,&identity);
    if(!error) {
      t->owner=owner;t->root_device=ri.device;t->root_inode=ri.inode;
      t->device=identity.device;t->inode=identity.inode;t->database=database;t->active=1;
      t->next=owned_trees;owned_trees=t;
      memcpy(out,relative,len);*length=len;
    }
    int closed=sr_close(h);if(!error) error=closed;
  }
  pthread_mutex_unlock(&coordinator_mutex);
  if(!*length) { free(t->path);free(t); }
  return error;
}
static int overlap(sr_tree_gate *a,const char *path,int directory) {
  return gate_contains(a,path) || (directory && beneath(path,a->path));
}
static int no_live_resources(uint64_t root_id,sr_identity *root,const char *name,int directory,int database) {
  for(sr_lease *l=leases;l;l=l->next) {
    if(!l->live || !l->slot || !same_root_id(root,l->slot->root_identity.device,l->slot->root_identity.inode)) continue;
    const char *path=l->slot->path;
    size_t n=strlen(path),sn=strlen(".file-storage-connection.lock");
    char plain[PATH_MAX];memcpy(plain,path,n+1);
    if(n>=sn && !strcmp(plain+n-sn,".file-storage-connection.lock")) plain[n-sn]=0;
    if(directory?beneath(name,plain):database?database_gate_contains(name,plain):file_gate_contains(name,plain)) return EBUSY;
  }
  int fd,error=pin(root_id,1,&fd);if(error) return error;
  char base[PATH_MAX];if(fcntl(fd,F_GETPATH,base)) error=errno;
  unpin(root_id,fd);if(error) return error;
  if(strlen(base)+strlen(name)+2>PATH_MAX) return ENAMETOOLONG;
  char full[PATH_MAX];snprintf(full,sizeof(full),"%s/%s",base,name);
  pthread_mutex_lock(&handles_mutex);
  for(sr_handle_entry *h=handles;h;h=h->next) {
    char actual[PATH_MAX];
    if(fcntl(h->fd,F_GETPATH,actual)) { error=EBUSY;break; }
    if(directory?beneath(full,actual):database?database_gate_contains(full,actual):file_gate_contains(full,actual)) { error=EBUSY;break; }
  }
  pthread_mutex_unlock(&handles_mutex);return error;
}
static int reserved_lock(const char *name) {
  size_t n=strlen(name),sn=strlen(".file-storage-connection.lock");
  return n>=sn && !strcmp(name+n-sn,".file-storage-connection.lock");
}
static int db_filename(const char *name) {
  for(const char *p=name;(p=strstr(p,".db"));++p)
    if(!p[3] || p[3]=='.' || p[3]=='-') return 1;
  return strstr(name,".sqlite")!=NULL || reserved_lock(name);
}
static int sql_file_at(int dir,const char *name,int *out) {
  *out=db_filename(name);if(*out) return 0;
  int fd=openat(dir,name,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK);
  if(fd<0) return errno;
  unsigned char header[16];ssize_t n;
  do { n=read(fd,header,sizeof(header)); } while(n<0 && errno==EINTR);
  int error=n<0?errno:0;
  if(!error && n==16 && !memcmp(header,"SQLite format 3\000",16)) *out=1;
  int closed=checked_close(fd);if(!error)error=closed;
  return error;
}
/* mode 1 owned DB mutation; 2 owned recursive cleanup; 3 generic inactive GC;
 * 4 private file mutation. Modes 1/2 require exact checked creation provenance.
 * Generic GC never interprets DB content as disposable even when closed. */
int32_t sr_tree_begin(uint64_t owner,uint64_t root,const uint8_t *path,uint64_t n,
    uint32_t mode,const uint64_t *held,uint64_t hn,uint64_t *out) {
  if(!out || mode<1 || mode>4 || (hn && !held)) return EINVAL;
  *out=0;char *name;int error=path_copy(path,n,0,&name);if(error) return error;
  sr_tree_gate *g=calloc(1,sizeof(*g));if(!g) {free(name);return ENOMEM;}
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o=find_owner(owner);sr_identity ri;
  error=!o || o->closing?EBUSY:storage_io_uncertain?EIO:sr_stat(root,&ri);
  sr_owned_tree *t=!error?owned_for(&ri,name):NULL;
  if(!error && t) {
    error=verify_tree(root,t);
    if(error==ENOENT && mode==2) {error=0;goto no_owned;}
  }
  if(!error && mode==1 && !t) goto no_owned;
  if(!error && mode==2 && !t) {
    uint64_t existing=0;int missing=sr_open(root,(const uint8_t *)name,strlen(name),SR_DIRECTORY,&existing);
    if(missing==ENOENT)goto no_owned;
    if(!missing)sr_close(existing);
    error=missing?missing:EPERM;
  }
  if(!error && mode==2 && t && t->database && strcmp(t->path,name))error=EPERM;
  if(!error && t && t->active && t->owner!=owner) error=EBUSY;
  if(!error && mode==3 && t && (t->active || t->database)) error=EBUSY;
  if(!error && mode==4 && t && t->database) error=EPERM;
  if(!error && mode==4 && reserved_lock(name)) error=EPERM;
  if(!error && mode==4 && !t) {
    const char *leaf=strrchr(name,'/');leaf=leaf?leaf+1:name;
    if(!strcmp(leaf,"standalone_reports.db") || !strcmp(leaf,"standalone_reports_demo.db") || !strcmp(leaf,"community.db")) error=EPERM;
    char *storage,*final;int parent_fd;
    if(!error) {
      error=parent(root,(const uint8_t *)name,strlen(name),&parent_fd,&storage,&final);
      if(!error) {
        struct stat s;
        if(!fstatat(parent_fd,final,&s,AT_SYMLINK_NOFOLLOW)) {
          int sql=0;
          if(!S_ISREG(s.st_mode) || s.st_nlink!=1) error=EINVAL;
          else error=sql_file_at(parent_fd,final,&sql);
          if(!error && sql) error=EPERM;
        } else if(errno!=ENOENT) error=errno;
        char lock[PATH_MAX];
        if(!error && strlen(final)+strlen(".file-storage-connection.lock")+1<=sizeof(lock)) {
          snprintf(lock,sizeof(lock),"%s.file-storage-connection.lock",final);
          if(!fstatat(parent_fd,lock,&s,AT_SYMLINK_NOFOLLOW)) error=EPERM;
          else if(errno!=ENOENT) error=errno;
        }
        error=finish_pin(root,parent_fd,error);free(storage);
      } else if(error==ENOENT) error=0;
    }
  }
  if(!error) {
    g->directory=mode==2 || mode==3;
    g->path=mode==1?database_gate_name(name):strdup(name);if(!g->path) error=ENOMEM;
    g->root_device=ri.device;g->root_inode=ri.inode;g->owner=owner;g->mode=(int)mode;
  }
  if(!error) for(sr_tree_gate *other=tree_gates;other;other=other->next) {
    if(!same_root_id(&ri,other->root_device,other->root_inode) || !overlap(other,g->path,g->directory)) continue;
    if(permitted(other,owner,held,hn) && gate_contains(other,g->path) &&
        (!g->directory || other->directory)) goto no_owned;
    error=EBUSY;break;
  }
  if(!error) for(sr_private_activity *a=private_activities;a;a=a->next) {
    if(!same_root_id(&ri,a->root_device,a->root_inode)) continue;
    if(mode==3 && (beneath(a->path,g->path) || beneath(g->path,a->path))) {error=EBUSY;break;}
  }
  if(!error) error=no_live_resources(root,&ri,g->path,g->directory,g->mode==1);
  if(!error && coordinator_id==UINT64_MAX) error=EOVERFLOW;
  if(!error) {
    g->id=coordinator_id++;g->next=tree_gates;tree_gates=g;*out=g->id;
    pthread_mutex_unlock(&coordinator_mutex);free(name);return 0;
  }
no_owned:
  pthread_mutex_unlock(&coordinator_mutex);free(g->path);free(g);free(name);return error;
}
int32_t sr_tree_end(uint64_t owner,uint64_t root,uint64_t id) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_tree_gate **p=&tree_gates;while(*p && (*p)->id!=id) p=&(*p)->next;
  int error=0;
  if(*p) {
    sr_tree_gate *g=*p;
    if(g->owner!=owner) error=EPERM;
    else if(g->busy) error=EBUSY;
    else { sr_identity ri;error=sr_stat(root,&ri);
      if(!error && !same_root_id(&ri,g->root_device,g->root_inode))error=ESTALE;
      if(!error)error=no_live_resources(root,&ri,g->path,g->directory,g->mode==1);
    }
    if(!error) {*p=g->next;free(g->path);free(g);}
  }
  pthread_mutex_unlock(&coordinator_mutex);return error;
}
int32_t sr_tree_check(uint64_t owner,uint64_t root,const uint8_t *path,uint64_t n,
    const uint64_t *ids,uint64_t count,uint32_t private_file) {
  if(count && !ids) return EINVAL;
  char *name;int error=path_copy(path,n,0,&name);if(error) return error;
  pthread_mutex_lock(&coordinator_mutex);sr_identity ri;
  error=sr_stat(root,&ri);int found=0;
  if(!error) for(sr_tree_gate *g=tree_gates;g;g=g->next) {
    if(same_root_id(&ri,g->root_device,g->root_inode) && permitted(g,owner,ids,count) &&
       gate_contains(g,name) && (private_file?g->mode==4:(g->mode==1 || g->mode==2))) {found=1;break;}
  }
  pthread_mutex_unlock(&coordinator_mutex);free(name);return error?error:found?0:EPERM;
}
int32_t sr_private_activity_begin(uint64_t owner,uint64_t root,const uint8_t *path,uint64_t n,uint64_t *out) {
  if(!out) return EINVAL;*out=0;
  sr_private_activity *a=calloc(1,sizeof(*a));if(!a)return ENOMEM;
  int error=0;
  if(n)error=path_copy(path,n,0,&a->path);else if(!(a->path=strdup("")))error=ENOMEM;
  if(error){free(a);return error;}
  pthread_mutex_lock(&coordinator_mutex);sr_identity ri;sr_owner *o=find_owner(owner);
  error=!o || o->closing?EBUSY:sr_stat(root,&ri);
  if(!error) for(sr_tree_gate *g=tree_gates;g;g=g->next) {
    if(same_root_id(&ri,g->root_device,g->root_inode) && (g->mode==2 || g->mode==3) &&
        (beneath(g->path,a->path) || beneath(a->path,g->path))) {error=EBUSY;break;}
  }
  if(!error && coordinator_id==UINT64_MAX)error=EOVERFLOW;
  if(!error) {
    a->id=coordinator_id++;a->owner=owner;a->root_device=ri.device;a->root_inode=ri.inode;
    a->next=private_activities;private_activities=a;*out=a->id;
  }
  pthread_mutex_unlock(&coordinator_mutex);if(error){free(a->path);free(a);}return error;
}
int32_t sr_private_activity_end(uint64_t owner,uint64_t id) {
  pthread_mutex_lock(&coordinator_mutex);sr_private_activity **p=&private_activities;
  while(*p && (*p)->id!=id)p=&(*p)->next;
  int error=0;if(*p){sr_private_activity *a=*p;if(a->owner!=owner)error=EPERM;else{*p=a->next;free(a->path);free(a);}}
  pthread_mutex_unlock(&coordinator_mutex);return error;
}

typedef struct sr_tree_entry {
  char *name;
  struct stat identity;
  int fd; /* pinned directory, otherwise -1 */
  struct sr_tree_entry *children,*next;
} sr_tree_entry;
static int same_entry(struct stat *a,struct stat *b) {
  return a->st_dev==b->st_dev && a->st_ino==b->st_ino &&
      ((a->st_mode&S_IFMT)==(b->st_mode&S_IFMT));
}
static int free_inventory(sr_tree_entry *e) {
  int error=0;
  while(e) {
    sr_tree_entry *next=e->next;
    int children=free_inventory(e->children);if(!error)error=children;
    if(e->fd>=0) {int closed=checked_close(e->fd);if(!error)error=closed;}
    free(e->name);free(e);e=next;
  }
  return error;
}
static int inventory(int parent_fd,const char *name,dev_t volume,int generic,sr_tree_entry **out) {
  *out=NULL;
  sr_tree_entry *e=calloc(1,sizeof(*e));if(!e)return ENOMEM;
  e->fd=-1;e->name=strdup(name);if(!e->name){free(e);return ENOMEM;}
  int error=fstatat(parent_fd,name,&e->identity,AT_SYMLINK_NOFOLLOW)?errno:0;
  if(!error && e->identity.st_dev!=volume)error=EXDEV;
  if(!error && !(S_ISREG(e->identity.st_mode)||S_ISDIR(e->identity.st_mode)))error=ELOOP;
  if(!error && S_ISREG(e->identity.st_mode) && e->identity.st_nlink!=1)error=EMLINK;
  if(!error && S_ISREG(e->identity.st_mode) && generic) {
    int sql=0;error=sql_file_at(parent_fd,name,&sql);if(!error && sql)error=EPERM;
  }
  if(!error && S_ISDIR(e->identity.st_mode)) {
    e->fd=openat(parent_fd,name,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if(e->fd<0)error=errno;
    struct stat actual;
    if(!error && fstat(e->fd,&actual))error=errno;
    if(!error && !same_entry(&actual,&e->identity))error=ESTALE;
    int scan=-1;DIR *directory=NULL;
    if(!error) {
      scan=fcntl(e->fd,F_DUPFD_CLOEXEC,0);
      if(scan<0)error=errno;
      else {directory=fdopendir(scan);if(!directory){error=errno;checked_close(scan);}}
    }
    if(directory) {
      for(;;) {
        errno=0;struct dirent *child=readdir(directory);
        if(!child){if(errno && !error)error=errno;break;}
        if(!strcmp(child->d_name,".") || !strcmp(child->d_name,".."))continue;
        sr_tree_entry *item=NULL;
        error=inventory(e->fd,child->d_name,volume,generic,&item);
        if(error)break;
        item->next=e->children;e->children=item;
      }
      // closedir owns the duplicated descriptor. Never close/retry it again.
      if(closedir(directory)) {int closed=errno;storage_io_uncertain=1;if(!error)error=closed;}
    }
  }
  if(error){free_inventory(e);return error;}
  *out=e;return 0;
}
static int sync_directory_fd(int fd) {
  int result;do{result=fsync(fd);}while(result && errno==EINTR);
  return result?errno:0;
}
static int remove_inventory(int parent_fd,sr_tree_entry *e) {
  struct stat current;
  if(fstatat(parent_fd,e->name,&current,AT_SYMLINK_NOFOLLOW))return errno;
  if(!same_entry(&current,&e->identity))return ESTALE;
  if(e->fd>=0) {
    for(sr_tree_entry *child=e->children;child;child=child->next) {
      int error=remove_inventory(e->fd,child);if(error)return error;
    }
    int error=sync_directory_fd(e->fd);if(error)return error;
    if(fstatat(parent_fd,e->name,&current,AT_SYMLINK_NOFOLLOW))return errno;
    if(!same_entry(&current,&e->identity))return ESTALE;
    if(unlinkat(parent_fd,e->name,AT_REMOVEDIR))return errno;
  } else if(unlinkat(parent_fd,e->name,0)) return errno;
  return 0;
}
static int tree_remove(uint64_t owner,uint64_t root,const uint8_t *path,uint64_t n,uint64_t permit,int recursive) {
  char *name;int error=path_copy(path,n,0,&name);if(error)return error;
  if(!permit) {
    char *storage,*leaf;int fd;
    error=parent(root,path,n,&fd,&storage,&leaf);
    if(error==ENOENT) { free(name);return sr_sync(root); }
    if(error){free(name);return error;}
    struct stat existing;
    if(!fstatat(fd,leaf,&existing,AT_SYMLINK_NOFOLLOW))error=EPERM;
    else if(errno!=ENOENT)error=errno;
    else error=sync_directory_fd(fd);
    error=finish_pin(root,fd,error);free(storage);free(name);return error;
  }
  pthread_mutex_lock(&coordinator_mutex);sr_identity ri;
  error=storage_io_uncertain?EIO:sr_stat(root,&ri);
  sr_tree_gate *g=tree_gates;
  while(g && g->id!=permit)g=g->next;
  if(!error && (!g || g->owner!=owner || !same_root_id(&ri,g->root_device,g->root_inode) ||
      strcmp(g->path,name) || (g->mode!=2 && g->mode!=3)))error=EPERM;
  int generic=g?g->mode==3:1;
  if(!error)++g->busy;
  pthread_mutex_unlock(&coordinator_mutex);
  if(error){free(name);return error;}
  char *storage,*leaf;int parent_fd;
  error=parent(root,path,n,&parent_fd,&storage,&leaf);
  sr_tree_entry *entries=NULL;
  if(!error) {
    error=inventory(parent_fd,leaf,(dev_t)ri.device,generic,&entries);
    if(error==ENOENT)error=0; // idempotent missing target still syncs parent
    if(!error && entries && !recursive && entries->children)error=ENOTEMPTY;
    if(!error && entries)error=remove_inventory(parent_fd,entries);
    if(!error)error=sync_directory_fd(parent_fd);
    int freed=free_inventory(entries);if(!error)error=freed;
    error=finish_pin(root,parent_fd,error);free(storage);
  }
  pthread_mutex_lock(&coordinator_mutex);
  --g->busy;
  if(!error) {
    sr_owned_tree **t=&owned_trees;
    while(*t) {
      if(same_root_id(&ri,(*t)->root_device,(*t)->root_inode) && beneath(name,(*t)->path)) {
        sr_owned_tree *old=*t;*t=old->next;free(old->path);free(old);
      } else t=&(*t)->next;
    }
  }
  pthread_mutex_unlock(&coordinator_mutex);free(name);return error;
}

int32_t sr_tree_remove(uint64_t owner,uint64_t root,const uint8_t *path,uint64_t n,uint64_t permit) {
  return tree_remove(owner,root,path,n,permit,1);
}
int32_t sr_tree_remove_empty(uint64_t owner,uint64_t root,const uint8_t *path,uint64_t n,uint64_t permit) {
  return tree_remove(owner,root,path,n,permit,0);
}

/* Worker path operations honor the same tree/file gate as SQLite admission.
 * The registry mutex is never retained over a Dart await/RPC. */
int32_t sr_io_worker_open_permitted(uint64_t worker,uint64_t root,const uint8_t *path,uint64_t n,
    uint32_t purpose,const uint64_t *ids,uint64_t count,uint64_t *out) {
  if(!out || (count && !ids))return EINVAL;*out=0;
  pthread_mutex_lock(&coordinator_mutex);
  sr_io_worker *w=find_worker(worker);
  int error=!w || w->ended?EBUSY:tree_gate_check(root,path,n,w->owner,ids,count,0);
  // worker_open locks this mutex itself. The active gate cannot be ended while
  // its checked handles live; the caller's ticket spans this operation.
  if(!error) {
    sr_worker_handle *h=calloc(1,sizeof(*h));
    sr_owner *o=w?find_owner(w->owner):NULL;
    if(!h)error=ENOMEM;
    else {
      if(!o || o->creator_exited)error=EBUSY;
      else if(storage_io_uncertain)error=EIO;
      else error=sr_open(root,path,n,purpose,out);
      if(!error){h->handle=*out;h->next=w->handles;w->handles=h;}
      else free(h);
    }
  }
  pthread_mutex_unlock(&coordinator_mutex);return error;
}
int32_t sr_io_worker_path(uint64_t worker,uint64_t root,uint32_t operation,
    const uint8_t *from,uint64_t fn,const uint8_t *to,uint64_t tn,const uint64_t *ids,uint64_t count) {
  if(count && !ids)return EINVAL;
  pthread_mutex_lock(&coordinator_mutex);sr_io_worker *w=find_worker(worker);
  int error=!w || w->ended?EBUSY:storage_io_uncertain?EIO:tree_gate_check(root,from,fn,w->owner,ids,count,0);
  if(!error && operation==3)error=tree_gate_check(root,to,tn,w->owner,ids,count,0);
  if(!error) {
    if(operation==1)error=sr_mkdir(root,from,fn);
    else if(operation==2)error=sr_unlink(root,from,fn);
    else if(operation==3)error=sr_rename(root,from,fn,to,tn);
    else error=EINVAL;
  }
  pthread_mutex_unlock(&coordinator_mutex);return error;
}
