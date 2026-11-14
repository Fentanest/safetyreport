// Journaled no-clobber publication bridge (optlink-4.1 Q2, OWNER).
//
// - Entry serialization shape (the Kotlin side reads the same keys).
// - Host/iOS (no owner backend): refusal BEFORE any mutation — the channel
//   is never touched, so a missing plugin can never read as "no journal".
// - Typed refusal mapping (every byte preserved, no fallback happened).
// - Read-only journal inspection: absent is null, broken is corrupt (never
//   absence), all three phases parse.
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    DatabaseStorage.debugNativeBridge = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, null);
  });

  PublishEntry entry() => const PublishEntry(
    op: 'op-1',
    stage: '/d/stage.db',
    target: '/d/target.db',
    expectedHash:
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    epoch: 7,
  );

  test('entry serializes the exact bridge shape', () {
    final args = entry().toArgs();
    expect(args, {
      'op': 'op-1',
      'stage': '/d/stage.db',
      'target': '/d/target.db',
      'expectedHash': 'a' * 64,
      'epoch': 7,
      'strategy': 'link_then_unlink',
      'journal': '/d/target.db.publish-journal',
    });
    // journal 경로는 고정(호출자가 바꿀 수 없다).
    expect(entry().journal, '/d/target.db.publish-journal');
    expect(
      PublishPaths.journalFor('/d/t.db'),
      '/d/t.db.publish-journal',
    );
    final withToken = PublishEntry(
      op: 'op-1',
      stage: '/d/s.db',
      target: '/d/t.db',
      expectedHash: 'b' * 64,
      epoch: 9,
      exchangeToken: 'tok',
    ).toArgs();
    expect(withToken['exchangeToken'], 'tok');

    // programRef는 있을 때만 싣는다(없으면 개인 creator 경로).
    final withoutRef = PublishEntry(
      op: 'op-1',
      stage: '/d/s.db',
      target: '/d/t.db',
      expectedHash: 'b' * 64,
      epoch: 9,
    ).toArgs();
    expect(withoutRef.containsKey('programRef'), isFalse);
    final withRef = PublishEntry(
      op: 'op-1',
      stage: '/d/s.db',
      target: '/d/t.db',
      expectedHash: 'b' * 64,
      epoch: 9,
      programRef: const PublishProgramRef(
        recoveryId: 'r1',
        sourceCheckId: 'c1',
        candidateEpoch: 'e1',
      ),
    ).toArgs();
    expect(withRef['programRef'], {
      'recoveryId': 'r1',
      'sourceCheckId': 'c1',
      'candidateEpoch': 'e1',
    });
  });

  test('without an owner backend the bridge refuses before any channel use', () async {
    // This host has no owner backend (Linux platform, coordinated false).
    var channelTouched = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
          channelTouched = true;
          return null;
        });
    await expectLater(
      DatabaseStorage.publishNoReplace(entry()),
      throwsA(isA<UnsupportedError>()),
    );
    expect(channelTouched, isFalse, reason: 'no mutation, no channel probe');
  });

  test('native refusal maps to a typed value, success completes', () async {
    DatabaseStorage.debugNativeBridge = true;
    final seen = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
          seen.add(call);
          if (call.method == 'dbPublishNoReplace') return 'published';
          throw StateError('unexpected ${call.method}');
        });
    await DatabaseStorage.publishNoReplace(entry());
    expect(seen.single.method, 'dbPublishNoReplace');
    expect((seen.single.arguments as Map)['strategy'], 'link_then_unlink');
    expect((seen.single.arguments as Map)['journal'], endsWith('.publish-journal'));
  });

  test('native PUBLISH_REFUSED becomes PublishRefused with the code', () async {
    DatabaseStorage.debugNativeBridge = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
          throw PlatformException(code: 'PUBLISH_REFUSED', details: 'conflict');
        });
    await expectLater(
      DatabaseStorage.publishNoReplace(entry()),
      throwsA(
        isA<PublishRefused>().having((e) => e.code, 'code', 'conflict'),
      ),
    );
  });

  group('read-only journal inspection', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('pub-journal-');
    });
    tearDown(() async {
      await dir.delete(recursive: true);
    });

    String journalJson(String phase) => jsonEncode({
      'format': 1,
      'op': 'op-9',
      'stage': '${dir.path}/stage.db',
      'target': '${dir.path}/target.db',
      'dev': 11,
      'ino': 22,
      'hash': 'c' * 64,
      'epoch': 3,
      'strategy': 'link_then_unlink',
      'phase': phase,
    });

    test('absent file is null, all phases parse', () async {
      expect(
        await PublicationJournal.read('${dir.path}/none.publish-journal'),
        isNull,
      );
      for (final (name, phase) in [
        ('PLANNED', PublicationPhase.planned),
        ('TARGET_DURABLE', PublicationPhase.targetDurable),
        ('PUBLISHED', PublicationPhase.published),
      ]) {
        final path = '${dir.path}/j-$name.publish-journal';
        await File(path).writeAsString(journalJson(name));
        final record = (await PublicationJournal.read(path))!;
        expect(record.phase, phase);
        expect(record.op, 'op-9');
        expect(record.dev, 11);
        expect(record.ino, 22);
      }
    });

    test('broken journal is corrupt, never absent', () async {
      final bad = <String>[
        '{broken',
        '',
        '[]',
        jsonEncode({'format': 1}),
        jsonEncode({
          'format': 1,
          'op': 'o',
          'stage': 's',
          'target': 't',
          'dev': 1,
          'ino': 2,
          'hash': 'h',
          'epoch': 3,
          'strategy': 'link_then_unlink',
          'phase': 'PLANNED',
          // format1에 programRef 키가 있으면 형식 위반이다.
          'programRef': null,
        }),
        journalJson('BOGUS'),
        journalJson('PLANNED').replaceFirst('"op"', '"extra","op"'),
      ];
      for (var i = 0; i < bad.length; i++) {
        final path = '${dir.path}/bad-$i.publish-journal';
        await File(path).writeAsString(bad[i]);
        await expectLater(
          PublicationJournal.read(path),
          throwsA(isA<PublicationJournalCorrupt>()),
          reason: 'case $i must fail closed, not read as absent',
        );
      }
    });

    test('format2 programRef를 읽고 검증한다', () async {
      Map<String, Object?> journalV2(Map<String, Object?>? ref) => {
        'format': 2,
        'op': 'op-9',
        'stage': '${dir.path}/stage.db',
        'target': '${dir.path}/target.db',
        'dev': 11,
        'ino': 22,
        'hash': 'c' * 64,
        'epoch': 3,
        'strategy': 'link_then_unlink',
        'phase': 'PLANNED',
        'programRef': ref,
      };
      final good = '${dir.path}/good-v2.publish-journal';
      await File(good).writeAsString(
        jsonEncode(
          journalV2({
            'recoveryId': 'r1',
            'sourceCheckId': 'c1',
            'candidateEpoch': 'e1',
          }),
        ),
      );
      final record = (await PublicationJournal.read(good))!;
      expect(record.programRef, {
        'recoveryId': 'r1',
        'sourceCheckId': 'c1',
        'candidateEpoch': 'e1',
      });
      // 개인 format2(null ref)는 유효하다.
      final personal = '${dir.path}/personal-v2.publish-journal';
      await File(personal).writeAsString(jsonEncode(journalV2(null)));
      final personalRecord = (await PublicationJournal.read(personal))!;
      expect(personalRecord.programRef, isNull);
      // 빈 필드의 ref·키 누락은 거절이다.
      for (final bad in [
        journalV2({'recoveryId': '', 'sourceCheckId': 'c1', 'candidateEpoch': 'e1'}),
        Map.of(journalV2({'recoveryId': 'r1', 'sourceCheckId': 'c1', 'candidateEpoch': 'e1'}))
          ..remove('programRef'),
      ]) {
        final path = '${dir.path}/bad-v2-${bad.hashCode}.publish-journal';
        await File(path).writeAsString(jsonEncode(bad));
        await expectLater(
          PublicationJournal.read(path),
          throwsA(isA<PublicationJournalCorrupt>()),
        );
      }
    });
  });
}
