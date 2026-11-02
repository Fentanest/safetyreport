part of 'sync_operation_admission.dart';

class AccountChangeFailure implements Exception {
  const AccountChangeFailure(this.reason);
  final String reason;
  @override
  String toString() => '계정 변경 중 작업 상태가 바뀌었습니다. 다시 로그인해 주세요.';
}

/// Account changes cannot inherit a sync zone or silently accept an inactive
/// context. All storage/network scope refreshes happen outside community txs.
class AccountChangeGuard {
  AccountChangeGuard._(this._owner, this._refreshScope, this._checkMemory);
  final _SyncOwner _owner;
  final Future<void> Function() _refreshScope;
  final void Function() _checkMemory;
  final operationId = newUuidV4();
  CommunityStore get store => _owner.store!;
  String get receiptKey => 'official_account_change_receipt:$operationId';
  String get leaseToken => _owner.leaseId;
  String get generation => _owner.generation;
  String get datasetId => _dataset;
  Map<String, Object?>? get contextSnapshot =>
      _context == null ? null : Map.unmodifiable(_context!);
  bool _writing = false;
  bool _entering = false;
  @visibleForTesting
  bool get insideWriteForTest => _writing;
  bool _ended = false;
  Map<String, Object?>? _context;
  late String _dataset;
  String? _receipt;
  Map<String, Object?>? _nextContext;
  late String _nextDataset;
  String? _nextReceipt;
  final _memoryChecks = <void Function()>[];
  static final _zoneKey = Object();
  static AccountChangeGuard? get current =>
      Zone.current[_zoneKey] as AccountChangeGuard?;

  /// Inject an acknowledgement failure after a real community commit in tests.
  @visibleForTesting
  static Future<void> Function(String step, AccountChangeGuard guard)?
  afterFenceForTest;

  void addMemoryCheck(void Function() check) => _memoryChecks.add(check);

  Never _fail(String reason) {
    _owner.lost = true;
    throw AccountChangeFailure(reason);
  }

  void _memory() {
    if (_ended || _owner.lost) _fail('ownership_lost');
    try {
      _checkMemory();
      for (final check in _memoryChecks) {
        check();
      }
    } catch (_) {
      _fail('scope_changed');
    }
  }

  Future<void> check({Transaction? communityTx}) async {
    if (communityTx != null && !identical(communityTx.database, store.db)) {
      throw ArgumentError('account guard requires its community executor');
    }
    _memory();
    if (communityTx == null) {
      if (_writing) throw StateError('account guard reentry');
      try {
        await _refreshScope();
      } catch (_) {
        _fail('scope_changed');
      }
      _memory();
    }
    final executor = communityTx ?? store.db;
    final leases = await executor.query(
      'leases',
      where: 'name=? AND owner=? AND until>?',
      whereArgs: ['personal_sync', leaseToken, isoUtc(DateTime.now())],
    );
    if (leases.length != 1 || _owner.lost) _fail('ownership_lost');
    if ((await store.meta('work_generation', executor) ?? '0') !=
        _owner.generation) {
      _fail('generation_changed');
    }
    if ((await store.meta('community_auth_generation', executor) ?? '0') !=
        _owner.authGeneration) {
      _fail('auth_generation_changed');
    }
    if (await store.meta('community_auth_transition_pending', executor) !=
        null) {
      _fail('auth_transition_pending');
    }
    final rows = await executor.query('context', where: 'id=1');
    final context = rows.isEmpty ? null : rows.single;
    final expected = _writing ? _nextContext : _context;
    if (!mapEquals(context, expected)) _fail('context_changed');
    final dataset = await store.meta('local_dataset_id', executor) ?? '';
    if (dataset != (_writing ? _nextDataset : _dataset)) {
      _fail('dataset_changed');
    }
    final receipt = _writing ? _nextReceipt : _receipt;
    if (receipt != null && await store.meta(receiptKey, executor) != receipt) {
      _fail('receipt_changed');
    }
    _memory();
  }

  Future<T> write<T>(
    String step,
    Future<T> Function(Transaction communityTx) body,
  ) async {
    if (_writing || _entering) {
      throw StateError('account guard reentry');
    }
    _entering = true;
    try {
      await check(); // Includes secure storage reads, outside SQLite transaction.
    } catch (_) {
      _entering = false;
      rethrow;
    }
    _nextContext = _context;
    _nextDataset = _dataset;
    _nextReceipt = _receipt;
    _writing = true;
    try {
      final result = await store.transaction((tx) async {
        await check(communityTx: tx);
        final value = await body(tx);
        await check(communityTx: tx);
        return value;
      });
      _context = _nextContext;
      _dataset = _nextDataset;
      _receipt = _nextReceipt;
      await afterFenceForTest?.call(step, this);
      return result;
    } catch (_) {
      _owner.lost = true; // No reuse after a commit acknowledgement ambiguity.
      rethrow;
    } finally {
      _writing = false;
      _entering = false;
    }
  }

  void _executor(Transaction tx) {
    if (!_writing || !identical(tx.database, store.db)) {
      throw StateError('transition requires the owned community transaction');
    }
  }

  Future<void> _effect(
    Transaction tx,
    String effect,
    Map<String, Object?>? before,
    String beforeDataset,
  ) async {
    final rows = await tx.query('context', where: 'id=1');
    _nextContext = rows.isEmpty ? null : Map.of(rows.single);
    _nextDataset = await store.meta('local_dataset_id', tx) ?? '';
    final previous = _nextReceipt;
    final effects = previous == null
        ? <Object?>[]
        : List<Object?>.from(jsonDecode(previous)['effects'] as List);
    effects.add({
      'effect': effect,
      'before': before,
      'after': _nextContext,
      'before_dataset': beforeDataset,
      'after_dataset': _nextDataset,
    });
    _nextReceipt = jsonEncode({
      'v': 1,
      'operation_id': operationId,
      'owner': leaseToken,
      'generation': _owner.generation,
      'effects': effects,
    });
    await store.setMeta(receiptKey, _nextReceipt!, tx);
  }

  Future<void> deactivate(Transaction tx) async {
    _executor(tx);
    await check(communityTx: tx);
    final before = _nextContext;
    final dataset = _nextDataset;
    await store.deactivateContext('official_account_change', executor: tx);
    await _effect(tx, 'deactivated', before, dataset);
  }

  Future<String> rotate(Transaction tx, String newDatasetId) async {
    _executor(tx);
    await check(communityTx: tx);
    final before = _nextContext;
    final dataset = _nextDataset;
    await store.rotateDataset(
      'official_account_change',
      newDatasetId: newDatasetId,
      executor: tx,
    );
    await _effect(tx, 'dataset_rotated', before, dataset);
    return _nextDataset;
  }

  Future<void> connectionCleared(Transaction tx) async {
    _executor(tx);
    await check(communityTx: tx);
    await _effect(tx, 'connection_cleared', _nextContext, _nextDataset);
  }
}
