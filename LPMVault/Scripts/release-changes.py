#!/usr/bin/env python3
"""Decide whether a run needs the release bundle check and release tooling tests.

A pull request or merge group runs the arm64 release bundle verification when
it adds or removes a Swift source file (which could leave LPMVault.xcodeproj
stale) or touches build/project/signing/engine/script/workflow configuration.
Routine edits to existing Swift sources are already compiled with
-warnings-as-errors by the Swift tests job, and post-merge checks plus
releases always build the full Universal bundle and run all tooling tests.

BASE and HEAD default to HEAD^1 and HEAD, as in a pull request's checkout:
its merge commit, whose first parent is the base branch. A merge group's
run names its base.
"""
import argparse
from pathlib import Path
import subprocess

COMPARED = {'pull_request', 'merge_group'}

SOURCE_PREFIXES = (
    'LPMVault/Sources/',
    'LPMVault/AgentPackage/Sources/',
    'LPMVault/RelayPackage/Sources/',
)

BUNDLE_PREFIXES = (
    'LPMVault/LPMVault.xcodeproj/',
    'LPMVault/Scripts/',
    'LPMVault/Vendor/',
    'LPMVault/Assets.xcassets/',
)

BUNDLE_FILES = {
    'LPMVault/project.yml',
    'LPMVault/Package.swift',
    'LPMVault/Package.resolved',
    'LPMVault/Info.plist',
    'LPMVault/LPMVault.entitlements',
    'LPMVault/build-app.sh',
    'LPMVault/AgentPackage/Package.swift',
    'LPMVault/AgentPackage/Package.resolved',
    'LPMVault/RelayPackage/Package.swift',
    'LPMVault/RelayPackage/Package.resolved',
    '.github/workflows/ci.yml',
    '.github/workflows/release-bundle.yml',
    '.github/workflows/release.yml',
    '.github/workflows/verify-release.yml',
}

TOOLING_PREFIXES = (
    'LPMVault/Scripts/',
    'LPMVault/LPMVault.xcodeproj/',
    '.github/workflows/',
)

TOOLING_FILES = {
    'LPMVault/project.yml',
    'LPMVault/Info.plist',
    'LPMVault/LPMVault.entitlements',
    'LPMVault/build-app.sh',
}


def bundle_reason(status, path):
    """Why changing `path` with git `status` needs the release bundle check, or None."""
    if any(path.startswith(prefix) for prefix in BUNDLE_PREFIXES) or path in BUNDLE_FILES:
        return 'affects release bundle configuration or tooling'
    if path.startswith('LPMVault/AgentPackage/') and not path.startswith('LPMVault/AgentPackage/Sources/') and not path.startswith('LPMVault/AgentPackage/Tests/'):
        return 'affects helper bundle configuration'
    if path.startswith('LPMVault/RelayPackage/') and not path.startswith('LPMVault/RelayPackage/Sources/') and not path.startswith('LPMVault/RelayPackage/Tests/'):
        return 'affects relay bundle configuration'
    if status in {'A', 'D'} and path.endswith('.swift') and any(path.startswith(prefix) for prefix in SOURCE_PREFIXES):
        return 'adds or removes a Swift source file'
    return None


def tooling_reason(path):
    """Why changing `path` needs release tooling tests, or None."""
    if any(path.startswith(prefix) for prefix in TOOLING_PREFIXES) or path in TOOLING_FILES:
        return 'affects release tooling or workflows'
    return None


def release_changes(root, base, head):
    """Return (bundle_changes, tooling_changes) sorted by path."""
    diff = subprocess.run(
        ['git', 'diff', '--name-status', '--no-renames', '-z', base, head],
        cwd=root, check=True, capture_output=True, text=True,
    ).stdout
    fields = diff.split('\0')[:-1]
    bundle = []
    tooling = []
    for status, path in zip(fields[::2], fields[1::2]):
        if why := bundle_reason(status, path):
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
        if not bundle:
            print('Nothing adds/removes app source files or changes release bundle configuration.')
        needed = bool(bundle)
        tooling_needed = bool(tooling)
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
