import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:path/path.dart' as p;
import 'database_files.dart';

/// Dart reference ledger port of the C1 v1 manifest. Owner policy stays with the
/// caller; no fresh SQLite open until this returns after verified archive.
class DatabaseQuarantine {
  static const _suffixes = ['', '-wal', '-shm', '-journal'];
  static String _uuid() {
    final r = Random.secure(), b = List.generate(16, (_) => 0);
    for (var i = 0; i < 16; i++) {
      b[i] = r.nextInt(256);
    }
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    final s = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return '${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-${s.substring(16, 20)}-${s.substring(20)}';
  }

  static Future<void> _proof(Future<bool> Function() owner) async {
    if (!await owner()) throw StateError('ledger_owner_unknown');
  }

  static Future<void> _normal(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound) {
      throw StateError('quarantine_path');
    }
  }

  static Future<Map<String, dynamic>> _parse(
    String database,
    File base,
    File candidate,
  ) async {
    await _normal(candidate);
    final data =
        (jsonDecode(utf8.decode(await DatabaseFiles.readBytes(candidate)))
                as Map)
            .cast<String, dynamic>();
    final op = data['operation_id'];
    if (data.keys.toSet().difference({
          'format_version',
          'operation_id',
          'database',
          'phase',
          'files',
        }).isNotEmpty ||
        data.length != 5 ||
        data['format_version'] != 1 ||
        data['database'] != database ||
        op is! String ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
        ).hasMatch(op) ||
        base.path != '$database.quarantine-$op.manifest.json' ||
        !{'prepared', 'moving', 'complete'}.contains(data['phase'])) {
      throw StateError('quarantine_manifest');
    }
    final entries = (data['files'] as List).cast<Map>();
    if (entries.length != 4) throw StateError('quarantine_manifest');
    for (var i = 0; i < 4; i++) {
      final e = entries[i], dest = e['destination'];
      if (e.length != 6 ||
          e.keys.toSet().difference({
            'suffix',
            'was_present',
            'destination',
            'size',
            'sha256',
            'moved',
          }).isNotEmpty ||
          e['suffix'] != _suffixes[i] ||
          e['was_present'] is! bool ||
          e['moved'] is! bool ||
          dest is! String ||
          p.dirname(dest) != p.dirname(database) ||
          !RegExp(
            '^${RegExp.escape(p.basename(database) + _suffixes[i])}(?:\\.lost\\.[0-9]+|\\.corrupt\\.[0-9a-f-]{36})\$',
          ).hasMatch(p.basename(dest))) {
        throw StateError('quarantine_manifest');
      }
      if (e['was_present'] == true) {
        if (e['size'] is! int ||
            (e['size'] as int) < 0 ||
            e['sha256'] is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(e['sha256'] as String)) {
          throw StateError('quarantine_manifest');
        }
      } else if (e['size'] != null ||
          e['sha256'] != null ||
          e['moved'] != false) {
        throw StateError('quarantine_manifest');
      }
      if (data['phase'] == 'complete' &&
          e['was_present'] == true &&
          e['moved'] != true) {
        throw StateError('quarantine_manifest');
      }
      await _normal(File(dest));
    }
    return data;
  }

  static Future<void> _matches(File file, Map e) async {
    await _normal(file);
    if (!await file.exists() ||
        await file.length() != e['size'] ||
        await DatabaseFiles.hash(file) != e['sha256']) {
      throw StateError('quarantine_evidence_changed');
    }
  }

  static Future<void> _write(File base, Map<String, dynamic> data) async {
    // C1 manifest uses .new, while exchange v1 independently keeps .tmp.
    final fresh = File('${base.path}.new');
    await DatabaseFiles.writeBytes(fresh, utf8.encode(jsonEncode(data)));
    await DatabaseFiles.rename(fresh, base);
  }

  static Future<void> beforeOpen(
    String path, {
    required Future<bool> Function() owner,
    bool recover = true,
  }) async {
    await _proof(owner);
    final database = File(path).absolute.path;
    final directory = File(database).parent;
    if (!await directory.exists()) return;
    final files = await directory
        .list(followLinks: false)
        .where(
          (f) => p
              .basename(f.path)
              .startsWith('${p.basename(database)}.quarantine-'),
        )
        .toList();
    final groups = <String, Set<String>>{};
    final pattern = RegExp(
      '^${RegExp.escape(p.basename(database))}\\.quarantine-([0-9a-f-]{36})\\.manifest\\.json(\\.new|\\.bak|\\.complete)?\$',
    );
    for (final f in files) {
      final m = pattern.firstMatch(p.basename(f.path));
      if (m == null) throw StateError('quarantine_manifest');
      groups
          .putIfAbsent(
            p.join(
              directory.path,
              '${p.basename(database)}.quarantine-${m[1]}.manifest.json',
            ),
            () => {},
          )
          .add(m[2] ?? '');
    }
    final work =
        <({File base, Map<String, dynamic> data, Set<String> sides})>[];
    // Validate every operation before altering any metadata.
    for (final entry in groups.entries) {
      final base = File(entry.key), sides = entry.value;
      if (sides.contains('.complete') && sides.length != 1) {
        throw StateError('quarantine_manifest');
      }
      final selected = File(
        base.path +
            (sides.contains('.complete')
                ? '.complete'
                : sides.contains('.bak')
                ? '.bak'
                : sides.contains('')
                ? ''
                : '.new'),
      );
      final data = await _parse(database, base, selected);
      final archive = sides.contains('.complete'),
          newOnly = !sides.contains('') && !sides.contains('.bak') && !archive;
      if (newOnly &&
          (data['phase'] != 'prepared' ||
              !(data['files'] as List).any((e) => e['was_present'] == true) ||
              (data['files'] as List).any((e) => e['moved'] != false))) {
        throw StateError('quarantine_unproven');
      }
      for (final e in (data['files'] as List).cast<Map>()) {
        final source = File(database + (e['suffix'] as String)),
            dest = File(e['destination'] as String);
        await _normal(source);
        await _normal(dest);
        if (e['was_present'] != true) {
          if (await dest.exists() || (!archive && await source.exists())) {
            throw StateError('quarantine_evidence_changed');
          }
        } else if (archive) {
          await _matches(dest, e);
        } else if (newOnly) {
          if (await dest.exists()) throw StateError('quarantine_ambiguous');
          await _matches(source, e);
        } else {
          if (await source.exists() == await dest.exists()) {
            throw StateError('quarantine_ambiguous');
          }
          await _matches(await source.exists() ? source : dest, e);
        }
      }
      work.add((base: base, data: data, sides: sides));
    }
    if (!recover && work.any((item) => !item.sides.contains('.complete'))) {
      throw StateError('quarantine_recovery_requires_exchange');
    }
    for (final item in work) {
      if (item.sides.contains('.complete')) continue;
      await _proof(owner);
      final selected = File(
        item.base.path +
            (item.sides.contains('.bak')
                ? '.bak'
                : item.sides.contains('')
                ? ''
                : '.new'),
      );
      await DatabaseFiles.sync(selected);
      if (item.sides.contains('.bak')) {
        await DatabaseFiles.rename(File('${item.base.path}.bak'), item.base);
      } else if (!item.sides.contains('')) {
        await DatabaseFiles.rename(File('${item.base.path}.new'), item.base);
      }
      if (await File('${item.base.path}.new').exists()) {
        await DatabaseFiles.remove(File('${item.base.path}.new'));
      }
      await _finish(database, item.base, item.data, owner);
    }
    if (!await File(database).exists() &&
        await Future.wait(
          _suffixes.skip(1).map((s) => File(database + s).exists()),
        ).then((xs) => xs.any((x) => x))) {
      throw StateError('ledger_orphan_sidecars');
    }
    await _proof(owner);
  }

  static Future<void> quarantine(
    String path, {
    required int timestamp,
    required Future<bool> Function() owner,
  }) async {
    await beforeOpen(path, owner: owner);
    await _proof(owner);
    final database = File(path).absolute.path;
    final op = _uuid();
    final manifest = File('$database.quarantine-$op.manifest.json');
    final entries = <Map<String, Object?>>[];
    for (final suffix in _suffixes) {
      final source = File(database + suffix),
          dest = '$database$suffix.lost.$timestamp';
      await _normal(source);
      if (await File(dest).exists()) throw StateError('quarantine_collision');
      final present = await source.exists();
      entries.add({
        'suffix': suffix,
        'was_present': present,
        'destination': dest,
        'size': present ? await source.length() : null,
        'sha256': present ? await DatabaseFiles.hash(source) : null,
        'moved': false,
      });
    }
    final data = <String, dynamic>{
      'format_version': 1,
      'operation_id': op,
      'database': database,
      'phase': 'prepared',
      'files': entries,
    };
    await _parseSynthetic(database, manifest, data);
    await _write(manifest, data);
    await _finish(database, manifest, data, owner);
  }

  static Future<void> _parseSynthetic(
    String database,
    File base,
    Map<String, dynamic> data,
  ) async {
    if (base.path !=
        '$database.quarantine-${data['operation_id']}.manifest.json') {
      throw StateError('quarantine_scope');
    }
  }

  static Future<void> _finish(
    String database,
    File base,
    Map<String, dynamic> data,
    Future<bool> Function() owner,
  ) async {
    for (final e in (data['files'] as List).cast<Map>()) {
      await _proof(owner);
      final source = File(database + (e['suffix'] as String)),
          dest = File(e['destination'] as String);
      if (e['was_present'] == true) {
        if (await source.exists()) {
          await _matches(source, e);
          if (await dest.exists()) throw StateError('quarantine_ambiguous');
          await DatabaseFiles.rename(source, dest);
        }
        await _matches(dest, e);
        e['moved'] = true;
        data['phase'] = 'moving';
        await _write(base, data);
      } else if (await source.exists() || await dest.exists()) {
        throw StateError('quarantine_evidence_changed');
      }
    }
    await _proof(owner);
    data['phase'] = 'complete';
    await _write(base, data);
    await DatabaseFiles.rename(base, File('${base.path}.complete'));
    await _proof(owner);
  }
}
