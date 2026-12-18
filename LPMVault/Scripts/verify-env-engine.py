#!/usr/bin/env python3
"""Verify the bundled Rust xcframeworks and optionally reproduce them from their public revision."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

REPOSITORY = 'https://github.com/lpm-dev/rust-client'
TARGETS = ['aarch64-apple-darwin', 'x86_64-apple-darwin']
NOTICES = 'THIRD_PARTY_NOTICES.html'
EXPECTED_ABI = {
    'LPMEnv': 2,
    'LPMAgentCore': 1,
    'LPMRelayCore': 1,
}
DEFAULT_BUNDLES = [
    Path('Vendor/EnvEngine'),
    Path('Vendor/AgentCore'),
    Path('Vendor/RelayCore'),
]


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(256 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()


def verify(bundle):
    provenance = json.loads((bundle / 'provenance.json').read_text())
    if provenance['repository'] != REPOSITORY or not re.fullmatch(r'[0-9a-f]{40}', provenance['revision']):
        raise ValueError('Engine provenance must pin a public Rust revision')
    library = provenance.get('library', 'LPMEnv')
    if library not in EXPECTED_ABI:
        raise ValueError('Unsupported bundled library: ' + str(library))
    if provenance['abiVersion'] != EXPECTED_ABI[library] or provenance['toolchain'] != '1.99.1' or provenance['targets'] != TARGETS:
        raise ValueError('Unsupported engine ABI, toolchain, or architectures')
    xcframework = bundle / f'{library}.xcframework'
    actual = {str(path.relative_to(bundle)): digest(path) for path in xcframework.rglob('*') if path.is_file()}
    if actual != provenance['artifacts']:
        raise ValueError('Engine files differ from their recorded hashes')
    notices = bundle / NOTICES
    if not notices.is_file() or digest(notices) != provenance.get('notices'):
        raise ValueError('Engine third-party notices differ from their recorded hash')
    fixtures = {str(path.relative_to(bundle)): digest(path) for path in (bundle / 'fixtures').rglob('*') if path.is_file()} if (bundle / 'fixtures').is_dir() else {}
    if fixtures != provenance.get('fixtures', {}):
        raise ValueError('Engine contract fixtures differ from their recorded hashes')
    for path, checksum in provenance['sources'].items():
        if Path(path).is_absolute() or '..' in Path(path).parts or not re.fullmatch(r'[0-9a-f]{64}', checksum):
            raise ValueError('Invalid engine source manifest')
    return provenance


def fetch_source(root, revision):
    subprocess.run(['git', 'init', str(root)], check=True)
    subprocess.run(['git', '-C', str(root), 'fetch', '--depth=1', REPOSITORY, revision], check=True)
    subprocess.run(['git', '-C', str(root), 'checkout', '--detach', 'FETCH_HEAD'], check=True)


def reproduce(bundle, provenance, target, source_root=None):
    library = provenance.get('library', 'LPMEnv')
    with tempfile.TemporaryDirectory(prefix='lpm-env-verify-') as temporary:
        if source_root is None:
            root = Path(temporary) / 'source'
            fetch_source(root, provenance['revision'])
        else:
            root = source_root
        for relative, checksum in provenance['sources'].items():
            if digest(root / relative) != checksum:
                raise ValueError('Source provenance does not match its pinned revision: ' + relative)
        output = Path(temporary) / 'rebuilt'
        command = [
            'python3',
            str(root / 'scripts/export-env-engine.py'),
            '--target-dir', str(target),
            '--output', str(output),
        ]
        if library != 'LPMEnv':
            command.extend(['--library', library])
        subprocess.run(command, check=True)
        rebuilt = verify(output)
        if rebuilt == provenance:
            return
        if 'cToolchain' in provenance and rebuilt.get('cToolchain') != provenance.get('cToolchain'):
            for field in ('abiVersion', 'library', 'notices', 'repository', 'revision', 'sources', 'targets', 'toolchain'):
                if rebuilt.get(field) != provenance.get(field):
                    raise ValueError(f'Rebuilt {library} differs in {field} from the committed bundle')
            if set(rebuilt['artifacts'].keys()) != set(provenance['artifacts'].keys()):
                raise ValueError(f'Rebuilt {library} artifact layout differs from the committed bundle')
            print(f'Note: {library} C toolchain differs from pinned provenance; verified sources, notices, ABI and layout')
            return
        raise ValueError('Rebuilt engine differs from the committed bundle')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', type=Path, default=None)
    parser.add_argument('--rebuild', action='store_true')
    parser.add_argument('--target-dir', type=Path)
    args = parser.parse_args()
    vault_root = Path(__file__).resolve().parents[1]
    bundles = [args.bundle] if args.bundle is not None else [vault_root / rel for rel in DEFAULT_BUNDLES]
    verified = [(bundle, verify(bundle)) for bundle in bundles]
    if args.rebuild:
        if args.target_dir is None:
            parser.error('--rebuild requires --target-dir')
        with tempfile.TemporaryDirectory(prefix='lpm-env-sources-') as sources_dir:
            checkouts = {}
            for bundle, provenance in verified:
                revision = provenance['revision']
                if revision not in checkouts:
                    root = Path(sources_dir) / revision
                    fetch_source(root, revision)
                    checkouts[revision] = root
                reproduce(bundle, provenance, args.target_dir, source_root=checkouts[revision])
    print('Engine ABI, source provenance, artifact, notice and fixture hashes verified')


if __name__ == '__main__':
    main()
