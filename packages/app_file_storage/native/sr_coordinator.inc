/* Process-singleton owner and OFD lease registry. Included by sr_storage.c so
 * the plugin and every FFI worker use exactly one copy. No async waits here.
 * Detach closes admission only; SQLite close receipts are a separate layer. */
typedef struct sr_owner {
  uint64_t id, active;
  int closing, detached;
  struct sr_owner *next;
} sr_owner;
typedef struct sr_slot {
  uint64_t owner, root, lock;
  sr_identity identity, root_identity;
  char *path;
  uint64_t connection, drain, exchange, shared, exclusive;
  struct sr_slot *next;
} sr_slot;
typedef struct sr_lease {
  uint64_t id, owner, parent, children;
  uint32_t kind;
  sr_slot *slot;
  int live;
  struct sr_lease *next;
} sr_lease;
static pthread_mutex_t coordinator_mutex = PTHREAD_MUTEX_INITIALIZER;
static sr_owner *owners;
static sr_slot *slots;
static sr_lease *leases;
static uint64_t coordinator_id = 1;
static sr_owner *find_owner(uint64_t id) {
  for (sr_owner *o = owners; o; o = o->next) if (o->id == id) return o;
  return NULL;
}
static sr_lease *find_lease(uint64_t id) {
  for (sr_lease *l = leases; l; l = l->next) if (l->id == id) return l;
  return NULL;
}
int32_t sr_owner_register(uint64_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  sr_owner *o = calloc(1, sizeof(*o));
  if (!o) return ENOMEM;
  pthread_mutex_lock(&coordinator_mutex);
  do { arc4random_buf(&o->id, sizeof(o->id)); } while (!o->id || find_owner(o->id));
  o->next = owners; owners = o; *out = o->id;
  pthread_mutex_unlock(&coordinator_mutex); return 0;
}
/* Each admitted operation gets a unique barrier ticket, not a forgeable count.
 * Its completion is allowed after admission closes. */
int32_t sr_owner_enter(uint64_t owner, uint64_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  sr_lease *l = calloc(1, sizeof(*l));
  if (!l) return ENOMEM;
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  int error = !o ? ENOENT : o->closing ? EBUSY : 0;
  if (!error && coordinator_id == UINT64_MAX) error = EOVERFLOW;
  if (!error) {
    l->id = coordinator_id++; l->owner = owner; l->kind = SR_ADMISSION;
    l->live = 1; l->next = leases; leases = l; ++o->active; *out = l->id;
  }
  pthread_mutex_unlock(&coordinator_mutex);
  if (error) free(l);
  return error;
}
int32_t sr_owner_detach(uint64_t owner) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  int error = !o ? ENOENT : 0;
  if (o) {
    o->closing = 1;
    if (o->active) error = EBUSY;
    else o->detached = 1;
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_owner_state(uint64_t owner, uint32_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  if (o) *out = o->detached ? 2 : o->closing ? 1 : 0;
  pthread_mutex_unlock(&coordinator_mutex); return o ? 0 : ENOENT;
}
static int slot_for(uint64_t owner, uint64_t root, const uint8_t *path,
                    uint64_t n, sr_slot **out) {
  char *name;
  int error = path_copy(path, n, 0, &name);
  if (error) return error;
  sr_identity ri;
  error = sr_stat(root, &ri);
  if (error) { free(name); return error; }
  for (sr_slot *s = slots; s; s = s->next) {
    if (s->root_identity.device != ri.device ||
        s->root_identity.inode != ri.inode || strcmp(s->path, name)) continue;
    error = sr_matches(root, path, n, s->lock);
    if (error) { free(name); return error; }
    if (s->owner != owner) continue;
    free(name); *out = s; return 0;
  }
  sr_slot *s = calloc(1, sizeof(*s));
  if (!s) { free(name); return ENOMEM; }
  int fd;
  error = pin(root, 1, &fd);
  if (!error) {
    int copy = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    error = copy < 0 ? errno : keep(copy, 1, &s->root);
    unpin(root, fd);
  }
  if (!error) error = sr_open(s->root, path, n, SR_LOCK_FILE, &s->lock);
  if (!error) error = sr_stat(s->lock, &s->identity);
  if (error) {
    if (s->lock) sr_close(s->lock);
    if (s->root) sr_close(s->root);
    free(name); free(s); return error;
  }
  s->owner = owner; s->root_identity = ri; s->path = name;
  s->next = slots; slots = s; *out = s; return 0;
}
static void discard_empty_slot(sr_slot *s) {
  if (!s || s->connection || s->drain || s->exchange || s->shared || s->exclusive) return;
  sr_slot **p = &slots;
  while (*p && *p != s) p = &(*p)->next;
  if (!*p) return;
  *p = s->next;
  /* These private handles cannot have IO in flight. Close consumes even on IO
   * error; all OFD ranges have already been unlocked. Never unlink the file. */
  sr_close(s->lock); sr_close(s->root); free(s->path); free(s);
}
/* Entry kinds: connection and drain have no parent. Exchange is a drain's
 * child, and activity/exclusive write are connection children. Only identical
 * owner+checked lock inode shares an OFD and range reference counts. */
int32_t sr_lease_acquire(uint64_t owner, uint64_t root, const uint8_t *path,
                         uint64_t n, uint32_t kind, uint64_t parent_id,
                         uint64_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  sr_lease *l = calloc(1, sizeof(*l));
  if (!l) return ENOMEM;
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  sr_lease *p = parent_id ? find_lease(parent_id) : NULL;
  sr_slot *s = NULL;
  int error = !o ? ENOENT : o->closing ? EBUSY : 0;
  if (!error && coordinator_id == UINT64_MAX) error = EOVERFLOW;
  if (!error) {
    if (kind == SR_CONNECTION || kind == SR_DRAIN) {
      if (parent_id) error = EINVAL;
      else error = slot_for(owner, root, path, n, &s);
    } else if (!p || !p->live || p->owner != owner) error = EINVAL;
    else {
      s = p->slot;
      if (!s || (kind == SR_EXCHANGE ? p->kind != SR_DRAIN :
          (kind != SR_ACTIVITY && kind != SR_WRITE_EXCLUSIVE) ||
          p->kind != SR_CONNECTION)) error = EINVAL;
      if (!error) error = sr_matches(s->root, (const uint8_t *)s->path,
                                     strlen(s->path), s->lock);
    }
  }
  if (!error) switch (kind) {
    case SR_CONNECTION:
      if (s->drain || s->exchange) { error = EBUSY; break; }
      error = sr_range(s->lock, 0, SR_SHARED);
      if (!error) {
        if (!s->connection) error = sr_range(s->lock, 1, SR_SHARED);
        int unlocked = sr_range(s->lock, 0, SR_UNLOCK);
        if (!error) error = unlocked;
      }
      if (!error) ++s->connection;
      break;
    case SR_DRAIN:
      if (s->drain) error = EBUSY;
      else { error = sr_range(s->lock, 0, SR_EXCLUSIVE); if (!error) ++s->drain; }
      break;
    case SR_EXCHANGE:
      if (s->connection || s->exchange) error = EBUSY;
      else { error = sr_range(s->lock, 1, SR_EXCLUSIVE); if (!error) ++s->exchange; }
      break;
    case SR_ACTIVITY:
      if (s->exclusive) error = EBUSY;
      else {
        if (!s->shared) error = sr_range(s->lock, 2, SR_SHARED);
        if (!error) ++s->shared;
      }
      break;
    case SR_WRITE_EXCLUSIVE:
      if (s->shared || s->exclusive) error = EBUSY;
      else { error = sr_range(s->lock, 2, SR_EXCLUSIVE); if (!error) ++s->exclusive; }
      break;
    default: error = EINVAL;
  }
  if (!error) {
    l->id = coordinator_id++; l->owner = owner; l->slot = s; l->kind = kind;
    l->parent = parent_id; l->live = 1; l->next = leases; leases = l;
    if (p) ++p->children;
    *out = l->id;
  }
  if (error) discard_empty_slot(s);
  pthread_mutex_unlock(&coordinator_mutex);
  if (error) free(l);
  return error;
}
int32_t sr_lease_check(uint64_t owner, uint64_t id) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  sr_lease *l = find_lease(id);
  int error = !o || !l || l->owner != owner || !l->live ? ENOENT :
              o->closing ? EBUSY : 0;
  if (!error && l->slot) error = sr_matches(l->slot->root,
      (const uint8_t *)l->slot->path, strlen(l->slot->path), l->slot->lock);
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_lease_release(uint64_t owner, uint64_t id) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_lease *l = find_lease(id);
  int error = !l || l->owner != owner ? ENOENT : 0;
  if (!error && l->live) {
    if (l->children) error = EBUSY;
    else {
      sr_slot *s = l->slot;
      uint64_t *count = NULL; uint32_t range = 0;
      switch (l->kind) {
        case SR_CONNECTION: count = &s->connection; range = 1; break;
        case SR_DRAIN: count = &s->drain; range = 0; break;
        case SR_EXCHANGE: count = &s->exchange; range = 1; break;
        case SR_ACTIVITY: count = &s->shared; range = 2; break;
        case SR_WRITE_EXCLUSIVE: count = &s->exclusive; range = 2; break;
        case SR_ADMISSION: break;
        default: error = EINVAL;
      }
      if (!error && count && *count == 1) error = sr_range(s->lock, range, SR_UNLOCK);
      if (!error) {
        if (count) --*count;
        else {
          sr_owner *o = find_owner(owner); --o->active;
          if (o->closing && !o->active) o->detached = 1;
        }
        if (l->parent) --find_lease(l->parent)->children;
        l->live = 0;
        discard_empty_slot(s);
      }
    }
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
