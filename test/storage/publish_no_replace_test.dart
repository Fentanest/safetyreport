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
          'format': 2,
          'op': 'o',
          'stage': 's',
          'target': 't',
          'dev': 1,
          'ino': 2,
          'hash': 'h',
          'epoch': 3,
          'strategy': 'link_then_unlink',
          'phase': 'PLANNED',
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
  });
}
