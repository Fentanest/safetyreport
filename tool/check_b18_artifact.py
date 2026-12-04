#!/usr/bin/env python3
"""Verify B18 build isolation and print the SHA-256 of the inspected artifact."""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
B18_PACKAGE = 'com.fentanest.mysafetyreport.b18gate'
PRODUCT_PACKAGE = 'com.fentanest.mysafetyreport'
B18_ACTIVITY = 'com.fentanest.mysafetyreport.b18.B18Activity'
DART_MARKER = b'SR_B18_DART_V1'
DART_STAGE_TWO_MARKER = b'SR_B18_P2_DART_V1'
DART_STAGE_THREE_MARKER = b'SR_B18_P3_DART_V1'
NATIVE_MARKERS = (
    b'SR_B18_STORAGE_VARIANT_V1', b'SR_B18_ATTESTATION_VARIANT_V1',
    b'SR_B18_ARM', b'SR_B18_CUT', b'SR_B18_STEP', b'SR_B18_FOREIGN ',
    b'SR_B18_FOREIGN_TARGET_V1', b'SR_B18_LEGACY_ORIGINAL_V1',
    b'SR_B18_CIPHERTEXT', b'SR_B18_IO_BLOCKER',
)
MARKERS = (
    b'SR_B18_', b'b18gate', b'b18_fixture', b'b18_harness', b'B18Activity',
    b'B18StorageVariant', b'B18AttestationVariant', b'B18Harness', b'B18StageTwo',
    b'stageTwoStatus', b'stageTwoPrepare', b'stageTwoArm', b'stageTwoGenesisPermit',
    b'B18SecureFixture', b'stageThreeCorrupt', b'stageThreeCompletedTransfer',
)


def sdk_aapt2():
    configured = os.environ.get('AAPT2')
    if configured:
        return configured
    sdk = Path(os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT') or Path.home() / 'Android/Sdk')
    candidates = sorted(
        (p for p in (sdk / 'build-tools').glob('*/aapt2') if re.fullmatch(r'\d+\.\d+\.\d+', p.parent.name)),
        key=lambda p: tuple(map(int, p.parent.name.split('.'))),
    )
    if candidates:
        return candidates[-1]
    if binary := shutil.which('aapt2'):
        return binary
    raise ValueError('Android SDK build-tools aapt2 is required')


def decode_manifest(data, member):
    # AAPT2 reads both binary and protobuf XML from a root manifest entry.
    # Use the bytes read from our already open archive, including each AAB
    # module, so the decoded Manifest belongs to the hash we just checked.
    with tempfile.TemporaryDirectory(prefix='b18-manifest-') as directory:
        envelope = Path(directory) / 'manifest.apk'
        with zipfile.ZipFile(envelope, 'w') as archive:
            archive.writestr('AndroidManifest.xml', data)
        dump = subprocess.run(
            [sdk_aapt2(), 'dump', 'xmltree', '--file', 'AndroidManifest.xml', envelope],
            check=False, capture_output=True, text=True,
        )
    if dump.returncode or not re.search(r'^\s*E: manifest\b', dump.stdout, re.MULTILINE):
        raise ValueError(f'Manifest cannot be decoded: {member}')
    return dump.stdout


def manifest_values(tree, attribute):
    return re.findall(rf'^\s*A: (?:[^\s=]+:)?{attribute}(?:\(0x[\da-f]+\))?="([^"\n]*)"', tree, re.MULTILINE)


def has_marker(data):
    return any(token in data or token.decode().encode('utf-16le') in data for token in MARKERS)


def release_sources():
    # Resolve repository-local packages even before pub get, including paths
    # under third_party and the packages used by the staging entrypoint.
    packages = {'safetyreport': ROOT / 'lib'}
    for directory in (ROOT / 'packages', ROOT / 'third_party'):
        for pubspec in directory.glob('*/pubspec.yaml'):
            if match := re.search(r'^name:\s*(\w+)', pubspec.read_text(), re.MULTILINE):
                packages[match[1]] = pubspec.parent / 'lib'
    for target in ('lib/main.dart', 'lib/staging_main.dart'):
        pending = [ROOT / target]
        seen = set()
        while pending:
            source = pending.pop().resolve()
            if source in seen:
                continue
            seen.add(source)
            if not source.is_relative_to(ROOT):
                raise ValueError('Dart source escaped repository')
            rel = source.relative_to(ROOT)
            if 'b18' in rel.parts or rel.parts[0] in ('integration_test', 'test'):
                raise ValueError(f'{target} reaches test-only Dart source {rel}')
            if not source.is_file():
                continue  # Dart compile owns URI resolution errors.
            for clause in re.findall(r'^\s*(?:import|export|part)\s+([^;]*);', source.read_text(), re.MULTILINE):
                for uri in re.findall(r"""['"]([^'"]+\.dart)['"]""", clause):
                    if uri.startswith('package:'):
                        package, _, name = uri.removeprefix('package:').partition('/')
                        if package in packages:
                            pending.append(packages[package] / name)
                    elif ':' not in uri:
                        pending.append(source.parent / uri)


def inspect(path, *, fixture=False, expected=None):
    with path.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
        if expected is not None and digest != expected:
            raise ValueError('B18 check artifact SHA-256 differs from the build record')
        stream.seek(0)
        with zipfile.ZipFile(stream) as archive:
            names = archive.namelist()
            if len(names) != len(set(names)):
                raise ValueError('duplicate artifact entries')
            apk = path.suffix == '.apk'
            if not apk and path.suffix != '.aab':
                raise ValueError('expected APK or AAB')
            if fixture and not apk:
                raise ValueError('B18 fixture must be an APK')
            base_manifest = 'AndroidManifest.xml' if apk else 'base/manifest/AndroidManifest.xml'
            manifests = [name for name in names if name == base_manifest or
                         (not apk and re.fullmatch(r'[^/]+/manifest/AndroidManifest\.xml', name))]
            dex = [name for name in names if name.endswith('.dex')]
            aot = [name for name in names if name.endswith('/libapp.so')]
            if base_manifest not in manifests or not dex or (not fixture and not aot):
                raise ValueError('expected manifest, DEX and release AOT inputs')
            kernels = [name for name in names if name.endswith('/kernel_blob.bin')]
            if fixture:
                if not any(
                    all(marker in data for marker in
                        (DART_MARKER, DART_STAGE_TWO_MARKER, DART_STAGE_THREE_MARKER))
                    for data in (archive.read(name) for name in kernels + aot)
                ):
                    raise ValueError('B18 Dart entry or case marker is absent')
                bytecode = b''.join(archive.read(name) for name in dex)
                if not all(marker in bytecode for marker in NATIVE_MARKERS):
                    raise ValueError('B18 library variant or case marker is absent')
            else:
                for kind, members in (
                    ('Dart AOT', aot), ('DEX', dex),
                    ('asset', [name for name in names if 'assets' in PurePosixPath(name).parts]),
                ):
                    for name in members:
                        if has_marker(name.encode()) or has_marker(archive.read(name)):
                            raise ValueError(f'B18 {kind} contamination: {name}')
            for name in manifests:
                manifest = archive.read(name)
                tree = decode_manifest(manifest, name)
                if fixture:
                    verify_fixture_manifest(tree)
                else:
                    if has_marker(tree.encode()) or has_marker(manifest):
                        raise ValueError(f'B18 Manifest contamination: {name}')
                    if re.search(r':debuggable(?:\(0x[\da-f]+\))?=true\b', tree):
                        raise ValueError(f'distribution manifest is debuggable: {name}')
                    if name == base_manifest and manifest_values(tree, 'package') != [PRODUCT_PACKAGE]:
                        raise ValueError('distribution package does not match product application ID')
            for module in {PurePosixPath(name).parts[0] for name in dex + aot} if not apk else ():
                if f'{module}/manifest/AndroidManifest.xml' not in manifests:
                    raise ValueError(f'module Manifest missing: {module}')
        stream.seek(0)
        if (hashlib.file_digest(stream, 'sha256').hexdigest() != digest or
                not os.path.samestat(os.fstat(stream.fileno()), path.stat())):
            raise ValueError('artifact changed during verification')
    return digest


def verify_fixture_initializer(tree):
    lines = tree.splitlines()
    providers = [i for i, line in enumerate(lines) if re.match(r'^\s*E: provider\b', line)]
    if len(providers) != 1:
        raise ValueError('B18 fixture must register exactly one Startup provider')
    start = providers[0]
    indent = len(lines[start]) - len(lines[start].lstrip())
    children = []
    for line in lines[start + 1:]:
        if len(line) - len(line.lstrip()) <= indent:
            break
        children.append(line[indent:])

    # AAPT2 emits attributes before children. Require the provider and metadata
    # to have only these attributes, with the metadata as its only child.
    elements = [i for i, line in enumerate(children) if line.lstrip().startswith('E:')]
    if len(elements) != 1 or not re.match(r'^    E: meta-data\b', children[elements[0]]):
        raise ValueError('B18 fixture Startup provider has unexpected children')
    metadata = elements[0]

    def attrs(entries, depth):
        result = {}
        prefix = ' ' * depth + 'A: http://schemas.android.com/apk/res/android:'
        for line in entries:
            match = re.match(r'^([\w]+)(?:\(0x[\da-f]+\))?=(".*?"|false|true)(?:\s|$)',
                             line.removeprefix(prefix))
            if not line.startswith(prefix) or not match or match[1] in result:
                raise ValueError('B18 fixture Startup provider has unexpected attributes')
            result[match[1]] = match[2]
        return result

    if attrs(children[:metadata], 2) != {
        'name': '"androidx.startup.InitializationProvider"',
        'authorities': f'"{B18_PACKAGE}.androidx-startup"',
        'exported': 'false',
    } or attrs(children[metadata + 1:], 6) != {
        'name': '"androidx.work.WorkManagerInitializer"',
        'value': '"androidx.startup"',
    }:
        raise ValueError('B18 fixture Startup provider or WorkManager initializer differs')


def verify_fixture_manifest(tree):
    if manifest_values(tree, 'package') != [B18_PACKAGE]:
        raise ValueError('B18 fixture package mismatch')
    if re.search(r'^\s*E: (?:service|receiver|activity-alias)\b', tree, re.MULTILINE):
        raise ValueError('B18 fixture registers service, receiver or alias')
    verify_fixture_initializer(tree)
    if 'android.permission.INTERNET' in tree:
        raise ValueError('B18 fixture has INTERNET permission')
    if len(re.findall(r'^\s*E: activity\b', tree, re.MULTILINE)) != 1 or any(
        value not in tree for value in (B18_ACTIVITY, 'android.intent.action.MAIN', 'android.intent.category.LAUNCHER')
    ):
        raise ValueError('B18 fixture must register a single launcher')
    if re.search(r'^\s*E: (?:data|instrumentation)\b', tree, re.MULTILINE):
        raise ValueError('B18 fixture registers a data URI or instrumentation')
    if 'kakao' in tree.lower() or 'com.fentanest.mysafetyreport.MainActivity' in tree:
        raise ValueError('B18 fixture registers product authentication')


def recorded_digest(directory, path):
    candidates = list(directory.rglob('build-meta.json'))
    if len(candidates) != 1:
        raise ValueError('one AAB build record required')
    metadata = json.loads(candidates[0].read_text())
    return metadata['outputs']['aab']['files'][path.name]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument('--release', type=Path)
    modes.add_argument('--fixture', type=Path)
    modes.add_argument('--source-only', action='store_true')
    parser.add_argument('--build-record', type=Path)
    parser.add_argument('--github-output', type=Path)
    parser.add_argument('--sha256-file', type=Path)
    args = parser.parse_args()
    try:
        if args.source_only or args.release:
            release_sources()
        if args.source_only:
            return
        path = args.release or args.fixture
        digest = inspect(path, fixture=args.fixture is not None,
                         expected=recorded_digest(args.build_record, path) if args.build_record else None)
        print(f'B18 isolation verified: {path} SHA-256={digest}')
        if args.sha256_file:
            args.sha256_file.write_text(f'{digest}  {path.name}\n')
        if args.github_output:
            with args.github_output.open('a') as output:
                output.write(f'aab={path}\naab_sha256={digest}\n')
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        parser.exit(1, f'{error}\n')


if __name__ == '__main__':
    main()
