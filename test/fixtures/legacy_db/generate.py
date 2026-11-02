#!/usr/bin/env python3
"""Freeze historical SQL without importing the current app or using user DBs.

Run from the repo root: python3 test/fixtures/legacy_db/generate.py
Requires the pinned Dart SDK; reads local git objects only (no fetch).
"""
import hashlib
import json
import pathlib
import re
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[3]
DART = pathlib.Path.home() / 'development/flutter-3.47.5/bin/dart'
REFS = {
    'v2.5.2': '10fa6cd3cfaf5e9bd38036d1d1a89f16bc4577bc',
    'v2.6.0': '4614fb833ed7708060bf9bc8116d887da9277f88',
    'v2.6.1': '2a1f68e7f320251044c04dd979f2e4b8e813c52e',
    'v2.6.2': 'bb0e4c095d53816c1ad9d0abaf62c787e00da20d',
    'v2.6.3': '47aba142f608913c0363edcab90a1d4dce3386b9',
    'v2.6.4': 'fbe17f0772d14292f3dc6dc95cd5c81196bb781d',
    'origin/release/2.6.3': '676514f495813e730fd782498b706f8fafcb2e43',
    'origin/release/v2.6.4-direct': '74e74e0a619f0c9de717ee8c70b44ad6c27347e2',
    # Earlier schema lineage, also readable by the 2.5.2/2.6.x migration chain.
    'schema-v1': 'b39875fa6d0ad431f1315f5052ede93d7ef8d4cb',
    'schema-v2': '5393d69d24f6188a849ad7276a81f0f02de59fe9',
    'schema-v3': '3b52c207a6acb7b86be6eb6d0c1b88a1b71cd791',
}


def git(*args):
    return subprocess.check_output(['git', '-C', str(ROOT), *args], text=True)


def declaration(source, name):
    match = re.search(r'^const [^\n]*\b' + name + r'\s*=', source, re.M)
    assert match, name
    # These historical constants end on their own line; SQL strings contain ';'.
    end = re.search(r'^.*;\s*$', source[match.start():], re.M)
    # Scalar strings may be on the declaration line, lists/maps end in ]; / };.
    if name in ('_schema', '_migrations', 'backfillSchema'):
        end = re.search(r'^[\]}];', source[match.start():], re.M)
    assert end, name
    return source[match.start():match.start() + end.end()]


def method(source, name):
    match = re.search(r'  static Future<void> ' + name + r'\(', source)
    assert match, name
    end = source.index('\n  }', match.end())
    return source[match.start():end]


def sql_in(body):
    return re.findall(r"await db\.execute\('''(.*?)'''\);", body, re.S)


result = {'format': 1, 'sources': {}, 'schemas': {}}
for label, ref in REFS.items():
    sha = git('rev-parse', ref + '^{}').strip()
    paths = ['lib/community/community_store.dart']
    # The v1/v2 ancestry predates backfill and personal v18. Those fixtures only
    # exercise community migrations, never pretend to be released 2.5.2 DBs.
    release = label.startswith(('v2.', 'origin/'))
    if release:
        paths += ['lib/community/backfill_store.dart',
                  'lib/services/local_db_service.dart',
                  'lib/services/duplicate_projection_service.dart']
    files = {path: git('show', f'{sha}:{path}') for path in paths}
    source = files[paths[0]]
    declarations = [declaration(source, '_schema')]
    if '_uploadRunResults' in source:
        declarations.append(declaration(source, '_uploadRunResults'))
    declarations.append(declaration(source, '_migrations') if '_migrations =' in source
                        else 'const Map<int, List<String>> _migrations = {};')
    declarations.append(declaration(files[paths[1]], 'backfillSchema') if release
                        else 'const List<String> backfillSchema = [];')
    version = int(re.search(r'communityStoreSchemaVersion = (\d+)', source)[1])
    program = "import 'dart:convert';\n" + '\n'.join(declarations) + '''
void main() => print(jsonEncode({
  'base': _schema, 'backfill': backfillSchema,
  'migrations': {for (final e in _migrations.entries) '${e.key}': e.value},
}));
'''
    with tempfile.TemporaryDirectory(prefix='m5-schema-') as tmp:
        script = pathlib.Path(tmp) / 'extract.dart'
        script.write_text(program)
        community = json.loads(subprocess.check_output([str(DART), str(script)], text=True))
    schema = {'community_version': version, 'community': community}
    if release:
        local = files[paths[2]]
        personal = []
        for name in ['_createSchema', '_createRawTable', '_createDetailRawTable',
                     '_createGeocodeCacheTable', '_createStorageTables']:
            personal += sql_in(method(local, name))
        duplicate = files[paths[3]]
        for sql in sql_in(method(duplicate, 'createSchema')):
            personal.append(sql.replace('$groupTable', 'duplicate_group')
                            .replace('$memberTable', 'duplicate_member'))
        assert len(personal) == 9, len(personal)
        assert not any('$' in sql for sql in personal)
        schema['personal_version'] = int(re.search(r'static const dbVersion = (\d+)', local)[1])
        schema['personal'] = personal
    digest = hashlib.sha256(json.dumps(schema, ensure_ascii=False, sort_keys=True).encode()).hexdigest()
    result['schemas'][digest] = schema
    result['sources'][label] = {
        'commit': sha, 'schema': digest,
        'files_sha256': {path: hashlib.sha256(content.encode()).hexdigest()
                         for path, content in files.items()},
    }
target = pathlib.Path(__file__).with_name('historical_schemas.json')
target.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
print(f'{len(result["sources"])} sources / {len(result["schemas"])} distinct schemas -> {target}')
