static void owned_tree_contract(uint64_t root,const char *absolute_root) {
  uint64_t owner,other,worker,other_worker,gate,h,connection,denied,length;
  uint8_t relative[PATH_MAX];char tree[PATH_MAX],file[PATH_MAX],lock[PATH_MAX];
  OK(sr_owner_register(&owner));OK(sr_owner_register(&other));
  OK(sr_io_worker_register(owner,&worker));OK(sr_io_worker_register(other,&other_worker));
  OK(sr_tree_create(owner,root,NULL,0,BYTES("db-stage-"),1,relative,sizeof(relative),&length));
  assert(length && length<sizeof(tree));memcpy(tree,relative,(size_t)length);tree[length]=0;
  assert(strlen(tree)+64<sizeof(file));snprintf(file,sizeof(file),"%s/ready.db",tree);
  snprintf(lock,sizeof(lock),"%s.file-storage-connection.lock",file);
  coordinator_busy(sr_tree_begin(owner,root,BYTES(tree),3,NULL,0,&denied));
  OK(sr_tree_begin(owner,root,BYTES(file),1,NULL,0,&gate));assert(gate);
  OK(sr_tree_check(owner,root,BYTES(file),&gate,1,0));
  assert(sr_tree_check(other,root,BYTES(file),&gate,1,0)==EPERM);
  OK(sr_io_worker_open_permitted(worker,root,BYTES(file),SR_CREATE_EXCLUSIVE,&gate,1,&h));
  const uint8_t header[16]="SQLite format 3";OK(sr_write(h,header,sizeof(header)));OK(sr_sync(h));
  coordinator_busy(sr_tree_end(owner,root,gate)); // real child FD still open
  coordinator_busy(sr_lease_acquire(other,root,BYTES(lock),SR_CONNECTION,0,&denied));
  coordinator_busy(sr_io_worker_open(other_worker,root,BYTES(file),SR_READ,&denied));
  OK(sr_io_worker_close(worker,h));OK(sr_tree_end(owner,root,gate));OK(sr_tree_end(owner,root,gate));
  // A mutation of another owned DB family must not inherit the whole tree's
  // exclusion scope or deadlock against this family's valid exchange.
  uint64_t drain,exchange,second_gate;
  OK(sr_lease_acquire(owner,root,BYTES(lock),SR_DRAIN,0,&drain));
  OK(sr_lease_acquire(owner,root,BYTES(lock),SR_EXCHANGE,drain,&exchange));
  char second[PATH_MAX];snprintf(second,sizeof(second),"%s/second.db",tree);
  OK(sr_tree_begin(owner,root,BYTES(second),1,NULL,0,&second_gate));
  OK(sr_io_worker_open_permitted(worker,root,BYTES(second),SR_CREATE_EXCLUSIVE,&second_gate,1,&h));
  OK(sr_write(h,header,sizeof(header)));OK(sr_io_worker_close(worker,h));
  coordinator_busy(sr_tree_begin(owner,root,BYTES(tree),2,NULL,0,&denied));
  OK(sr_tree_end(owner,root,second_gate));
  OK(sr_lease_release(owner,exchange));OK(sr_lease_release(owner,drain));
  OK(sr_lease_acquire(owner,root,BYTES(lock),SR_CONNECTION,0,&connection));
  coordinator_busy(sr_tree_begin(owner,root,BYTES(tree),2,NULL,0,&denied));
  OK(sr_lease_release(owner,connection));
  OK(sr_io_worker_reap(worker));OK(sr_owner_creator_exit(owner));
  coordinator_busy(sr_tree_begin(other,root,BYTES(tree),3,NULL,0,&denied)); // DB tree never generic GC
  // A symlink anywhere blocks the *entire inventory* before any file is removed.
  char alias[PATH_MAX],outside[PATH_MAX];
  assert(strlen(absolute_root)+strlen(tree)+32<sizeof(alias));
  snprintf(alias,sizeof(alias),"%s/%s/alias",absolute_root,tree);
  snprintf(outside,sizeof(outside),"%s/outside",absolute_root);
  assert(symlink(outside,alias)==0);
  OK(sr_tree_begin(other,root,BYTES(tree),2,NULL,0,&gate));
  assert(sr_tree_remove(other,root,BYTES(tree),gate)==ELOOP);
  OK(sr_tree_end(other,root,gate));
  h=open_file(root,file,SR_READ);sr_identity evidence;OK(sr_stat(h,&evidence));assert(evidence.size==16);OK(sr_close(h));
  assert(unlink(alias)==0);
  OK(sr_tree_begin(other,root,BYTES(tree),2,NULL,0,&gate));
  OK(sr_tree_remove(other,root,BYTES(tree),gate));OK(sr_tree_end(other,root,gate));
  OK(sr_tree_begin(other,root,BYTES(tree),2,NULL,0,&gate));assert(!gate);
  OK(sr_tree_remove(other,root,BYTES(tree),0));

  // Unknown DB-bearing directories cannot be treated as temporary by GC.
  OK(sr_mkdir(root,BYTES("unknown-db-tree")));
  h=open_file(root,"unknown-db-tree/content.part",SR_CREATE_EXCLUSIVE);OK(sr_write(h,header,sizeof(header)));OK(sr_close(h));
  OK(sr_tree_begin(other,root,BYTES("unknown-db-tree"),3,NULL,0,&gate));
  assert(sr_tree_remove(other,root,BYTES("unknown-db-tree"),gate)==EPERM);
  OK(sr_tree_end(other,root,gate));
  assert(sr_tree_begin(other,root,BYTES("unknown-db-tree"),2,NULL,0,&denied)==EPERM);
  OK(sr_unlink(root,BYTES("unknown-db-tree/content.part")));
  char unknown[PATH_MAX];snprintf(unknown,sizeof(unknown),"%s/unknown-db-tree",absolute_root);assert(rmdir(unknown)==0);

  // Explicit private ownership permits an empty child directory, while a
  // nonrecursive removal never expands into recursive cleanup.
  OK(sr_tree_create(other,root,NULL,0,BYTES("private-stage-"),0,relative,sizeof(relative),&length));
  memcpy(tree,relative,(size_t)length);tree[length]=0;
  snprintf(file,sizeof(file),"%s/empty",tree);OK(sr_mkdir(root,BYTES(file)));
  OK(sr_tree_begin(other,root,BYTES(tree),2,NULL,0,&gate));
  assert(sr_tree_remove_empty(other,root,BYTES(tree),gate)==ENOTEMPTY);
  OK(sr_tree_end(other,root,gate));
  OK(sr_tree_begin(other,root,BYTES(file),2,NULL,0,&gate));
  OK(sr_tree_remove_empty(other,root,BYTES(file),gate));OK(sr_tree_end(other,root,gate));
  OK(sr_tree_begin(other,root,BYTES(tree),2,NULL,0,&gate));
  OK(sr_tree_remove_empty(other,root,BYTES(tree),gate));OK(sr_tree_end(other,root,gate));

  // An ATTACH child clones the exact main helper host/sqliteId, never a
  // path-only or arbitrary caller-supplied close claim.
  uint64_t main,attached;
  OK(sr_tree_create(other,root,NULL,0,BYTES("attach-child-"),1,relative,sizeof(relative),&length));
  memcpy(tree,relative,(size_t)length);tree[length]=0;
  snprintf(lock,sizeof(lock),"%s/projection.db.file-storage-connection.lock",tree);
  OK(sr_lease_acquire_tagged(other,root,BYTES("attach-main.db.file-storage-connection.lock"),SR_CONNECTION,0,SR_PENDING,BYTES("0123456789abcdef"),8,&main));
  assert(sr_sqlite_child_acquire(other,root,BYTES(lock),main,&attached)==EPERM);
  OK(sr_lease_tag(other,main,SR_HANDLE,BYTES("0123456789abcdef"),17));
  OK(sr_sqlite_child_acquire(other,root,BYTES(lock),main,&attached));
  coordinator_busy(sr_tree_begin(other,root,BYTES(tree),2,NULL,0,&denied));
  sr_lease *child=find_lease(attached);assert(child && child->role==SR_HANDLE && child->resource==17 && !strcmp(child->host,"0123456789abcdef"));
  OK(sr_lease_release(other,attached));OK(sr_lease_release(other,main));
  OK(sr_unlink(root,BYTES("attach-main.db.file-storage-connection.lock")));
  OK(sr_tree_begin(other,root,BYTES(tree),2,NULL,0,&gate));
  OK(sr_tree_remove(other,root,BYTES(tree),gate));OK(sr_tree_end(other,root,gate));

  // Process-shared activity excludes generic GC even across owners.
  OK(sr_mkdir(root,BYTES("plain-cache")));
  uint64_t activity;OK(sr_private_activity_begin(other,root,BYTES("plain-cache/item"),&activity));
  coordinator_busy(sr_tree_begin(other,root,BYTES("plain-cache"),3,NULL,0,&denied));
  OK(sr_private_activity_end(other,activity));OK(sr_private_activity_end(other,activity));
  OK(sr_tree_begin(other,root,BYTES("plain-cache"),3,NULL,0,&gate));
  coordinator_busy(sr_private_activity_begin(other,root,BYTES("plain-cache/item"),&denied));
  OK(sr_tree_remove(other,root,BYTES("plain-cache"),gate));OK(sr_tree_end(other,root,gate));
  assert(sr_tree_begin(other,root,BYTES("../escape"),3,NULL,0,&denied)==EINVAL);
  assert(sr_tree_begin(other,root,BYTES("."),3,NULL,0,&denied)==EINVAL);
  OK(sr_io_worker_reap(other_worker));OK(sr_owner_creator_exit(other));
  puts("PASS owned tree inode authority / checked FD and SQLite child barriers / cross-owner GC exclusion / unknown SQLite magic+symlink inventory refusal / idempotent cleanup");
}
