/// Exact persisted product task names. Normal upload, notifications and daily
/// official login checks keep their existing dispatch and retry behavior.
bool isRetiredCommunityWork(String task) => const {
  'community-campaign-wake',
  'campaign-control-recovery-v2',
  'campaign-control-drain-v2',
}.contains(task);
