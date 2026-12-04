import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:sqflite/sqflite.dart';

import 'p3_cases.dart';

const _channel = MethodChannel('com.fentanest.mysafetyreport/b18_fixture');
const _marker = 'SR_B18_P2_DART_V1';

void _log(String caseId, String event, [Object? value]) =>
    debugPrint('$_marker case=$caseId pid=$pid $event ${jsonEncode(value)}');

Future<Map<String, Object?>> _status() async =>
    (await _channel.invokeMapMethod<String, Object?>('stageTwoStatus'))!;

Future<String?> b18ColdCase() async => (await _status())['coldCase'] as String?;

/// The explicit P0 seed opens CommunityStore, then closes the synthetic
/// original before either restart verdict reads it.
Future<void> seedB18SharedHistory(String path, {String? scopeRoot}) async {
  // Seed a pre-existing legacy file. A newly minted scope-era creation
  // receipt would bind the incarnation and would invalidate the C2 edit.
  final legacy = await openDatabase(path, singleInstance: false);
  await legacy.close();
  final store = await CommunityStore.open(path: path, scopeRoot: scopeRoot);
  try {
    await store.setMeta('db_incarnation', controlV2NewNonce());
  } finally {
    await CommunityStore.closeForTest(store.path);
  }
}

class B18StageTwo extends StatefulWidget {
  const B18StageTwo({super.key, this.coldCase, required this.openStageOne});

  final String? coldCase;
  final Future<void> Function() openStageOne;

  @override
  State<B18StageTwo> createState() => _B18StageTwoState();
}

class _B18StageTwoState extends State<B18StageTwo> {
  final _transport = ControlV2Transport(
    controlV2MethodChannelInvoker(),
    newNonce: controlV2NewNonce,
  );
  final _restart = SharingRestartService();
  String? _caseId;
  String _message = '';
  bool _busy = false;
  bool _seeded = false;
  bool _confirmed = false;
  bool _armed = false;
  bool _ran = false;

  static const _cases = {
    '51-A': '정상 후보 게시',
    '51-B': 'rename 직후 절단',
    '51-C': '기존 대상 보존',
    '54-A': '확인 후 첫 커밋 절단',
    '54-B': '구형 격리 허용',
    '54-C1': '구형 격리 거절',
    '54-C2': '확인 뒤 원본 변경',
    '105-V11': '실제 v11 암호문 손상',
    '105-T2': '정상 공유 격리',
    '105-MOVE': '공유 DB 이동 직후 절단',
    '105-IO': 'keys.json.tmp 실제 쓰기 거절',
    '105-IO-PERSONAL': '쓰기 거절 중 개인 신고 조회',
    '105-PIN': 'pin fsync 직후 절단',
    '105-JOURNAL': '저널 rename 직후 절단',
  };

  @override
  void initState() {
    super.initState();
    final cold = widget.coldCase;
    if (cold != null) {
      _caseId = cold;
      _run(() => _isRecovery ? _recover(resuming: true) : _coldRestart());
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error, stack) {
      _message = '시험 실패\n$error';
      _log(_caseId ?? 'menu', 'failed', error.toString());
      debugPrintStack(stackTrace: stack);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String get _selected => _caseId!;
  bool get _pinCase => _caseId == '105-PIN';
  bool get _journalCase => _caseId == '105-JOURNAL';
  bool get _isRecovery => _selected.startsWith('51-') || _journalCase;
  bool get _needsConsent => _caseId == '54-A' || _caseId == '54-C2' || _pinCase;

  Future<String> _sharedPath() async =>
      p.join(await getDatabasesPath(), communityStoreFileName);

  Future<void> _seed(String caseId) async {
    _caseId = caseId;
    await _channel.invokeMethod<void>('stageTwoPrepare', {'caseId': caseId});
    if (caseId.startsWith('105-')) await seedB18StageThree(caseId);
    if (caseId.startsWith('54-')) {
      // Prepare a genuine personal DB and close it before hashing or intake.
      LocalDbService.currentKakaoId = () async => '910001';
      await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
      await LocalDbService.closeDb();
    }
    if (_needsConsent) {
      await seedB18SharedHistory(await _sharedPath());
      final startup = await TransferIntakeRunner().run();
      _require(
        startup.communityAllowed &&
            startup.restart is RestartStepNone &&
            startup.decision is NotTransferred,
        'P0 intake did not complete normally',
      );
      MainProcessTransferEvidence.record(startup);
    }
    if (b18TransferCases.contains(caseId)) {
      await seedB18SharedHistory(await _sharedPath());
      await b18CheckTransferSeed();
    }
    _seeded = true;
    _message = '시드 준비 완료. 원본 해시를 채취하세요.';
    _log(caseId, 'seeded');
  }

  Future<void> _confirm() async {
    final offer = await _restart.evaluateForSharingSetup();
    _require(
      offer != null,
      'Shared-history offer unavailable: ${_restart.state.value}',
    );
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('합성 공유 이력 새로 시작'),
        content: const Text('다음 기동에서 합성 공유 자료의 격리를 요청합니다.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('새로 시작 확인'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _restart.confirmSharedHistory(offer!, current: () => mounted);
    final record = await _request();
    _require(
      record.state == SharingRestartRequestState.requested &&
          record.sourceRef == offer.sourceRef,
      'Expected the confirmed requested record',
    );
    _confirmed = true;
    _message = 'requested 기록 완료';
    _log(_selected, 'requested', record.sourceRef);
  }

  Future<SharingRestartRecord> _request() async {
    final read = await SharingRestartRequestStore().read();
    if (read is RestartRequestPresent) return read.record;
    throw StateError(
      'Expected a readable restart request, got ${read.runtimeType}',
    );
  }

  Future<void> _arm() async {
    if (_selected == '54-C2') {
      final db = await openDatabase(await _sharedPath(), singleInstance: false);
      try {
        final changed = await db.update(
          'meta',
          {'value': controlV2NewNonce()},
          where: 'key = ?',
          whereArgs: ['db_incarnation'],
        );
        _require(changed == 1, 'Expected exactly one source incarnation');
      } finally {
        await db.close();
      }
      _log(_selected, 'source_identity_changed');
    }
    await _channel.invokeMethod<void>(
      _selected == '105-V11' ? 'stageThreeCorrupt' : 'stageTwoArm',
    );
    _armed = true;
    _message = '재기동 준비 완료. 새 PID 전에 원본을 기록하세요.';
  }

  Future<void> _recover({bool resuming = false}) async {
    _ran = true;
    if (!resuming) await _channel.invokeMethod<void>('stageTwoArm');
    final reply = (await _transport.observeRecovery()).toWire();
    final result = {
      for (final key in [
        'state',
        'phase',
        'origin',
        'reason',
        'recoveryId',
        'candidateEpoch',
      ])
        key: reply[key],
    };
    _log(_selected, 'observe_reply', result);
    if ((_selected == '51-B' || _journalCase) && !resuming) {
      throw StateError('Writer returned to Dart in the armed PID: $result');
    }
    if (_selected == '51-C') {
      _require(
        reply['state'] == 'fault' && reply['reason'] == 'canonical_invalid',
        'Expected preserved target refusal: $result',
      );
    } else {
      _require(
        reply['state'] == 'recovering' &&
            reply['phase'] == 'awaiting_source' &&
            reply['origin'] == 'verified_control_only',
        'Unexpected recovery disposition: $result',
      );
    }
    _message = _journalCase
        ? '원본 자료 확인 대기\n${jsonEncode(result)}'
        : jsonEncode(result);
  }

  Future<void> _coldRestart() async {
    final armedHere = (await _status())['armedHere'] == true;
    final intake = await TransferIntakeRunner().run();
    _log(_selected, 'intake', {
      'decision': intake.decision.runtimeType.toString(),
      'restart': intake.restart.runtimeType.toString(),
      'failure': intake.failure?.toString(),
    });
    _require(
      intake.communityAllowed,
      'Cold-start intake failed: ${intake.failure}',
    );
    if (_selected == '54-C2') {
      final record = await _request();
      _require(
        intake.restart is RestartStepNotApplied &&
            record.state == SharingRestartRequestState.notApplied &&
            record.outcome == SharedHistoryRestartRefusal.sourceChanged.wire,
        'Expected source-changed refusal before any control open',
      );
      _log(_selected, 'restart_refusal', record.outcome);
      _message = record.outcome!;
      return;
    }
    if (_selected == '54-A' || _pinCase) {
      _require(
        armedHere
            ? intake.restart is RestartStepApplied
            : intake.restart is RestartStepNone,
        'Unexpected main-path restart result',
      );
    } else {
      _require(
        intake.restart is RestartStepNone,
        'Legacy seed unexpectedly applied a request',
      );
    }
    final permit = await _channel.invokeMethod<bool>('stageTwoGenesisPermit');
    _log(_selected, 'genesis_permitted', permit);
    if (_selected == '54-C1') {
      _require(permit == false, 'Unexpected legacy genesis permit');
    } else if ((_selected == '54-A' || _pinCase) && armedHere) {
      _require(permit == true, 'The applied restart has no genesis permit');
    }
    try {
      final status = await _transport.status();
      _require(_selected != '54-C1', 'Ineligible legacy seed opened control');
      _require(!armedHere, 'Control writer returned to Dart in the armed PID');
      final epoch = status['ledgerEpoch'];
      _require(epoch is String, 'Control status omitted ledgerEpoch');
      _log(_selected, 'control_opened', epoch);
      _message = 'ledgerEpoch $epoch';
    } on ControlV2NativeError catch (error) {
      if (_selected != '54-C1' || error.code != 'BootstrapRequired') rethrow;
      _log(_selected, 'control_refused', error.code);
      _message = error.code;
    }
  }

  void _require(bool ok, String message) {
    if (!ok) throw StateError(message);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('B18 오프라인 시험')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (_caseId == null) ...[
          OutlinedButton(
            onPressed: _busy ? null : () => _run(widget.openStageOne),
            child: const Text('1차 시험 열기'),
          ),
          for (final entry in _cases.entries)
            OutlinedButton(
              onPressed: _busy ? null : () => _run(() => _seed(entry.key)),
              child: Text('${entry.key} ${entry.value} 준비'),
            ),
        ] else ...[
          Text('$_caseId ${_cases[_caseId]} · PID $pid'),
          if (widget.coldCase == null && _seeded)
            if (_isRecovery)
              FilledButton(
                onPressed: _busy || _ran ? null : () => _run(_recover),
                child: Text(_journalCase ? '실제 저널 쓰기 관측 실행' : '실제 후보 게시 관측 실행'),
              )
            else if (_needsConsent && !_confirmed)
              FilledButton(
                onPressed: _busy ? null : () => _run(_confirm),
                child: const Text('공유 이력 재시작 확인 열기'),
              )
            else
              FilledButton(
                onPressed: _busy || _armed ? null : () => _run(_arm),
                child: Text(switch (_selected) {
                  '54-C2' => '원본 식별 변경 및 재기동 준비',
                  '105-V11' => 'v11 암호문 손상 및 재기동 준비',
                  _ => '재기동 준비',
                }),
              ),
        ],
        if (_busy) const LinearProgressIndicator(),
        SelectableText(_message),
      ],
    ),
  );
}
