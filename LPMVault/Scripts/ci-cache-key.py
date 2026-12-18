#!/usr/bin/env python3
"""Identify compatible CI build caches without skipping builds or verification."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import time

VENDOR_PROVENANCES = (
    'LPMVault/Vendor/EnvEngine/provenance.json',
    'LPMVault/Vendor/AgentCore/provenance.json',
    'LPMVault/Vendor/RelayCore/provenance.json',
)
VENDOR_XCFRAMEWORKS = (
    'LPMVault/Vendor/EnvEngine/LPMEnv.xcframework',
    'LPMVault/Vendor/AgentCore/LPMAgentCore.xcframework',
    'LPMVault/Vendor/RelayCore/LPMRelayCore.xcframework',
)


def fingerprint(root, files):
    digest = hashlib.sha256()
    for path in sorted(set(files)):
        digest.update(str(path.relative_to(root)).encode())
        digest.update(b'\0')
        with path.open('rb') as source:
            for chunk in iter(lambda: source.read(256 * 1024), b''):
                digest.update(chunk)
        digest.update(b'\0')
    return digest.hexdigest()


def present_provenances(root):
    return [root / rel for rel in VENDOR_PROVENANCES if (root / rel).is_file()]


def files_under(root, folders):
    result = []
    for folder in folders:
        directory = root / 'LPMVault' / folder
        if directory.is_dir():
            result.extend(p for p in directory.rglob('*') if p.is_file())
    return result


def cache_files(kind, root):
    # Each kind follows the workflow that holds its build command, whose
    # flags decide whether intermediates are compatible.
    workflows = root / '.github/workflows'
    common = [root / 'LPMVault/Scripts/ci-cache-key.py']
    # A Swift or release build restores a cache built with another engine, as
    # with other sources: the engine's changed files get timestamps that make
    # the build redo what depends on them, so a re-export needn't start cold.
    provenances = present_provenances(root)
    if kind == 'engine':
        inputs = common + [workflows / 'ci.yml', *provenances, root / 'LPMVault/Scripts/verify-env-engine.py']
        sources = inputs
    elif kind == 'swift':
        inputs = common + [workflows / 'swift-tests.yml', root / 'LPMVault/Package.swift', root / 'LPMVault/Package.resolved']
        for rel in ('LPMVault/AgentPackage/Package.swift', 'LPMVault/RelayPackage/Package.swift'):
            manifest = root / rel
            if manifest.is_file():
                inputs.append(manifest)
        sources = provenances + files_under(root, ['Sources', 'AgentSources', 'RelaySources', 'Tests', 'AgentTests', 'RelayTests'])
    elif kind == 'release':
        project = root / 'LPMVault/LPMVault.xcodeproj'
        inputs = common + [workflows / 'release-bundle.yml', project / 'project.pbxproj', root / 'LPMVault/Info.plist']
        for rel in ('LPMVault/AgentInfo.plist', 'LPMVault/RelayInfo.plist'):
            plist = root / rel
            if plist.is_file():
                inputs.append(plist)
        inputs += [p for p in project.rglob('*') if p.is_file() and
                   (p.suffix == '.xcscheme' or p.name == 'Package.resolved')]
        sources = provenances + files_under(root, ['Sources', 'AgentSources', 'RelaySources', 'LaunchAgents'])
        sources += [p for p in (root / 'LPMVault').glob('*') if p.suffix in ['.entitlements', '.xcconfig']]
    else:
        raise ValueError('Unknown cache kind: ' + kind)
    return inputs, sources


def cache_identity(kind, root, toolchain):
    inputs, sources = cache_files(kind, root)
    environment = hashlib.sha256(toolchain.encode()).hexdigest()
    prefix = f'vault-{kind}-v1-{environment}-{fingerprint(root, inputs)}-'
    return prefix, prefix + fingerprint(root, sources)


def timestamp_inputs(kind, root):
    inputs, sources = cache_files(kind, root)
    framework_files = []
    for rel in VENDOR_XCFRAMEWORKS:
        directory = root / rel
        if directory.is_dir():
            framework_files.extend(path for path in directory.rglob('*') if path.is_file())
    return set(inputs + sources + framework_files)


def source_times(kind, root, restore):
    folder = {'swift': root / 'LPMVault/.build', 'release': root / 'build-check'}[kind]
    metadata = folder / 'ci-source-times.json'
    if restore:
        try:
            saved = json.loads(metadata.read_text())
        except (OSError, ValueError):
            return 0
        if not isinstance(saved, dict) or saved.get('version') != 1 or not isinstance(saved.get('files'), dict):
            return 0
        restored = 0
        for path in timestamp_inputs(kind, root):
            record = saved['files'].get(str(path.relative_to(root)))
            if not isinstance(record, dict) or type(record.get('mtime_ns')) is not int or record['mtime_ns'] < 0:
                continue
            if not isinstance(record.get('hash'), str) or not re.fullmatch(r'[0-9a-f]{64}', record['hash']):
                continue
            status = path.stat()
            if fingerprint(root, [path]) == record['hash']:
                os.utime(path, ns=(status.st_atime_ns, record['mtime_ns']))
                restored += 1
            elif status.st_mtime_ns <= record['mtime_ns']:
                os.utime(path, ns=(status.st_atime_ns, max(time.time_ns(), record['mtime_ns'] + 2_000_000_000)))
        return restored
    records = {str(path.relative_to(root)): {'hash': fingerprint(root, [path]), 'mtime_ns': path.stat().st_mtime_ns}
               for path in timestamp_inputs(kind, root)}
    folder.mkdir(parents=True, exist_ok=True)
    metadata.write_text(json.dumps({'version': 1, 'files': records}) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kind', choices=['swift', 'release', 'engine'])
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--github-output', type=Path)
    action.add_argument('--record-source-times', action='store_true')
    action.add_argument('--restore-source-times', action='store_true')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    if args.record_source_times or args.restore_source_times:
        if args.kind == 'engine':
            parser.error('Source timestamps apply to Swift and release builds')
        restored = source_times(args.kind, root, args.restore_source_times)
        print(f'Restored {restored} unchanged build inputs.' if args.restore_source_times else 'Recorded build input hashes and timestamps.')
        return
    identity = [platform.machine()]
    for command in [['sw_vers', '-buildVersion'], ['xcodebuild', '-version'],
                    ['xcrun', '--show-sdk-build-version'], ['swift', '--version']]:
        identity.append(subprocess.check_output(command, text=True, stderr=subprocess.STDOUT).strip())
    prefix, key = cache_identity(args.kind, root, '\n'.join(identity))
    with args.github_output.open('a') as output:
        output.write(f'prefix={prefix}\nkey={key}\n')


if __name__ == '__main__':
    main()
