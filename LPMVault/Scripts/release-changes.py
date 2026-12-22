#!/usr/bin/env python3
"""Decide whether a run needs the release bundle check and release tooling tests.

A pull request or merge group runs the arm64 release bundle verification when
it adds or removes a Swift source file (which could leave LPMVault.xcodeproj
stale), modifies helper or release-conditional Swift sources (`AgentSources/`,
`RelaySources/`, `#if DEBUG` / `#if !DEBUG` / `#if SWIFT_PACKAGE`), or changes
project/resource/plist/entitlement/vendor/script/workflow configuration.
Routine edits to ordinary app Swift sources are already compiled with
-warnings-as-errors by the Swift tests job, and post-merge checks plus
releases always build the full Universal bundle and run all tooling tests.

BASE and HEAD default to HEAD^1 and HEAD, as in a pull request's checkout:
its merge commit, whose first parent is the base branch. A merge group's
run names its base.
"""
import argparse
from pathlib import Path
import re
import subprocess

COMPARED = {'pull_request', 'merge_group'}

SOURCE_PREFIXES = (
    'LPMVault/Sources/',
    'LPMVault/AgentSources/',
    'LPMVault/RelaySources/',
)

RELEASE_SENSITIVE_SOURCE_PREFIXES = (
    'LPMVault/AgentSources/',
    'LPMVault/RelaySources/',
)

RELEASE_SENSITIVE_SOURCE_FILES = {
    'LPMVault/Sources/Services/AgentManageClient.swift',
    'LPMVault/Sources/Services/VaultCrypto.swift',
}

RELEASE_CONDITION = re.compile(r'^\s*#\s*(?:else)?if\b.*\b(?:DEBUG|SWIFT_PACKAGE)\b', re.MULTILINE)

BUNDLE_PREFIXES = (
    'LPMVault/LPMVault.xcodeproj/',
    'LPMVault/Scripts/',
    'LPMVault/Vendor/',
    'LPMVault/Sources/Assets.xcassets/',
    'LPMVault/Sources/Resources/',
    'LPMVault/LaunchAgents/',
    'LPMVault/Licenses/',
    '.github/workflows/',
)

BUNDLE_FILES = {
    'LPMVault/project.yml',
    'LPMVault/Package.swift',
    'LPMVault/Package.resolved',
    'LPMVault/Info.plist',
    'LPMVault/AgentInfo.plist',
    'LPMVault/RelayInfo.plist',
    'LPMVault/LPMVault.entitlements',
    'LPMVault/LPMVaultAgent.entitlements',
    'LPMVault/LPMVaultRelay.entitlements',
    'LPMVault/Credits.html',
    'LPMVault/build-app.sh',
    'LPMVault/release-app.sh',
    'LPMVault/AgentPackage/Package.swift',
    'LPMVault/RelayPackage/Package.swift',
}

TOOLING_PREFIXES = (
    'LPMVault/Scripts/',
    'LPMVault/LPMVault.xcodeproj/',
    'LPMVault/Licenses/',
    'LPMVault/Vendor/',
    '.github/workflows/',
)

TOOLING_FILES = {
    'LPMVault/project.yml',
    'LPMVault/Package.swift',
    'LPMVault/Package.resolved',
    'LPMVault/Info.plist',
    'LPMVault/AgentInfo.plist',
    'LPMVault/RelayInfo.plist',
    'LPMVault/LPMVault.entitlements',
    'LPMVault/LPMVaultAgent.entitlements',
    'LPMVault/LPMVaultRelay.entitlements',
    'LPMVault/Credits.html',
    'LPMVault/build-app.sh',
    'LPMVault/release-app.sh',
    'LPMVault/Sources/Services/VaultCrypto.swift',
}


def is_swift_source(path):
    return path.endswith('.swift') and any(path.startswith(prefix) for prefix in SOURCE_PREFIXES)


def bundle_reason(status, path, before=None, after=None):
    """Why changing `path` with git `status` needs the release bundle check, or None."""
    if any(path.startswith(prefix) for prefix in BUNDLE_PREFIXES) or path in BUNDLE_FILES:
        return 'affects release bundle configuration, resources, or tooling'
    if path.startswith('LPMVault/') and (path.endswith('.entitlements') or path.endswith('.xcconfig')):
        return 'affects Xcode entitlements or build configuration'
    if path.startswith('LPMVault/AgentPackage/') or path.startswith('LPMVault/RelayPackage/'):
        return 'affects helper package configuration'
    if any(path.startswith(prefix) for prefix in RELEASE_SENSITIVE_SOURCE_PREFIXES) or path in RELEASE_SENSITIVE_SOURCE_FILES:
        return 'affects release-verified helper or security source'
    if is_swift_source(path):
        if status in {'A', 'D'}:
            return 'adds or removes a Swift source file'
        for text in (before, after):
            if text is not None and RELEASE_CONDITION.search(text):
                return 'contains configuration-dependent compilation (#if DEBUG / SWIFT_PACKAGE)'
    return None


def tooling_reason(path):
    """Why changing `path` needs release tooling tests, or None."""
    if any(path.startswith(prefix) for prefix in TOOLING_PREFIXES) or path in TOOLING_FILES:
        return 'affects release tooling, notices, or workflows'
    if path.startswith('LPMVault/') and (path.endswith('.entitlements') or path.endswith('.xcconfig')):
        return 'affects release entitlements or build configuration'
    return None


def release_changes(root, base, head):
    """Return (bundle_changes, tooling_changes) sorted by path."""
    def git(*arguments):
        return subprocess.run(
            ['git', *arguments],
            cwd=root, check=True, capture_output=True, text=True,
        ).stdout

    fields = git('diff', '--name-status', '--no-renames', '-z', base, head).split('\0')[:-1]
    bundle = []
    tooling = []
    for status, path in zip(fields[::2], fields[1::2]):
        before = None
        after = None
        if is_swift_source(path) and status not in {'A', 'D'}:
            before = git('show', f'{base}:{path}')
            after = git('show', f'{head}:{path}')
        if why := bundle_reason(status, path, before=before, after=after):
            bundle.append((path, why))
        if why := tooling_reason(path):
            tooling.append((path, why))
    return sorted(bundle), sorted(tooling)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('base', nargs='?', default='HEAD^1')
    parser.add_argument('head', nargs='?', default='HEAD')
    parser.add_argument('--event', required=True, help='The name of the event the run answers, as GITHUB_EVENT_NAME gives it.')
    parser.add_argument('--github-output', type=Path)
    args = parser.parse_args()
    if args.event in COMPARED:
        bundle, tooling = release_changes(Path(__file__).resolve().parents[2], args.base, args.head)
        for path, why in bundle:
            print(f'{path} {why}.')
        for path, why in tooling:
            if not any(p == path for p, _ in bundle):
                print(f'{path} {why}.')
        if not bundle and not tooling:
            print('Nothing adds/removes app source files or changes release bundle configuration.')
        tooling_needed = bool(tooling)
        # Never allow tooling=true to be silently skipped by needed=false.
        needed = bool(bundle or tooling)
    else:
        print(f'A {args.event} run always runs release bundle verification and tooling tests.')
        needed = True
        tooling_needed = True
    if args.github_output:
        with args.github_output.open('a') as output:
            output.write(f'needed={str(needed).lower()}\n')
            output.write(f'tooling={str(tooling_needed).lower()}\n')


if __name__ == '__main__':
    main()
