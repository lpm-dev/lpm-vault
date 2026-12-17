import argparse
import base64
import json
import os
import re
import secrets
import shlex
import subprocess
from pathlib import Path
import release_channels

PROJECT = "LPMVault/LPMVault.xcodeproj/project.pbxproj"


def subprocess_environment(environment=None):
    result = dict(os.environ if environment is None else environment)
    result.pop("IMMUTABLE_RELEASES_READ_TOKEN", None)
    return result


def run(*args, **kwargs):
    kwargs["env"] = subprocess_environment(kwargs.get("env"))
    result = subprocess.run(args, check=False, **kwargs)
    if result.returncode:
        raise RuntimeError(f"{args[0]} failed with status {result.returncode}")
    return result


def output(*args, env=None):
    try:
        return subprocess.check_output(args, text=True, env=subprocess_environment(env)).strip()
    except subprocess.CalledProcessError as error:
        raise RuntimeError(f"{args[0]} failed with status {error.returncode}") from None


def repository_preflight(repository):
    repo = json.loads(output("gh", "api", f"repos/{repository}"))
    if repo.get("private") is not False:
        raise ValueError("Public update downloads require a public repository")
    token = os.environ.get("IMMUTABLE_RELEASES_READ_TOKEN", "").strip()
    if not token:
        raise ValueError("Missing IMMUTABLE_RELEASES_READ_TOKEN; configure a repository-scoped Administration: read credential")
    environment = subprocess_environment()
    environment["GH_TOKEN"] = token
    try:
        settings = json.loads(output("gh", "api", f"repos/{repository}/immutable-releases", env=environment))
    except RuntimeError:
        raise RuntimeError("Immutable-release preflight failed; check IMMUTABLE_RELEASES_READ_TOKEN access, expiry, and Administration: read permission") from None
    if settings.get("enabled") is not True:
        raise ValueError("Enable immutable releases before publishing")
    print(f"Publication preflight passed for {repository}")


def stable_version(value):
    if not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", value):
        raise ValueError("--version takes MAJOR.MINOR.PATCH without a leading v")
    return value


def main(argv=None):
    parser = argparse.ArgumentParser(description="Build a signed release or verify signing without publication")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--verify-only', action='store_true')
    modes.add_argument('--preflight-only', action='store_true')
    modes.add_argument('--check-version', metavar='VERSION',
                       help='Check a stable version against the project without network access; empty means a nightly')
    parser.add_argument('--signing-only', action='store_true')
    parser.add_argument('--version')
    parser.add_argument('--build')
    parser.add_argument('--channel', choices=['stable', 'nightly'], default='stable')
    args = parser.parse_args(argv)
    if args.check_version is not None:
        if args.version or args.build or args.signing_only or args.channel != 'stable':
            parser.error('--check-version takes no other options')
        if args.check_version:
            version = stable_version(args.check_version)
            release_channels.check_stable_version(version, Path(PROJECT).read_text())
            print(f"Stable release {version} matches the project's version")
        else:
            print("No version given: this run publishes a nightly")
        return
    if args.channel == 'nightly' and (args.verify_only or args.preflight_only or args.signing_only):
        parser.error('Verification modes use the stable channel')
    if args.signing_only and not args.verify_only:
        parser.error('--signing-only requires --verify-only')
    if args.verify_only:
        if not args.version or not args.build:
            parser.error('--verify-only requires --version and --build')
        version = stable_version(args.version)
        if not re.fullmatch(r'[1-9][0-9]{0,3}(\.(0|[1-9][0-9]?)){0,2}', args.build):
            raise ValueError('Invalid verification build number')
        if not args.signing_only:
            repository_preflight(os.environ["GITHUB_REPOSITORY"])
        sign_release(version, args.build)
        return
    if args.build:
        parser.error('--build is only available with --verify-only')
    if args.preflight_only:
        if args.version:
            parser.error('--version is not available with --preflight-only')
        repository_preflight(os.environ["GITHUB_REPOSITORY"])
        return
    if args.channel == 'nightly':
        if args.version:
            parser.error('A nightly takes its version from the project; --version names a stable release')
        tag = None
    else:
        if not args.version:
            parser.error('A stable release needs --version MAJOR.MINOR.PATCH')
        tag = 'v' + stable_version(args.version)
    repository = os.environ["GITHUB_REPOSITORY"]
    run("git", "fetch", "origin", "main")
    run("git", "merge-base", "--is-ancestor", "HEAD", "origin/main")
    repository_preflight(repository)
    project = Path(PROJECT).read_text()
    release_channels.publish(repository, args.channel, tag, project, run, output, sign_release, subprocess_environment())


def sign_release(version, build, metadata=None):
    required = ["APPLE_DEVELOPER_ID_P12_BASE64", "APPLE_DEVELOPER_ID_P12_PASSWORD",
                "APPLE_VAULT_PROVISIONING_PROFILE_BASE64", "APPLE_VAULT_AGENT_PROVISIONING_PROFILE_BASE64",
                "APPLE_NOTARY_KEY_BASE64",
                "APPLE_NOTARY_KEY_ID", "APPLE_NOTARY_ISSUER_ID", "SPARKLE_PRIVATE_KEY"]
    for name in required:
        if not os.environ.get(name):
            raise ValueError(f"Missing Actions secret: {name}")
    directory = Path(os.environ["RUNNER_TEMP"]) / "vault-signing"
    directory.mkdir(mode=0o700)
    keychain = directory / "release.keychain-db"
    original_search = shlex.split(output("security", "list-keychains", "-d", "user"))
    try:
        paths = {}
        for name, filename in [("APPLE_DEVELOPER_ID_P12_BASE64", "identity.p12"),
                               ("APPLE_VAULT_PROVISIONING_PROFILE_BASE64", "vault.provisionprofile"),
                               ("APPLE_VAULT_AGENT_PROVISIONING_PROFILE_BASE64", "vault-agent.provisionprofile"),
                               ("APPLE_NOTARY_KEY_BASE64", "notary.p8")]:
            paths[name] = directory / filename
            paths[name].write_bytes(base64.b64decode(os.environ[name], validate=True))
            paths[name].chmod(0o600)
        password = secrets.token_urlsafe(32)
        run("security", "create-keychain", "-p", password, str(keychain))
        run("security", "set-keychain-settings", "-lut", "21600", str(keychain))
        run("security", "unlock-keychain", "-p", password, str(keychain))
        run("security", "import", str(paths[required[0]]), "-k", str(keychain),
            "-P", os.environ["APPLE_DEVELOPER_ID_P12_PASSWORD"], "-T", "/usr/bin/codesign", "-T", "/usr/bin/security")
        run("security", "list-keychains", "-d", "user", "-s", str(keychain), *original_search)
        run("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", password, str(keychain), stdout=subprocess.DEVNULL)
        environment = os.environ.copy()
        metadata = metadata or dict(channel='stable', releaseVersion=version, releaseDate='', sourceCommit='')
        for key, field in [('LPM_VAULT_RELEASE_CHANNEL', 'channel'), ('LPM_VAULT_RELEASE_VERSION', 'releaseVersion'),
                           ('LPM_VAULT_RELEASE_DATE', 'releaseDate'), ('LPM_VAULT_RELEASE_COMMIT', 'sourceCommit')]:
            environment[key] = metadata[field]
        environment["LPM_VAULT_PROVISIONING_PROFILE"] = str(paths["APPLE_VAULT_PROVISIONING_PROFILE_BASE64"])
        environment["LPM_VAULT_AGENT_PROVISIONING_PROFILE"] = str(paths["APPLE_VAULT_AGENT_PROVISIONING_PROFILE_BASE64"])
        environment["APPLE_NOTARY_KEY_PATH"] = str(paths["APPLE_NOTARY_KEY_BASE64"])
        run("bash", "LPMVault/release-app.sh", "--version", version, "--build", build,
            "--output-dir", "release-output", env=environment)
        run("bash", "LPMVault/Scripts/fetch-sparkle-tools.sh", str(directory / "sparkle"))
        run("bash", "LPMVault/Scripts/generate-appcast.sh", "release-output", str(directory / "sparkle"))
    finally:
        run("security", "list-keychains", "-d", "user", "-s", *original_search)
        subprocess.run(["security", "delete-keychain", str(keychain)], check=False, env=subprocess_environment())
        for path in directory.glob("*"):
            if path.is_file():
                path.unlink()


if __name__ == "__main__":
    main()
