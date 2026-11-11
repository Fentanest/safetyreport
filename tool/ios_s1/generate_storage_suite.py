#!/usr/bin/env python3
"""Port existing scenario bodies by changing fixture plumbing only.

No test, expectation, integrity check or fault point is removed. The emitted
source and original hashes are retained as local evidence. Product fixture IO
always uses real iOS owner/helper/checked workers. Process-kill cases have a
separate external simctl runner; they are never silently skipped here.
"""
import hashlib
import base64
import zlib
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / 'test/.generated_ios_s1'
OUT.mkdir(parents=True, exist_ok=True)
FILES = [
    'storage_contract', 'db_copy', 'file_storage_c2_snapshot',
    'file_storage_c2_quarantine', 'exchange_recovery',
    'backup_restore', 'server_import', 'migration', 'parity_audit',
]
contract = (ROOT / 'contracts/storage-contract.json').read_text()
assert "'''" not in contract
(OUT / 'contract.dart').write_text("const iosStorageContractJson = r'''" + contract + "''';\n")
source_files = {str(path.relative_to(ROOT)): path.read_text()
                for path in sorted((ROOT / 'lib').rglob('*.dart'))}
source_payload = base64.b64encode(zlib.compress(json.dumps(source_files,
    ensure_ascii=False).encode(), 9)).decode()
source_dart = """import 'dart:io';
import 'dart:convert';
// Exact checkout source snapshot for the original read-only source inspection.
final List<File> iosProductSourceFiles = (jsonDecode(utf8.decode(zlib.decode(
  base64Decode('__PAYLOAD__')))) as Map<String, dynamic>).entries
  .map<File>((e) => _SourceFile(e.key, e.value as String)).toList();
final class _SourceFile implements File {
  _SourceFile(this.path, this.source);
  @override final String path;
  final String source;
  @override List<String> readAsLinesSync({Encoding encoding = utf8}) =>
    const LineSplitter().convert(source);
  @override dynamic noSuchMethod(Invocation invocation) =>
    throw UnsupportedError('read-only source snapshot');
}
""".replace('__PAYLOAD__', source_payload)
(OUT / 'source_files.dart').write_text(source_dart)
rows = []
for name in FILES:
    source = ROOT / f'test/storage/{name}_test.dart'
    original = source.read_text()
    text = original
    # Relative Dart imports are compile-time references to original helpers.
    def imported(match):
        path = match[1]
        if path.startswith(('.', '..')):
            return "import '" + (source.parent / path).resolve().as_uri() + "'"
        return match[0]
    text = re.sub(r"import '([^']+)'", imported, text)
    text = "import '" + (ROOT / 'integration_test/support/ios_storage_fixture.dart').as_uri() + "';\n" + text
    text = text.replace('sqfliteFfiInit();', 'await IosStorageFixture.initialize();')
    text = re.sub(r'\bdatabaseFactoryFfi\b', 'IosStorageFixture.factory', text)
    text = re.sub(r'(?<!\.)\bdeleteDatabase\(', 'IosStorageFixture.deleteDatabase(', text)
    text = text.replace("File('contracts/storage-contract.json').readAsStringSync()", 'iosStorageContractJson')
    text = text.replace('Directory.systemTemp.createTempSync(', 'await IosStorageFixture.temporary(')
    text = text.replace('Directory.systemTemp.createTemp(', 'IosStorageFixture.temporary(')
    # Known temporary roots are closed and removed through product authority.
    text = re.sub(r'\b(dir|root)\.deleteSync\(recursive: true\)', r'await IosStorageFixture.removeOwned(\1)', text)
    text = re.sub(r'\b(dir|root)\.delete\(recursive: true\)', r'IosStorageFixture.removeOwned(\1)', text)
    text = text.replace('tearDown(() => await ', 'tearDown(() => ')
    # These four original suites reset their live DB before each test. Give
    # each reset a fresh *owned* tree instead of leaving old recovery archives
    # beside a missing main, which the product correctly refuses to recreate.
    if name in {'backup_restore', 'server_import', 'migration', 'parity_audit'}:
        match = re.search(r"dir = await IosStorageFixture\.temporary\('([^']+)'\);", text)
        assert match, name
        prefix = match[1]
        fresh = "setUp(() async {\n    await IosStorageFixture.removeOwned(dir);\n    dir = await IosStorageFixture.temporary('" + prefix + "');\n"
        if name == 'backup_restore':
            fresh += "    files = Directory('${dir.path}/files')..createSync();\n"
        fresh += '    await databaseFactory.setDatabasesPath(dir.path);\n'
        assert 'setUp(() async {' in text
        text = text.replace('setUp(() async {', fresh, 1)
    if "Directory('lib').listSync(recursive: true)" in text:
        text = text.replace("Directory('lib').listSync(recursive: true)", 'iosProductSourceFiles')
        text = "import 'source_files.dart';\n" + text
    if 'iosStorageContractJson' in text:
        text = "import 'contract.dart';\n" + text
    # Test names/assertions remain text-identical, including negative/fault tests.
    assert original.count('test(') == text.count('test('), name
    assert original.count('expect(') == text.count('expect('), name
    target = OUT / f'{name}_scenarios.dart'
    target.write_text(text)
    rows.append({'source': str(source.relative_to(ROOT)),
                 'source_sha256': hashlib.sha256(source.read_bytes()).hexdigest(),
                 'emitted': str(target.relative_to(ROOT)),
                 'test_calls': original.count('test('),
                 'expect_calls': original.count('expect(')})
imports = '\n'.join(f"import '{name}_scenarios.dart' as s{i};" for i, name in enumerate(FILES))
body = '\n'.join(f"  group('{name}', s{i}.main);" for i, name in enumerate(FILES))
(OUT / 'main.dart').write_text("import 'package:integration_test/integration_test.dart';\nimport 'package:flutter_test/flutter_test.dart';\n" + imports + "\nvoid main() {\n  IntegrationTestWidgetsFlutterBinding.ensureInitialized();\n" + body + "\n}\n")
entry = ROOT / 'integration_test/.generated_ios_s1/main_test.dart'
entry.parent.mkdir(parents=True, exist_ok=True)
entry.write_text("import '../../test/.generated_ios_s1/main.dart' as scenarios;\nvoid main() => scenarios.main();\n")
(OUT / 'manifest.json').write_text(json.dumps({'scenarios': rows, 'source_snapshot_sha256': {name: hashlib.sha256(value.encode()).hexdigest() for name, value in source_files.items()}}, indent=2) + '\n')
print(f'emitted {len(rows)} unchanged-assertion scenario suites to {OUT}')
