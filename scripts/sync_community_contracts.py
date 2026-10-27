#!/usr/bin/env python3
"""Copy server-owned ingest and ops-owned diagnostics byte-for-byte. Never edit a copy.

Use --check in CI to verify the committed manifests without sibling repositories.
Use --ingest-source/--diagnostics-source to refresh one or both approved sources.
"""
import argparse
import hashlib
from pathlib import Path
import shutil

ROOT = Path(__file__).resolve().parents[1]
NAMES = ('community-ingest-v3', 'diagnostics-v1')


def verify(folder):
    manifest = folder / 'MANIFEST.sha256'
    expected = {}
    for line in manifest.read_text().splitlines():
        digest, relative = line.split('  ', 1)
        path = Path(relative.removeprefix('./'))
        if path.is_absolute() or '..' in path.parts:
            raise ValueError('unsafe manifest path')
        if (folder / path).is_symlink():
            raise ValueError('contract symlink rejected')
        expected[path.as_posix()] = digest
        if hashlib.sha256((folder / path).read_bytes()).hexdigest() != digest:
            raise ValueError(f'contract hash mismatch: {path}')
    actual = {p.relative_to(folder).as_posix() for p in folder.rglob('*') if p.is_file()}
    if actual != set(expected) | {'MANIFEST.sha256'}:
        raise ValueError('unlisted or missing contract files')
    return expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ingest-source', type=Path)
    parser.add_argument('--diagnostics-source', type=Path)
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    sources = dict(zip(NAMES, (args.ingest_source, args.diagnostics_source)))
    for name, source in sources.items():
        target = ROOT / 'contracts' / name
        if source is not None:
            source = source.resolve()
            if source == target.resolve():
                raise ValueError('source must be the owning repository')
            verify(source)
            if not args.check:
                # Only this named generated contract directory is replaced.
                if target.exists():
                    shutil.rmtree(target)
                shutil.copytree(source, target)
            if (source / 'MANIFEST.sha256').read_bytes() != (target / 'MANIFEST.sha256').read_bytes():
                raise ValueError(f'{name}: copy differs from owner')
        elif not target.exists():
            if args.check:
                raise ValueError(f'{name}: not synchronized yet')
            continue
        verify(target)
        if name == 'community-ingest-v3':
            runtime = ROOT / 'lib/community/v3/canonical.dart'
            expected = (target / 'runtime/canonical.dart').read_bytes()
            if not args.check:
                runtime.parent.mkdir(parents=True, exist_ok=True)
                runtime.write_bytes(expected)
            if not runtime.is_file() or runtime.read_bytes() != expected:
                raise ValueError('Dart package runtime differs from canonical contract copy')
        print(f'{name}: byte manifest verified')


if __name__ == '__main__':
    main()
