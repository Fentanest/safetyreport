/* Independent file-worker close receipts. Only the exit observer calls reap,
 * after actual isolate exit. A Flutter detach notification is not this proof.
 * Handles are attached within the SAME C call that opens them: no Dart gap. */
typedef struct sr_worker_handle {
  uint64_t handle;
  int consumed;
  struct sr_worker_handle *next;
} sr_worker_handle;
typedef struct sr_io_worker {
  uint64_t id, owner;
  int ended, uncertain;
  sr_worker_handle *handles;
  struct sr_io_worker *next;
} sr_io_worker;
static sr_io_worker *io_workers;
static sr_io_worker *find_worker(uint64_t id) {
  for (sr_io_worker *w = io_workers; w; w = w->next) if (w->id == id) return w;
  return NULL;
}
static int finish_file_barrier(uint64_t owner) {
  sr_owner *o = find_owner(owner);
  if(storage_io_uncertain) return EIO;
  if (!o || !o->creator_exited) return 0;
  for (sr_io_worker *w = io_workers; w; w = w->next)
    if (w->owner == owner && !w->ended) return EBUSY;
  // Creator is gone and every file worker supplied a real close receipt.
  // No queued Dart continuation can admit new work. SQLite leases are NEVER
  // affected; their helper reservation/handle receipts remain mandatory.
  for (sr_lease *l = leases; l; l = l->next)
    if (l->owner == owner && l->live && l->kind == SR_ADMISSION) {
      int error = lease_release(owner, l->id); if (error) return error;
    }
  tree_owner_finished(owner);
  o->closing = o->detached = 1; return 0;
}
int32_t sr_io_worker_register(uint64_t owner, uint64_t *out) {
  if (!out) return EINVAL;
  *out = 0;
  sr_io_worker *w = calloc(1, sizeof(*w));
  if (!w) return ENOMEM;
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  int error = !o || o->closing ? EBUSY : storage_io_uncertain ? EIO : 0;
  if (!error && coordinator_id == UINT64_MAX) error = EOVERFLOW;
  if (!error) {
    w->id = coordinator_id++; w->owner = owner;
    w->next = io_workers; io_workers = w; *out = w->id;
  }
  pthread_mutex_unlock(&coordinator_mutex);
  if (error) free(w);
  return error;
}
static int worker_open(uint64_t worker, uint64_t root, const uint8_t *path,
                       uint64_t n, uint32_t purpose, uint64_t *out, int is_root) {
  if (!out) return EINVAL;
  *out = 0;
  sr_worker_handle *h = calloc(1, sizeof(*h));
  if (!h) return ENOMEM;
  pthread_mutex_lock(&coordinator_mutex);
  sr_io_worker *w = find_worker(worker);
  sr_owner *o = w ? find_owner(w->owner) : NULL;
  int error = !w || w->ended || !o || o->creator_exited ? EBUSY : storage_io_uncertain ? EIO : 0;
  if(!error && !is_root)error=tree_gate_check(root,path,n,w->owner,NULL,0,0);
  if (!error) error = is_root ? sr_root_open(path, n, out) : sr_open(root, path, n, purpose, out);
  if (!error) { h->handle = *out; h->next = w->handles; w->handles = h; }
  pthread_mutex_unlock(&coordinator_mutex);
  if (error) free(h);
  return error;
}
int32_t sr_io_worker_root(uint64_t worker, const uint8_t *path, uint64_t n, uint64_t *out) {
  return worker_open(worker, 0, path, n, 0, out, 1);
}
int32_t sr_io_worker_open(uint64_t worker, uint64_t root, const uint8_t *path,
                         uint64_t n, uint32_t purpose, uint64_t *out) {
  return worker_open(worker, root, path, n, purpose, out, 0);
}
int32_t sr_io_worker_close(uint64_t worker, uint64_t handle) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_io_worker *w = find_worker(worker);
  sr_worker_handle *h = w ? w->handles : NULL;
  while (h && h->handle != handle) h = h->next;
  int error = !h ? EBADF : h->consumed ? 0 : sr_close(handle);
  if (h && !h->consumed && error != EBUSY) {
    h->consumed = 1;
    if (error) { w->uncertain = 1; storage_io_uncertain = 1; }
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_io_worker_reap(uint64_t worker) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_io_worker *w = find_worker(worker);
  int error = !w ? ENOENT : w->uncertain || storage_io_uncertain ? EIO : 0;
  if (!error && !w->ended) {
    // Preflight every handle before consuming any. A concurrently pinned IO
    // keeps the entire receipt pending; no forced release of active IO.
    pthread_mutex_lock(&handles_mutex);
    for (sr_worker_handle *h = w->handles; h; h = h->next) if (!h->consumed) {
      sr_handle_entry *e = handles;
      while (e && e->id != h->handle) e = e->next;
      if (!e) error = EBADF;
      else if (e->active) error = EBUSY;
      if (error) break;
    }
    pthread_mutex_unlock(&handles_mutex);
    if (!error) for (sr_worker_handle *h = w->handles; h; h = h->next) if (!h->consumed) {
      error = sr_close(h->handle);
      if (error != EBUSY) h->consumed = 1;
      if (error) { if (error != EBUSY) { w->uncertain = 1; storage_io_uncertain = 1; } break; }
    }
    if (!error) w->ended = 1;
  }
  if (!error) {
    int pending = finish_file_barrier(w->owner);
    if (pending != EBUSY) error = pending;
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
int32_t sr_owner_creator_exit(uint64_t owner) {
  pthread_mutex_lock(&coordinator_mutex);
  sr_owner *o = find_owner(owner);
  int error = !o ? ENOENT : 0;
  if (!error) {
    o->creator_exited = 1; o->closing = 1;
    error = finish_file_barrier(owner);
  }
  pthread_mutex_unlock(&coordinator_mutex); return error;
}
