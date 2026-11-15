import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/check_file_write_boundary.dart';

void main() {
  test(
    'product file writes stay in the module or exact staged call sites',
    () async {
      final entries =
          (jsonDecode(
                    File(
                      'tool/file_storage/temporary_writers.json',
                    ).readAsStringSync(),
                  )
                  as List)
              .cast<Map<String, dynamic>>();
      expect(entries, isEmpty, reason: 'C5 consumes all staged exceptions');
      final uses = await collectFileWrites(Directory.current.path);
      expect(checkAllowList(uses, entries), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'new writes, duplicate allowed calls and stale exceptions fail closed',
    () {
      final use = FileWriteUse(
        'lib/example.dart',
        'Example.save',
        'writeAsBytes',
        'file.writeAsBytes(bytes)',
        1,
      );
      expect(checkAllowList([use], []), isNotEmpty);
      final entry = {
        ...use.toJson(),
        'count': 1,
        'stage': 'B',
        'reason': 'Migrate private fixture in B',
      };
      expect(checkAllowList([use], [entry]), isEmpty);
      expect(checkAllowList([use, use], [entry]), isNotEmpty);
      expect(checkAllowList([], [entry]), isNotEmpty);
      expect(
        checkAllowList(
          [use],
          [
            {...entry, 'path': 'lib/**'},
          ],
        ),
        isNotEmpty,
      );
      expect(
        checkAllowList(
          [use],
          [
            {...entry, 'stage': 'A'},
          ],
        ),
        isNotEmpty,
      );
    },
  );

  test(
    'resolved AST catches aliases, cascades, tear-offs and dynamic writes',
    () async {
      final dir = await Directory('test').createTemp('file_write_mutants_');
      addTearDown(() => dir.delete(recursive: true));
      final fixture = File('${dir.path}/mutant.dart');
      await fixture.writeAsString('''
import 'dart:io' as io;
Future<void> mutate(List<int> bytes) async {
  final file = io.File('/tmp/not-executed');
  await file.writeAsBytes(bytes);
  final write = file.writeAsBytes;
  await write(bytes);
  file..writeAsString('bad')..rename('/tmp/also-not-executed');
  dynamic alias = file;
  await alias.writeAsBytes(bytes);
}
Future<void> reader() async {
  await io.File('/tmp/not-executed').readAsBytes();
  final socket = await io.HttpClient().postUrl(Uri.parse('https://example.invalid'));
  socket.write('network request');
}
''');
      final uses = await collectFileWrites(
        Directory.current.path,
        dartPaths: [fixture.absolute.path],
      );
      expect(uses.where((u) => u.operation == 'writeAsBytes'), hasLength(3));
      expect(
        uses.map((u) => u.operation),
        containsAll(['writeAsString', 'rename']),
      );
      expect(uses.any((u) => u.symbol.endsWith('reader')), isFalse);
      expect(checkAllowList(uses, []), hasLength(5));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
  test('native IO aliases and method references cannot evade the boundary', () {
    final uses = nativeFileWriteUses("""
import java.io.FileOutputStream as Out
object NewWriter {
  fun save(file: File) {
    val output = Out(file)
    val writer = File::writeText
    file.writeBytes(byteArrayOf(1))
    // file.writeText("comment")
    val label = "file.writeText(string)"
  }
}
""", 'android/app/src/main/kotlin/NewWriter.kt');
    expect(
      uses.map((u) => u.operation),
      containsAll([
        'import:FileOutputStream',
        'reference:writeText',
        'writeBytes',
      ]),
    );
    expect(uses, hasLength(3));
    expect(checkAllowList(uses, []), hasLength(3));
  });
  test(
    'native NIO deletion and creation helpers cannot bypass the boundary',
    () {
      final uses = nativeFileWriteUses("""
fun mutate(path: java.nio.file.Path) {
  Files.deleteIfExists(path)
  java.nio.file.Files.createFile(path)
  Files.createDirectory(path)
  Files.createDirectories(path)
  Files.copy(source, path)
  Files.writeString(path, text)
  val remove = Files::deleteIfExists
}
""", 'NewNioWriter.kt');
      expect(checkAllowList(uses, []), hasLength(7));
      expect(uses.every((u) => u.isMutation), isTrue);
    },
  );
  test('Kotlin path mutation aliases and references are guarded', () {
    final uses = nativeFileWriteUses("""
import kotlin.io.path.deleteIfExists as remove
import kotlin.io.path.createDirectories as make
fun alias(path: Path) {
  remove(path)
  make(path)
  val removeReference = Path::deleteIfExists
  path.deleteExisting()
}
""", 'NewPathWriter.kt');
    expect(checkAllowList(uses, []), hasLength(4));
  });
  test('copyRecursively (call, import alias, reference) is a native file mutation', () {
    // Gap reported by the Kotlin file-boundary review (present since 9a1b6b24): a recursive tree copy writes
    // files outside app_file_storage just like copyTo.
    final uses = nativeFileWriteUses("""
import kotlin.io.copyRecursively as cloneTree
fun copy(from: File, to: File) {
  from.copyRecursively(to, overwrite = true)
  cloneTree(from, to)
  val reference = File::copyRecursively
}
""", 'TreeCopy.kt');
    // The call, the aliased import (reported at the import line, as for other aliases) and the reference.
    expect(uses.map((u) => u.operation).toSet(), {
      'copyRecursively',
      'import:copyRecursively',
      'reference:copyRecursively',
    });
    expect(uses.every((u) => u.isMutation), isTrue);
    expect(checkAllowList(uses, []), hasLength(3));
  });
  test('native argument-taking filesystem deletes remain mutations', () {
    final uses = nativeFileWriteUses("""
fun remove(path: java.nio.file.Path) {
  java.nio.file.Files.delete(path)
  Files.delete(path)
  path.delete(true)
  unknown.delete("anything")
}
""", 'Native.kt');
    expect(uses.where((u) => u.operation == 'delete'), hasLength(4));
    expect(uses.every((u) => u.isMutation), isTrue);
    expect(checkAllowList(uses, []), hasLength(4));
  });
  test(
    'native SQL rows and byte-array buffers are not file writes, while File IO still fails',
    () {
      final uses = nativeFileWriteUses("""
fun read(db: android.database.sqlite.SQLiteDatabase) {
  val body = java.io.ByteArrayOutputStream()
  body.write(buffer, 0, n)
  db.delete("table", null, null)
  file.delete()
  java.io.FileOutputStream(file).write(buffer)
}
""", 'Native.kt');
      expect(uses.where((u) => !u.isMutation), hasLength(2));
      expect(checkAllowList(uses, []), hasLength(3));
    },
  );
  test('C5 removes arbitrary legacy directory creator', () {
    final source = File(
      'packages/app_file_storage/lib/src/public_files.dart',
    ).readAsStringSync();
    expect(source, isNot(contains('legacyPublicDirectory')));
    expect(source, contains('ensureExportsDirectory()'));
  });
  test(
    'CampaignLedger deletes are all typed SQL row deletes, shadowed receivers stay guarded',
    () {
      const path =
          'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignLedger.kt';
      final uses = nativeFileWriteUses(File(path).readAsStringSync(), path);
      final deletes = uses.where((u) => u.operation == 'delete').toList();
      // Exact current sites: the reset loop over SQL tables and the generic
      // v2Delete(table,id) row delete (control v2 path 11e34072). The Kotlin
      // ledger lane removed the delivery, intent and two unit_retry deletes
      // together with the retired campaign products (integration 9f2ccb9a).
      // Every one is db.delete(...) on a SQL table; a new site must be
      // reviewed here, never a file delete.
      expect(deletes, hasLength(2));
      for (final use in deletes) {
        expect(use.code, contains('db.delete('), reason: 'line ${use.line}');
      }
      expect(uses.every((u) => !u.isMutation), isTrue);
      final mutants = nativeFileWriteUses("""
import android.database.sqlite.SQLiteDatabase
class CampaignLedger(internal val db: SQLiteDatabase) {
  fun bad(db: File) { db.delete() }
  fun another() { val db = File(path)
    db.delete()
    Files.delete(path)
    Files.deleteIfExists(path)
  }
}
""", path);
      expect(mutants.every((u) => u.isMutation), isTrue);
      expect(checkAllowList(mutants, []), hasLength(4));
    },
  );
  test(
    'Context adapter declarations are not writes, their bodies remain scanned',
    () {
      final uses = nativeFileWriteUses("""
class Adapter : ContextWrapper(base) {
  override fun openFileOutput(name: String, mode: Int) = ContextFileStorage.openPlatformOutput(baseContext, ownFile(name), false)
  fun another() { context.openFileOutput(name, mode) }
}
""", 'Adapter.kt');
      expect(uses, hasLength(1));
      expect(checkAllowList(uses, []), hasLength(1));
    },
  );
}
