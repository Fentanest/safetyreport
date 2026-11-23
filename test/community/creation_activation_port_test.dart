import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart'
    show ControlV2ProtocolError;
import 'package:safetyreport/community/campaign/control/creation_activation.dart'
    as control;
import 'package:safetyreport/community/creation_activation_port.dart';
import 'package:safetyreport/community/creation_scope.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/control_v2_test_native.dart';

const _op = '00000000-0000-4000-8000-000000000001';
const _db = '00000000-0000-4000-8000-000000000002';

// A binding is built only from an original native status observation (CONTROL
// NeverBoundLedgerBinding.fromNativeStatus validates observationReply), so the
// fixture takes a real contract-valid status from the test native.
late Map<String, Object?> _neverBoundStatus;
late Map<String, Object?> _boundStatus;

Future<Map<String, Object?>> _status({required bool bound}) async {
  final native = ControlV2TestNative();
  if (!bound) native.boundDbUuid = null;
  return (await native.invoke('status', {'protocol': 2}))!
      .cast<String, Object?>();
}

NeverBoundLedgerBinding _binding({String? op, String? epoch}) =>
    NeverBoundLedgerBinding.fromNativeStatus(
      epoch == null
          ? _neverBoundStatus
          : {..._neverBoundStatus, 'ledgerEpoch': epoch},
      creationOperationId: op ?? _op,
      dbUuid: _db,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  late Directory scopeRoot;

  setUpAll(() async {
    _neverBoundStatus = await _status(bound: false);
    _boundStatus = await _status(bound: true);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_activation_');
    await databaseFactory.setDatabasesPath(dir.path);
    // 시험 전용 명시 루트: 자기 임시 폴더를 만들고(tearDown에서 지움)
    // 매 호출에 명시 인자로 넘긴다(전역 가변 정적 없음).
    scopeRoot = await Directory('${dir.path}/iso-scope').create();
  });

  tearDownAll(() async {
    await dir.delete(recursive: true);
  });

  Future<String> freshTarget(String name) async {
    // 시험 전용 격리 루트: record root가 이 시험의 임시 dir 아래에만 생긴다
    // (머신 공유 경로를 건드리지 않는다 — 병렬 실행 안전).
    final path = '${dir.path}/iso/databases/$name.db';
    await Directory(path).parent.create(recursive: true);
    final f = File(path);
    if (await f.exists()) await f.delete();
    return path;
  }

  Future<void> seedDb(String path, {String phase = 'PREPARED'}) async {
    final db = await openDatabase(path, singleInstance: false);
    try {
      await db.execute(
        'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
      await db.insert('meta', {'key': 'local_dataset_id', 'value': _db});
      await db.insert('meta', {
        'key': 'creation_receipt',
        'value': jsonEncode({
          'v': 2,
          'creator': 't',
          'operation': 'o',
          'created_at': '2026-11-16T00:00:00.000Z',
          'creationOperationId': _op,
          'installationId': null,
          'dbUuid': _db,
          'logicalStore': path,
          'phase': phase,
          'revision': 1,
          'activation': null,
        }),
      });
    } finally {
      await db.close();
    }
  }

  /// 별도 프로세스의 flock 시도 (검수자 재현 방식). 잠금이 잡혀 있으면 BLOCKED.
  Future<String> tryExternalLock(String path) async {
    const script = 'import fcntl,sys\n'
        'f=open(sys.argv[1],"a")\n'
        'try:\n'
        ' fcntl.lockf(f,fcntl.LOCK_EX|fcntl.LOCK_NB)\n'
        ' print("ACQUIRED")\n'
        'except OSError:\n'
        ' print("BLOCKED")\n';
    final result = await Process.run('python3', ['-c', script, path]);
    return (result.stdout as String).trim();
  }

  Future<int> recordRevision(String path) async {
    final canonical = await CreationScopeRecord.canonicalize(path);
    final file = await CreationScopeRecord.fileFor(
      canonical,
      scopeRoot: scopeRoot.path,
    );
    return CreationScopeRecord.decode(await file.readAsString())!['revision']
        as int;
  }

  Future<void> writeScopeRecord(String path, {bool published = false}) async {
    final canonical = await CreationScopeRecord.canonicalize(path);
    final file = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot.path);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      CreationScopeRecord.encode(
        creationOperationId: _op,
        logicalStore: canonical,
        stage: '$canonical.publish-stage',
        dbUuid: _db,
        creator: 't',
        operation: 'o',
        phase: published ? 'PUBLISHED' : 'PREPARED',
      ),
      flush: true,
    );
  }

  test('acquire는 없는 record를 거절한다', () async {
    final path = await freshTarget('absent');
    await expectLater(
      FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
        logicalStore: path,
        controlBootstrap: 'bootstrap-1',
      ),
      throwsA(
        isA<CreationActivationRefused>().having(
          (e) => e.reason,
          'reason',
          'creation_absent',
        ),
      ),
    );
  });

  test('observe는 PREPARED를 보고한다', () async {
    final path = await freshTarget('prepared');
    await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    final guard = await FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
      logicalStore: path,
      controlBootstrap: 'bootstrap-1',
    );
    try {
      final seen = await guard.observe();
      expect(seen.phase, CreationRecordPhase.prepared);
      expect(seen.sqlPhase, CreationSqlPhase.beforeActivated);
      expect(seen.binding, isNull);
      expect(seen.creationOperationId, isNotEmpty);
    } finally {
      await guard.release();
    }
  });

  test('pinActivating은 PUBLISHED 전에는 거절한다', () async {
    final path = await freshTarget('notpub');
    await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    final guard = await FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
      logicalStore: path,
      controlBootstrap: 'bootstrap-1',
    );
    try {
      await expectLater(
        guard.pinActivating(_binding()),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'creation_not_published',
          ),
        ),
      );
    } finally {
      await guard.release();
    }
  });

  test('전체 전이: pin→SQL→외부→ACTIVATED', () async {
    final path = await freshTarget('full');
    await seedDb(path);
    await writeScopeRecord(path);
    final guard = await FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
      logicalStore: path,
      controlBootstrap: 'bootstrap-1',
    );
    try {
      var seen = await guard.observe();
      expect(seen.phase, CreationRecordPhase.prepared);
      // 이 시험은 PUBLISHED 슬롯을 직접 둔다(발행 절단은 별도 시험).
      await writeScopeRecord(path, published: true);
      seen = await guard.observe();
      expect(seen.phase, CreationRecordPhase.published);
      seen = await guard.pinActivating(_binding());
      expect(seen.phase, CreationRecordPhase.activating);
      expect(seen.binding, _binding());
      // 단조 revision (계약 §3 ¶104): ACTIVATING 전이도 1씩 오른다.
      expect(await recordRevision(path), 2);
      seen = await guard.commitSqlActivated();
      expect(seen.sqlPhase, CreationSqlPhase.activated);
      // SQL이 먼저여도 다시 부르면 같은 값이 확인된다(멱등).
      seen = await guard.commitSqlActivated();
      expect(seen.sqlPhase, CreationSqlPhase.activated);
      seen = await guard.persistExternalActivated();
      expect(seen.phase, CreationRecordPhase.activated);
      expect(seen.binding, _binding());
      expect(seen.sqlPhase, CreationSqlPhase.activated);
      expect(await recordRevision(path), 3);
    } finally {
      await guard.release();
      await guard.release();
    }
  });

  test('다른 binding의 pin은 거절한다', () async {
    final path = await freshTarget('otherbind');
    await seedDb(path);
    await writeScopeRecord(path, published: true);
    final guard = await FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
      logicalStore: path,
      controlBootstrap: 'bootstrap-1',
    );
    try {
      final other = _binding(op: '00000000-0000-4000-8000-000000000099');
      await expectLater(
        guard.pinActivating(other),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'creation_operation_changed',
          ),
        ),
      );
    } finally {
      await guard.release();
    }
  });

  test('SQL 미완료 persist는 거절한다', () async {
    final path = await freshTarget('nopersist');
    await seedDb(path);
    await writeScopeRecord(path, published: true);
    final guard = await FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
      logicalStore: path,
      controlBootstrap: 'bootstrap-1',
    );
    try {
      await guard.pinActivating(_binding());
      await expectLater(
        guard.persistExternalActivated(),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'activation_order_unknown',
          ),
        ),
      );
    } finally {
      await guard.release();
    }
  });

  test('guard는 별도 프로세스의 잠금을 막는다', () async {
    // P1-1 fail-first: acquire 뒤에도 별도 프로세스가 record 잠금을 잡을 수
    // 있으면 exclusion이 없다. 오늘은 ACQUIRED(푼 것과 같음)로 실패한다.
    final path = await freshTarget('lockheld');
    await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    final guard = await FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
      logicalStore: path,
      controlBootstrap: 'bootstrap-1',
    );
    final canonical = await CreationScopeRecord.canonicalize(path);
    final recordFile = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot.path);
    final lockFile = creationScopeLockFile(recordFile);
    try {
      expect(await tryExternalLock(lockFile.path), 'BLOCKED');
    } finally {
      await guard.release();
    }
    expect(await tryExternalLock(lockFile.path), 'ACQUIRED');
  });

  test('잠금 파일이 사라지면 다음 작업에서 typed 실패한다', () async {
    // P3: acquire 뒤 lock 파일을 지우면(다른 프로세스가 새 잠금을 조용히
    // 잡을 수 있는 상태) 다음 observe가 creation_lock_changed로 거절한다.
    final path = await freshTarget('lockgone');
    await CreationScope.ensureForOpen(path, scopeRoot: scopeRoot.path);
    final guard = await FileCreationActivationPort(scopeRoot: scopeRoot.path).acquire(
      logicalStore: path,
      controlBootstrap: 'bootstrap-1',
    );
    final canonical = await CreationScopeRecord.canonicalize(path);
    final recordFile = await CreationScopeRecord.fileFor(canonical, scopeRoot: scopeRoot.path);
    final lockFile = creationScopeLockFile(recordFile);
    try {
      expect(await lockFile.exists(), isTrue);
      await lockFile.delete();
      await expectLater(
        guard.observe(),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            'creation_lock_changed',
          ),
        ),
      );
    } finally {
      await guard.release();
    }
  });

  test('fromNativeStatus 검증', () {
    // A bound ledger is not never-bound: no first-activation binding.
    expect(
      () => NeverBoundLedgerBinding.fromNativeStatus(
        _boundStatus,
        creationOperationId: _op,
        dbUuid: _db,
      ),
      throwsA(
        isA<CreationActivationRefused>().having(
          (e) => e.reason,
          'reason',
          'native_already_bound',
        ),
      ),
    );
    // A creation operation id that is not a contract UUID never yields a
    // binding (one declaration set: CONTROL validates against the contract).
    expect(
      () => NeverBoundLedgerBinding.fromNativeStatus(
        _neverBoundStatus,
        creationOperationId: 'not-a-uuid',
        dbUuid: _db,
      ),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    // A partial observation is not a native status.
    expect(
      () => NeverBoundLedgerBinding.fromNativeStatus(
        {'ledgerEpoch': _neverBoundStatus['ledgerEpoch']},
        creationOperationId: _op,
        dbUuid: _db,
      ),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    expect(_binding(), _binding());
    expect(
      _binding(),
      isNot(_binding(epoch: '99999999-9999-4999-8999-999999999999')),
    );
  });



  // One declaration set (CONTROL creation_activation.dart): the OWNER file
  // implements those types, so its port is what activateThenFirstBind takes.
  test('the OWNER file port implements the CONTROL port types', () {
    final port = FileCreationActivationPort(scopeRoot: scopeRoot.path);
    expect(port, isA<control.CreationActivationPort>());
    expect(
      identical(CreationActivationRefused, control.CreationActivationRefused),
      isTrue,
    );
    expect(
      identical(NeverBoundLedgerBinding, control.NeverBoundLedgerBinding),
      isTrue,
    );
  });
}
