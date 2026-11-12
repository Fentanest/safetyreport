/* Process-singleton owner and OFD lease registry. Included by sr_storage.c so
 * the plugin and every FFI worker use exactly one copy. No async waits here.
 * Detach closes admission only; SQLite close receipts are a separate layer. */
typedef struct sr_owner {
  uint64_t id, active;
  int closing, detached, creator_exited;
  struct sr_owner *next;
} sr_owner;
typedef struct sr_slot {
  uint64_t owner, root, lock;
  sr_identity identity, root_identity;
  char *path;
  uint64_t connection, drain, exchange, shared, exclusive, borrowed, claims;
  struct sr_slot *next;
} sr_slot;
typedef struct sr_lease {
  uint64_t id, owner, parent, children;
  uint32_t kind;
  sr_slot *slot;
  int live;
  uint32_t role;
  int64_t resource;
  char host[65];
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
  if (!error && storage_io_uncertain) error = EIO;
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
    if (storage_io_uncertain) error = EIO;
    else if (o->active) error = EBUSY;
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
    int closed=unpin(root,fd);if(!error) error=closed;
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
  if (!s || s->connection || s->drain || s->exchange || s->shared || s->exclusive || s->borrowed || s->claims) return;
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
static int lease_acquire(uint64_t owner, uint64_t root, const uint8_t *path,
                         uint64_t n, uint32_t kind, uint64_t parent_id,
                         uint64_t *out, uint32_t role, const char *host, int64_t resource, uint64_t related) {
  if (!out) return EINVAL;
  *out = 0;
  sr_lease *l = calloc(1, sizeof(*l));
  if (!l) return ENOMEM;
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  sr_lease *p = parent_id ? find_lease(parent_id) : NULL;
  sr_slot *s = NULL;
  int error = !o ? ENOENT : o->closing ? EBUSY : 0;
  if (!error && storage_io_uncertain) error = EIO;
  if (!error && related) {
    sr_lease *main=find_lease(related);
    if(!main || !main->live || main->owner!=owner || main->role!=SR_HANDLE ||
       (main->kind!=SR_CONNECTION && main->kind!=SR_BORROWED)) error=EPERM;
    else { role=main->role;host=main->host;resource=main->resource; }
  }
  if (!error && coordinator_id == UINT64_MAX) error = EOVERFLOW;
  if (!error) {
    if (kind == SR_CONNECTION || kind == SR_DRAIN) {
      if (parent_id) error = EINVAL;
      else {
        error=tree_gate_check(root,path,n,owner,NULL,0,1);
        if(!error)error = slot_for(owner, root, path, n, &s);
      }
    } else if (!p || !p->live || p->owner != owner) error = EINVAL;
    else {
      s = p->slot;
      if (!s || (kind == SR_BORROWED ? p->kind != SR_EXCHANGE :
          kind == SR_EXCHANGE ? p->kind != SR_DRAIN :
          (kind != SR_ACTIVITY && kind != SR_WRITE_EXCLUSIVE) ||
          p->kind != SR_CONNECTION)) error = EINVAL;
      if (!error) error = sr_matches(s->root, (const uint8_t *)s->path,
                                     strlen(s->path), s->lock);
    }
  }
  if (!error) switch (kind) {
    case SR_BORROWED: ++s->borrowed; break;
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
    l->parent = parent_id; l->live = 1; l->role = role; l->resource = resource;
    if (host) memcpy(l->host, host, strlen(host) + 1);
    l->next = leases; leases = l;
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
static int lease_release(uint64_t owner, uint64_t id) {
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
        case SR_BORROWED: break;
        case SR_ADMISSION: break;
        default: error = EINVAL;
      }
      if (!error && count && *count == 1) error = sr_range(s->lock, range, SR_UNLOCK);
      if (!error) {
        if (count) --*count;
        else if (l->kind == SR_BORROWED) --s->borrowed;
        else {
          sr_owner *o = find_owner(owner); --o->active;
          if (o->closing && !o->active && !storage_io_uncertain) o->detached = 1;
        }
        if (l->parent) --find_lease(l->parent)->children;
        l->live = 0;
        discard_empty_slot(s);
      }
    }
  }
  return error;
}

int32_t sr_lease_release(uint64_t owner, uint64_t id) {
  pthread_mutex_lock(&coordinator_mutex);
  int error = lease_release(owner, id);
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
static int valid_host(const uint8_t *host, uint64_t n, char out[65]) {
  if (!host || n < 8 || n > 64) return EINVAL;
  for (uint64_t i = 0; i < n; ++i)
    if (!((host[i] >= '0' && host[i] <= '9') || (host[i] >= 'a' && host[i] <= 'f'))) return EINVAL;
  memcpy(out, host, n); out[n] = 0; return 0;
}
int32_t sr_lease_acquire(uint64_t owner, uint64_t root, const uint8_t *path,
                       uint64_t n, uint32_t kind, uint64_t parent, uint64_t *out) {
  return lease_acquire(owner, root, path, n, kind, parent, out, 0, NULL, 0, 0);
}
int32_t sr_lease_acquire_tagged(uint64_t owner, uint64_t root, const uint8_t *path,
                       uint64_t n, uint32_t kind, uint64_t parent, uint32_t role,
                       const uint8_t *host, uint64_t hn, int64_t resource, uint64_t *out) {
  char name[65];
  if (out) *out = 0;
  int error = valid_host(host, hn, name);
  if (error) return error;
  if ((kind != SR_CONNECTION && kind != SR_BORROWED) ||
      (role != SR_PENDING && role != SR_RAW && role != SR_SCOPE) || resource < 0) return EINVAL;
  return lease_acquire(owner, root, path, n, kind, parent, out, role, name, resource, 0);
}
/* A VFS-opened ATTACH file belongs to the same real helper SQLite handle.
 * Clone its exact host/resource tag atomically, before opening the child file.
 * The child's actual xClose (or that exact helper close receipt) releases it. */
int32_t sr_sqlite_child_acquire(uint64_t owner,uint64_t root,const uint8_t *path,
    uint64_t n,uint64_t main,uint64_t *out) {
  return lease_acquire(owner,root,path,n,SR_CONNECTION,0,out,0,NULL,0,main);
}
int32_t sr_lease_tag(uint64_t owner, uint64_t id, uint32_t role,
                    const uint8_t *host, uint64_t hn, int64_t resource) {
  char name[65] = {0};
  int error = role == SR_HANDLE ? valid_host(host, hn, name) : 0;
  if (error || resource < 0) return error ? error : EINVAL;
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner); sr_lease *l = find_lease(id);
  if (!o || o->closing || !l || !l->live || l->owner != owner) error = EBUSY;
  else if (role == SR_HANDLE) {
    if ((l->kind != SR_CONNECTION && l->kind != SR_BORROWED) ||
        (l->role != 0 && l->role != SR_PENDING) ||
        (l->role == SR_PENDING && strcmp(l->host, name))) error = EINVAL;
    else { l->role = role; l->resource = resource; memcpy(l->host, name, sizeof(name)); }
  } else if (role != SR_WRITE_TAG || l->role ||
             (l->kind != SR_ACTIVITY && l->kind != SR_WRITE_EXCLUSIVE)) error = EINVAL;
  else l->role = role;
  pthread_mutex_unlock(&coordinator_mutex); return error;
}

/* Reclaim ownership lives in the same process registry as the OFD leases.
 * Detached means the admitted file barrier completed, never merely detaching.
 * Receipts prove exact helper host + resource IDs, not an owner-wide close. */
typedef struct sr_family_record {
  sr_identity root_identity;
  char *path;
  uint64_t claim, operation, claimant, revision, released_total, result_operation;
  int64_t released, at;
  sr_slot *slot; /* retained only while a claim is running */
  struct sr_family_record *next;
} sr_family_record;
static sr_family_record *families;
static int same_family(sr_slot *s, sr_family_record *f) {
  return s && s->root_identity.device == f->root_identity.device &&
      s->root_identity.inode == f->root_identity.inode && !strcmp(s->path, f->path);
}
static int family_record(uint64_t root, const uint8_t *path, uint64_t n,
                         sr_family_record **out) {
  char *name; int error = path_copy(path, n, 0, &name);
  if (error) return error;
  sr_identity ri; error = sr_stat(root, &ri);
  if (error) { free(name); return error; }
  for (sr_family_record *f = families; f; f = f->next) {
    if (f->root_identity.device == ri.device && f->root_identity.inode == ri.inode &&
        !strcmp(f->path, name)) { free(name); *out = f; return 0; }
  }
  sr_family_record *f = calloc(1, sizeof(*f));
  if (!f) { free(name); return ENOMEM; }
  f->root_identity = ri; f->path = name; f->next = families; families = f;
  *out = f; return 0;
}
static sr_family_record *find_claim(uint64_t owner, uint64_t claim) {
  if (!claim) return NULL;
  sr_owner *o = find_owner(owner);
  if (!o || o->closing) return NULL;
  for (sr_family_record *f = families; f; f = f->next)
    if (f->claim == claim && f->claimant == owner) return f;
  return NULL;
}
static void claim_info(sr_family_record *f, sr_claim_info *out) {
  out->claim = f->claim; out->operation = f->operation;
  out->revision = f->revision; out->released_total = f->released_total;
  out->released = f->released; out->at = f->at;
}
int32_t sr_claim_begin(uint64_t owner, uint64_t root, const uint8_t *path,
                        uint64_t n, sr_claim_info *out) {
  if (!out) return EINVAL;
  memset(out, 0, sizeof(*out));
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner); sr_family_record *f = NULL;
  int error = storage_io_uncertain ? EIO : !o || o->closing ? EBUSY : family_record(root, path, n, &f);
  if (!error && f->claim) {
    sr_owner *previous = find_owner(f->claimant);
    if (!previous || !previous->detached) error = EBUSY;
  }
  if (!error && coordinator_id > UINT64_MAX - 2) error = EOVERFLOW;
  sr_slot *slot = NULL;
  if (!error) error = slot_for(owner, root, path, n, &slot);
  if (!error) {
    if (f->claim) {
      out->takeover = 1;
      --f->slot->claims;
      if (f->slot != slot) discard_empty_slot(f->slot);
    } else f->operation = coordinator_id++;
    f->claim = coordinator_id++; f->claimant = owner;
    f->slot = slot; ++slot->claims;
    claim_info(f, out);
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_claim_result(uint64_t root, const uint8_t *path, uint64_t n, sr_claim_info *out) {
  if (!out) return EINVAL;
  memset(out, 0, sizeof(*out));
  pthread_mutex_lock(&coordinator_mutex);
  sr_family_record *f; int error = family_record(root, path, n, &f);
  if (!error && f->revision) {
    // Results must survive a later begin/takeover. The last result's operation
    // is kept separately from the running claim's operation.
    out->operation = f->result_operation;
    out->revision = f->revision; out->released_total = f->released_total;
    out->released = f->released; out->at = f->at;
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_claim_done(uint64_t owner, uint64_t claim, int64_t released) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_family_record *f = find_claim(owner, claim);
  // Replaying a completed/stale claim cannot end a new claimant's operation.
  if (!f) { pthread_mutex_unlock(&coordinator_mutex); return 0; }
  if (released >= 0 && (f->revision == UINT64_MAX ||
      (uint64_t)released > UINT64_MAX - f->released_total)) {
    pthread_mutex_unlock(&coordinator_mutex); return EOVERFLOW;
  }
  if (released >= 0) {
    ++f->revision; f->released_total += (uint64_t)released;
    f->released = released; f->result_operation = f->operation;
    struct timeval now; gettimeofday(&now, NULL);
    f->at = (int64_t)now.tv_sec * 1000 + now.tv_usec / 1000;
  }
  f->claim = 0; --f->slot->claims; discard_empty_slot(f->slot); f->slot = NULL;
  pthread_mutex_unlock(&coordinator_mutex); return 0;
}
static int receipt_has(sr_lease *l, const char *host, const sr_closed_resource *closed, uint64_t n) {
  if (strcmp(l->host, host)) return 0;
  uint32_t role = l->role == SR_SCOPE ? SR_PENDING : l->role;
  if (role != SR_HANDLE && role != SR_RAW && role != SR_PENDING) return 0;
  for (uint64_t i = 0; i < n; ++i)
    if (closed[i].role == role && closed[i].id == l->resource) return 1;
  return 0;
}
int32_t sr_reclaim_finish(uint64_t claimant, uint64_t claim, uint64_t target,
    uint64_t root, const uint8_t *path, uint64_t n, const uint8_t *host, uint64_t hn,
    const sr_closed_resource *closed, uint64_t count, uint64_t *out) {
  if (!out || (count && !closed) || count > 1000000) return EINVAL;
  *out = 0;
  char name[65]; int error = valid_host(host, hn, name);
  if (error) return error;
  for (uint64_t i = 0; i < count; ++i)
    if (closed[i].id < 0 || (closed[i].role != SR_HANDLE && closed[i].role != SR_RAW &&
                           closed[i].role != SR_PENDING)) return EINVAL;
  pthread_mutex_lock(&coordinator_mutex);
  sr_family_record *f = find_claim(claimant, claim), *requested = NULL;
  sr_owner *o = find_owner(target);
  if(storage_io_uncertain) error=EIO;
  else if (!f || !o || !o->detached) error = EBUSY;
  if (!error) error = family_record(root, path, n, &requested);
  if (!error && requested != f) error = EINVAL;
  if (!error) error = sr_matches(f->slot->root, (const uint8_t *)f->path, strlen(f->path), f->slot->lock);
  if (!error) for (sr_lease *l = leases; l; l = l->next) {
    if (!l->live || l->owner != target || !same_family(l->slot, f) ||
        (l->kind != SR_CONNECTION && l->kind != SR_BORROWED) ||
        !receipt_has(l, name, closed, count)) continue;
    // The helper closed the actual handle/worker/reservation. Only its direct
    // activity children can be proven by that same receipt. Unknown children
    // preserve the parent rather than releasing a partial unproven chain.
    int unproven = 0;
    for (sr_lease *w = leases; w; w = w->next) if (w->live && w->parent == l->id)
      if (w->children || (w->kind != SR_ACTIVITY && w->kind != SR_WRITE_EXCLUSIVE)) unproven = 1;
    if (unproven) continue;
    for (sr_lease *w = leases; w; w = w->next) if (w->live && w->parent == l->id) {
      error = lease_release(target, w->id);
      if (error) break;
      ++*out;
    }
    if (error) break;
    error = lease_release(target, l->id);
    if (error) break;
    ++*out;
  }
  if (!error) {
    int exchange = 0;
    for (sr_lease *l = leases; l; l = l->next)
      if (l->live && l->owner == target && same_family(l->slot, f) && l->kind == SR_EXCHANGE) exchange = 1;
    if (!exchange) for (sr_lease *l = leases; l; l = l->next)
      if (l->live && l->owner == target && same_family(l->slot, f) && l->kind == SR_DRAIN && !l->children) {
        error = lease_release(target, l->id); if (error) break; ++*out;
      }
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_exchange_adopt(uint64_t claimant, uint64_t claim, uint64_t target,
    uint64_t root, const uint8_t *path, uint64_t n, uint64_t *drain, uint64_t *exchange) {
  if (!drain || !exchange) return EINVAL;
  *drain = *exchange = 0;
  pthread_mutex_lock(&coordinator_mutex);
  sr_family_record *f = find_claim(claimant, claim), *requested = NULL;
  sr_owner *o = find_owner(target);
  int error = storage_io_uncertain ? EIO : !f || !o || !o->detached ? EBUSY : family_record(root, path, n, &requested);
  if (!error && requested != f) error = EINVAL;
  sr_lease *d = NULL, *e = NULL; uint64_t found = 0;
  if (!error) for (sr_lease *l = leases; l; l = l->next) {
    if (!l->live || l->owner != target || !same_family(l->slot, f)) continue;
    ++found;
    if (l->kind == SR_DRAIN) d = l;
    if (l->kind == SR_EXCHANGE) e = l;
  }
  if (!error && (found != 2 || !d || !e || e->parent != d->id ||
      d->children != 1 || e->children || d->slot != e->slot)) error = EBUSY;
  if (!error) error = sr_matches(d->slot->root, (const uint8_t *)f->path, strlen(f->path), d->slot->lock);
  if (!error) {
    sr_slot *s = f->slot;
    if (s != d->slot && (s->connection || s->drain || s->exchange || s->shared || s->exclusive || s->borrowed)) error = EBUSY;
    else {
      // Preserve the *same* locked OFD: no unlock/reacquire gap on takeover.
      --s->claims; ++d->slot->claims; f->slot = d->slot;
      d->slot->owner = claimant; d->owner = e->owner = claimant;
      if (s != d->slot) discard_empty_slot(s);
      *drain = d->id; *exchange = e->id;
    }
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_registry_list(uint64_t index, sr_lease_info *out) {
  if (!out) return EINVAL;
  memset(out, 0, sizeof(*out));
  pthread_mutex_lock(&coordinator_mutex);
  sr_lease *selected = NULL;
  for (sr_lease *l = leases; l; l = l->next) {
    if (!l->live) continue;
    if (!index--) { selected = l; break; }
  }
  if (selected) {
    sr_lease *l = selected; sr_owner *o = find_owner(l->owner);
    out->id = l->id; out->owner = l->owner; out->parent = l->parent;
    out->kind = l->kind; out->role = l->role; out->resource = l->resource;
    out->state = o->detached ? 2 : o->closing ? 1 : 0;
    memcpy(out->host, l->host, sizeof(out->host));
    if (l->slot) {
      out->root_device = l->slot->root_identity.device;
      out->root_inode = l->slot->root_identity.inode;
      out->lock_device = l->slot->identity.device;
      out->lock_inode = l->slot->identity.inode;
      memcpy(out->path, l->slot->path, strlen(l->slot->path) + 1);
    }
  }
  pthread_mutex_unlock(&coordinator_mutex); return selected ? 0 : ENOENT;
}
int32_t sr_registry_counts(uint64_t *detaching, uint64_t *claims) {
  if (!detaching || !claims) return EINVAL;
  *detaching = *claims = 0;
  pthread_mutex_lock(&coordinator_mutex);
  for (sr_owner *o = owners; o; o = o->next) if (o->closing && !o->detached) ++*detaching;
  for (sr_family_record *f = families; f; f = f->next) if (f->claim) ++*claims;
  pthread_mutex_unlock(&coordinator_mutex); return 0;
}
/* Atomic host/reference snapshot for observer GC. Per-index observations must
 * never be used to drop evidence while another isolate mutates the registry. */
int32_t sr_registry_snapshot(sr_lease_info *rows, uint64_t capacity, uint64_t *count,
                             uint64_t *detaching, uint64_t *claims) {
  if (!count || !detaching || !claims || (capacity && !rows)) return EINVAL;
  *count = *detaching = *claims = 0;
  pthread_mutex_lock(&coordinator_mutex);
  for (sr_lease *l = leases; l; l = l->next) if (l->live) ++*count;
  for (sr_owner *o = owners; o; o = o->next) if (o->closing && !o->detached) ++*detaching;
  for (sr_family_record *f = families; f; f = f->next) if (f->claim) ++*claims;
  if (*count > capacity) { pthread_mutex_unlock(&coordinator_mutex); return ENOBUFS; }
  uint64_t i = 0;
  for (sr_lease *l = leases; l; l = l->next) {
    if (!l->live) continue;
    sr_lease_info *out = &rows[i++]; memset(out, 0, sizeof(*out));
    sr_owner *o = find_owner(l->owner);
    out->id = l->id; out->owner = l->owner; out->parent = l->parent;
    out->kind = l->kind; out->role = l->role; out->resource = l->resource;
    out->state = o->detached ? 2 : o->closing ? 1 : 0;
    memcpy(out->host, l->host, sizeof(out->host));
    if (l->slot) {
      out->root_device = l->slot->root_identity.device; out->root_inode = l->slot->root_identity.inode;
      out->lock_device = l->slot->identity.device; out->lock_inode = l->slot->identity.inode;
      memcpy(out->path, l->slot->path, strlen(l->slot->path) + 1);
    }
  }
  pthread_mutex_unlock(&coordinator_mutex); return 0;
}
