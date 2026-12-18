#!/usr/bin/env python3
"""Verify release bundle layout, entitlements, peer requirements, linkage, and signatures."""
import argparse
from pathlib import Path
import plistlib
import re
import subprocess
import sys

TEAM_ID = '823S8YKMRW'
APP_BUNDLE_ID = 'dev.lpm.vault'
AGENT_BUNDLE_ID = 'dev.lpm.vault.agent'
RELAY_BUNDLE_ID = 'dev.lpm.vault.relay'

EXPECTED_APP_GROUPS = [f'{TEAM_ID}.dev.lpm.vault.shared', f'{TEAM_ID}.dev.lpm.vault.broker']
EXPECTED_AGENT_GROUPS = [f'{TEAM_ID}.dev.lpm.vault.broker', f'{TEAM_ID}.dev.lpm.vault.shared']
EXPECTED_LAUNCH_AGENT_PROGRAM = 'Contents/Library/LoginItems/LPM Vault Agent.app/Contents/MacOS/LPM Vault Agent'
ALLOWED_AGENT_ENTITLEMENT_KEYS = frozenset({
    'com.apple.application-identifier',
    'com.apple.developer.team-identifier',
    'keychain-access-groups',
})
EXPECTED_RELAY_ENTITLEMENTS = {
    'com.apple.security.app-sandbox': True,
    'com.apple.security.network.client': True,
    'com.apple.security.network.server': True,
}
PROHIBITED_ENTITLEMENT_PREFIXES = (
    'com.apple.security.get-task-allow',
    'com.apple.security.cs.allow-',
    'com.apple.security.cs.debugger',
    'com.apple.security.cs.disable-executable-page-protection',
    'com.apple.security.cs.disable-library-validation',
)

EXPECTED_AGENT_PEER_REQUIREMENTS = [
    (
        'anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
        'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
        f'and certificate leaf[subject.OU] = "{TEAM_ID}" '
        'and identifier "dev.lpm.cli" and notarized'
    ),
    (
        'anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
        'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
        f'and certificate leaf[subject.OU] = "{TEAM_ID}" '
        'and identifier "dev.lpm.vault" and notarized'
    ),
    (
        'anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
        'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
        f'and certificate leaf[subject.OU] = "{TEAM_ID}" '
        'and identifier "dev.lpm.vault.relay" and notarized'
    ),
]

EXPECTED_RELAY_PEER_REQUIREMENTS = [
    (
        'anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
        'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
        f'and certificate leaf[subject.OU] = "{TEAM_ID}" '
        'and identifier "dev.lpm.vault.agent" and notarized'
    ),
]

EXPECTED_APP_PEER_REQUIREMENTS = [
    (
        'anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
        'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
        f'and certificate leaf[subject.OU] = "{TEAM_ID}" '
        'and identifier "dev.lpm.vault.agent" and notarized'
    ),
]

SPARKLE_COMPONENTS = [
    'Versions/B/XPCServices/Downloader.xpc',
    'Versions/B/XPCServices/Installer.xpc',
    'Versions/B/Autoupdate',
    'Versions/B/Updater.app',
    '.',
]


def run_output(*args):
    result = subprocess.run(args, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise ValueError(f'Command failed ({result.returncode}): {" ".join(args)}\n{result.stderr}')
    return result.stdout, result.stderr


def read_entitlements(path):
    result = subprocess.run(
        ['codesign', '-d', '--entitlements', ':-', str(path)],
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        raise ValueError(f'Could not read entitlements from {path}: {result.stderr.decode(errors="replace")}')
    raw = result.stdout.strip()
    if not raw:
        return {}
    return plistlib.loads(raw)


def check_no_prohibited_entitlements(label, entitlements):
    for key in entitlements:
        if any(key.startswith(prefix) for prefix in PROHIBITED_ENTITLEMENT_PREFIXES):
            raise ValueError(f'{label} carries prohibited entitlement: {key}')


def check_architectures(binary, expected_archs):
    stdout, _ = run_output('lipo', '-archs', str(binary))
    actual = sorted(stdout.split())
    expected = sorted(expected_archs)
    if actual != expected:
        raise ValueError(f'{binary} architectures {actual} do not match expected {expected}')


def check_binary_contains_strings(label, binary, required_strings):
    data = binary.read_bytes()
    for needle in required_strings:
        if needle.encode('utf-8') not in data:
            raise ValueError(f'{label} release binary is missing required notarized peer requirement: {needle}')


def check_runtime_flag(label, bundle):
    _, stderr = run_output('codesign', '-d', '--verbose=4', str(bundle))
    if not re.search(r'flags=.*\(.*runtime.*\)', stderr):
        raise ValueError(f'{label} is missing the hardened runtime flag')
    return stderr


def verify_bundle(app_path, expected_archs, require_notarized_strings=True):
    app = Path(app_path)
    agent = app / 'Contents/Library/LoginItems/LPM Vault Agent.app'
    relay = agent / 'Contents/XPCServices/LPM Vault Relay.xpc'
    launch_agent_plist = app / 'Contents/Library/LaunchAgents/dev.lpm.vault.agent.plist'

    for label, target in [
        ('app', app),
        ('agent', agent),
        ('relay', relay),
        ('launch agent plist', launch_agent_plist),
    ]:
        if not target.exists():
            raise ValueError(f'Missing {label} at {target}')

    run_output('codesign', '--verify', '--deep', '--strict', '--verbose=2', str(app))

    # LaunchAgent plist contract
    la_plist = plistlib.loads(launch_agent_plist.read_bytes())
    if la_plist.get('Label') != AGENT_BUNDLE_ID:
        raise ValueError(f'LaunchAgent plist Label must be {AGENT_BUNDLE_ID}')
    if la_plist.get('BundleProgram') != EXPECTED_LAUNCH_AGENT_PROGRAM:
        raise ValueError(f'LaunchAgent plist BundleProgram must be {EXPECTED_LAUNCH_AGENT_PROGRAM}')
    if not (app / EXPECTED_LAUNCH_AGENT_PROGRAM).is_file():
        raise ValueError(f'LaunchAgent BundleProgram target is missing: {app / EXPECTED_LAUNCH_AGENT_PROGRAM}')
    if la_plist.get('EnableTransactions') is not True:
        raise ValueError('LaunchAgent plist must set EnableTransactions = true')
    if la_plist.get('EnablePressuredExit'):
        raise ValueError('LaunchAgent plist must not set EnablePressuredExit')
    mach = la_plist.get('MachServices') or {}
    if mach.get('dev.lpm.vault.agent') is not True or mach.get('dev.lpm.vault.agent.manage') is not True:
        raise ValueError('LaunchAgent plist must advertise both dev.lpm.vault.agent and dev.lpm.vault.agent.manage')

    # App entitlements & runtime
    app_ent = read_entitlements(app)
    check_no_prohibited_entitlements('LPM Vault.app', app_ent)
    if app_ent.get('com.apple.security.app-sandbox'):
        raise ValueError('LPM Vault.app must not be sandboxed')
    if app_ent.get('com.apple.application-identifier') != f'{TEAM_ID}.{APP_BUNDLE_ID}':
        raise ValueError('LPM Vault.app has wrong application-identifier')
    if app_ent.get('keychain-access-groups') != EXPECTED_APP_GROUPS:
        raise ValueError(f'LPM Vault.app keychain-access-groups must be {EXPECTED_APP_GROUPS}, got {app_ent.get("keychain-access-groups")}')
    app_signing = check_runtime_flag('LPM Vault.app', app)
    is_adhoc = 'Signature=adhoc' in app_signing

    # Agent entitlements, Info.plist, runtime & zero-AppKit check
    agent_ent = read_entitlements(agent)
    check_no_prohibited_entitlements('LPM Vault Agent.app', agent_ent)
    extra_agent_keys = set(agent_ent.keys()) - ALLOWED_AGENT_ENTITLEMENT_KEYS
    if extra_agent_keys:
        raise ValueError(f'LPM Vault Agent.app carries unexpected entitlements: {sorted(extra_agent_keys)}')
    if agent_ent.get('com.apple.security.app-sandbox'):
        raise ValueError('LPM Vault Agent.app must not be sandboxed')
    if agent_ent.get('com.apple.application-identifier') != f'{TEAM_ID}.{AGENT_BUNDLE_ID}':
        raise ValueError('LPM Vault Agent.app has wrong application-identifier')
    if agent_ent.get('keychain-access-groups') != EXPECTED_AGENT_GROUPS:
        raise ValueError(f'LPM Vault Agent.app keychain-access-groups must be {EXPECTED_AGENT_GROUPS} (.broker first), got {agent_ent.get("keychain-access-groups")}')
    check_runtime_flag('LPM Vault Agent.app', agent)
    if not is_adhoc and not (agent / 'Contents/embedded.provisionprofile').is_file():
        raise ValueError('LPM Vault Agent.app must embed its provisioning profile on Developer ID builds')
    agent_info = plistlib.loads((agent / 'Contents/Info.plist').read_bytes())
    if agent_info.get('CFBundleIdentifier') != AGENT_BUNDLE_ID:
        raise ValueError('LPM Vault Agent.app Info.plist has wrong CFBundleIdentifier')
    if agent_info.get('CFBundleName') != 'LPM Vault Agent':
        raise ValueError('LPM Vault Agent.app Info.plist CFBundleName must be LPM Vault Agent')
    if agent_info.get('LSUIElement') is not True:
        raise ValueError('LPM Vault Agent.app Info.plist must set LSUIElement = true')

    agent_bin = agent / 'Contents/MacOS/LPM Vault Agent'
    otool_out, _ = run_output('otool', '-L', str(agent_bin))
    if 'AppKit.framework' in otool_out:
        raise ValueError('LPM Vault Agent binary must not link AppKit.framework')

    # Relay entitlements, Info.plist & runtime
    relay_ent = read_entitlements(relay)
    check_no_prohibited_entitlements('LPM Vault Relay.xpc', relay_ent)
    if relay_ent != EXPECTED_RELAY_ENTITLEMENTS:
        raise ValueError(f'LPM Vault Relay.xpc entitlements must be exact {EXPECTED_RELAY_ENTITLEMENTS}, got {relay_ent}')
    check_runtime_flag('LPM Vault Relay.xpc', relay)
    relay_info = plistlib.loads((relay / 'Contents/Info.plist').read_bytes())
    if relay_info.get('CFBundleIdentifier') != RELAY_BUNDLE_ID:
        raise ValueError('LPM Vault Relay.xpc Info.plist has wrong CFBundleIdentifier')
    xpc_dict = relay_info.get('XPCService') or {}
    if xpc_dict.get('JoinExistingSession') is not True:
        raise ValueError('LPM Vault Relay.xpc must set XPCService.JoinExistingSession = true')

    # Sparkle components must carry no Keychain groups or debug/cs.allow entitlements
    sparkle = app / 'Contents/Frameworks/Sparkle.framework'
    for component in SPARKLE_COMPONENTS:
        comp_path = sparkle / component
        comp_ent = read_entitlements(comp_path)
        check_no_prohibited_entitlements(f'Sparkle/{component}', comp_ent)
        if 'keychain-access-groups' in comp_ent:
            raise ValueError(f'Sparkle/{component} must not declare keychain-access-groups')

    # Architectures on all three executables
    app_bin = app / 'Contents/MacOS/LPM Vault'
    relay_bin = relay / 'Contents/MacOS/LPM Vault Relay'
    for binary in (app_bin, agent_bin, relay_bin):
        check_architectures(binary, expected_archs)

    if require_notarized_strings:
        check_binary_contains_strings('LPM Vault.app', app_bin, EXPECTED_APP_PEER_REQUIREMENTS)
        check_binary_contains_strings('LPM Vault Agent.app', agent_bin, EXPECTED_AGENT_PEER_REQUIREMENTS)
        check_binary_contains_strings('LPM Vault Relay.xpc', relay_bin, EXPECTED_RELAY_PEER_REQUIREMENTS)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--architectures', default='arm64 x86_64')
    parser.add_argument('--skip-notarized-check', action='store_true')
    args = parser.parse_args()
    try:
        verify_bundle(args.app, args.architectures.split(), require_notarized_strings=not args.skip_notarized_check)
    except ValueError as error:
        sys.exit(f'error: {error}')
    print('Release bundle layout, entitlements, peer requirements, linkage and signatures verified')


if __name__ == '__main__':
    main()
