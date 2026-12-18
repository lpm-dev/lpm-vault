# Signed releases and updates

LPM Vault uses Sparkle 2.10.0 for direct macOS updates. The app supports macOS 14 or later on Apple silicon and Intel.

## Public addresses

| Address | Purpose |
| --- | --- |
| `https://vault.lpm.dev/` | Product page |
| `https://vault.lpm.dev/download` | Current DMG installer |
| `https://vault.lpm.dev/releases/vVERSION/FILENAME` | Immutable release artifact |
| `https://vault.lpm.dev/updates/appcast.xml` | Signed Sparkle feed |

Coolify serves the website from `web/Dockerfile`, with the repository root as the build context. The container listens on port 8080. Its health endpoint is `/health`.

For an initial website deployment from an open pull request, disable automatic deployment and pin a commit that passed CI. After the approved merge, select `main`, clear the commit pin, and enable automatic deployment.

Cloudflare routes `vault.lpm.dev` to the Coolify server. Coolify must have the domain `https://vault.lpm.dev` and a valid origin certificate.

The download routes redirect to public GitHub release assets. The repository must be public before downloads can work without authentication. No GitHub token belongs in the app or website.

GitHub release immutability protects each published version. The current installer and feed use uncached redirects. Published releases contain all assets before they become visible.

## Netlify OAuth app

LPM Vault connects Netlify through the Registry, as it connects Vercel. The Mac starts the connection on the Registry with a one-time key, the person approves the OAuth application on Netlify, and Netlify returns the browser to the Registry with a code. The Registry exchanges the code with the application's client secret, encrypts the token to the Mac's key and sends the browser back to the Mac, which collects it. The token never reaches the browser, and the Registry keeps it only encrypted.

The **LPM Vault** OAuth application is registered in a Netlify account's **User settings → Applications → OAuth applications**. Netlify ties the application to that user, so keep the account. Its redirect URI is `https://lpm.dev/api/vault/platforms/netlify/callback`. The Registry reads its client ID and secret from `NETLIFY_OAUTH_CLIENT_ID` and `NETLIFY_OAUTH_CLIENT_SECRET`; neither belongs in the app or the website. Without them, the app reports that connecting Netlify isn't available. A local Registry needs its own application whose redirect URI is `http://localhost:3000/api/vault/platforms/netlify/callback`.

## Signing boundaries

The following identifiers remain stable across updates:

| Item | Value |
| --- | --- |
| Apple team | `823S8YKMRW` |
| Vault bundle | `dev.lpm.vault` |
| CLI bundle | `dev.lpm.cli` |
| Shared Keychain group | `823S8YKMRW.dev.lpm.vault.shared` |
| Vault-only Keychain group | `823S8YKMRW.dev.lpm.vault` |

Vault and the official CLI use the same narrow Keychain group. Their separate Developer ID profiles authorize their respective application identifiers. Vault also keeps its publish destinations and history, and the access tokens of the platforms it publishes to, in the group named by its own application identifier, which macOS grants it without a `keychain-access-groups` entry and the CLI's identifier can't reach. These items stay on the Mac and never sync. Sparkle helpers receive no Keychain group entitlement.

Public source code and a copied entitlement file cannot grant access to this group. Apple validates the signature and provisioning profile. Source builds need their own identity and storage contract.

The app requires a signed feed and verifies each archive before extraction. The feed uses a signed DMG enclosure. A separate universal ZIP supports manual distribution.

Background update checks start enabled (`SUEnableAutomaticChecks`), so Sparkle doesn't ask for permission first. Automatic downloads and installs start disabled (`SUAutomaticallyUpdate`). **Settings → Updates** changes both. The application menu provides **Check for Updates…**. Debug builds disable production updates.

When Sparkle offers a new version, **Update available** appears beside **Lock**. The button opens the current update window. The reminder clears when the update session ends, including after **Skip This Version** or **Remind Me Later**.

## Existing credential gap and migration

Earlier auth queries used the `lpm-cli` service without selecting the shared Data Protection Keychain group. Matching service names did not provide the intended access boundary.

Vault and CLI now select the Data Protection Keychain and the exact shared group. They disable synchronization for these credentials. New credentials use `WhenUnlockedThisDeviceOnly` accessibility.

Migration runs under the existing cross-process credential lock:

1. Read the older credential only when its authority names the older Keychain backend.
2. Compare its SHA-256 digest with the authority record.
3. Write the shared credential and read it back.
4. Save `shared_keychain` authority with `legacy_keychain_cleanup_pending` enabled.
5. Delete the older credential.
6. Clear the cleanup marker.

A failed copy preserves the old authority. A failed cleanup preserves the shared authority and retries later. It never imports an old credential after authority switches.

Older clients reject `shared_keychain` authority. Keep Vault and CLI current after migration. A credential without valid authority requires a new login. Vault does not read the CLI encrypted-file fallback.

## GitHub configuration

The release and verification workflows read these secrets from the `release` environment:

| Secret | Content |
| --- | --- |
| `APPLE_DEVELOPER_ID_P12_BASE64` | Base64 Developer ID Application export, including its private key |
| `APPLE_DEVELOPER_ID_P12_PASSWORD` | Export password |
| `APPLE_VAULT_PROVISIONING_PROFILE_BASE64` | Base64 Vault Developer ID profile |
| `APPLE_VAULT_AGENT_PROVISIONING_PROFILE_BASE64` | Base64 Vault Agent Developer ID profile (with shared + broker Keychain groups) |
| `APPLE_NOTARY_KEY_BASE64` | Base64 Apple API private key |
| `APPLE_NOTARY_KEY_ID` | Apple API key identifier |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect issuer UUID |
| `SPARKLE_PRIVATE_KEY` | Dedicated Sparkle EdDSA private key |
| `IMMUTABLE_RELEASES_READ_TOKEN` | Fine-grained token for `lpm-dev/lpm-vault`, with repository **Administration: read** permission |

The immutable-release settings API requires **Administration: read** permission.
The built-in `GITHUB_TOKEN` cannot receive this permission.
Publication uses `GITHUB_TOKEN` with **Contents: write** permission.
The script passes the separate read credential only to the settings request.
Other subprocesses do not receive that credential.

Only `main` can use the `release` environment (**Settings → Environments → release → Deployment branches and tags**), and administrators can't bypass that rule.
A workflow on any other branch, a pull request or a tag therefore never sees the signing or Sparkle keys.
Keep these secrets in the environment, not at the repository level, where every branch's workflows can read them.
A repository secret with the same name stays readable to every branch even after the environment holds its own copy, because the environment's copy only takes precedence in its own jobs.
After you set or replace a secret in the environment, check **Settings → Secrets and variables → Actions** and delete any repository copy.

To set up the environment:

1. Create the `release` environment.
2. Under **Deployment branches and tags**, choose **Selected branches and tags** and add one **Branch** rule, `main`. Add no tag rules. **Protected branches only** would also admit any other protected branch.
3. Turn off the option that lets administrators bypass the environment's rules.
4. Add every secret in the table above.
5. Delete the repository copies of those secrets.

### Configure the settings credential

1. Open [fine-grained token creation](https://github.com/settings/personal-access-tokens/new) with the `tolgaergin` account.
2. Set the resource owner to `lpm-dev`.
3. Select **Only select repositories** and choose `lpm-vault`.
4. Add repository **Administration: read** permission.
5. Leave other permissions disabled, except the automatic **Metadata: read** permission.
6. Select an expiration that complies with the organization policy.
7. Create the token and complete any required organization approval.
8. Save the token as the `release` environment secret `IMMUTABLE_RELEASES_READ_TOKEN`.
9. Record the expiration and replace the secret before that date.

The account that creates the token must have repository administration access.
A pending, expired, or incorrectly scoped token stops the preflight before signing.
Keep the token out of issue reports, pull requests, and diagnostic logs.

### Signing credentials

Keep a secure backup of the signing keys. The local Sparkle account is `dev.lpm.vault.sparkle`. The public key is committed in `Info.plist` and verified during packaging.

The build runner imports the Developer ID export into a temporary Keychain. Cleanup restores the original search list and deletes the temporary signing files. Coolify needs no signing secrets.

## Publish a release

### Verify credentials before publication

The **Verify signed release** workflow first verifies publication readiness with the same settings request as production.
It requires a public repository, enabled immutable releases, and the read credential.
It then uses the signing secrets to build and notarize test installers without publication.

For private repository setup, select the workflow's **signing_only** input.
This mode verifies signing without the publication preflight.
It does not prove that production publication can succeed.

For a settings check without signing, use the preflight command:

```bash
python3 LPMVault/Scripts/ci-release.py --preflight-only
```

This command requires `GITHUB_REPOSITORY`, `GH_TOKEN`, and `IMMUTABLE_RELEASES_READ_TOKEN` in the environment.
It does not create a release or use the Apple signing secrets.

Run **Verify signed release** from `main` with a test version and build number:

```bash
gh workflow run verify-release.yml --ref main -f version=1.0.0 -f build=3
```

It runs the full CI gates before signing. It does not start the production release workflow or create a GitHub release.
It runs only from `main`, because only `main` can use the `release` environment. Check a signing change on a branch with a local build before it merges.

Download the `vault-verified-installers` workflow artifact for local testing. GitHub retains it for seven days. It contains installers, checksums, the signed feed, and the release manifest. Signing credentials and diagnostic logs are excluded.

GitHub cannot return saved secret values to a local build. A local build uses an installed Developer ID identity and a valid local notarization profile or API key.

### Publish verified artifacts

1. Update `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`.
2. Increase both values beyond the latest published release.
3. Run `xcodegen generate --spec LPMVault/project.yml` from the repository root.
4. Submit the change through a pull request. Include user-facing highlights and any upgrade instructions in its description.
5. After the pull request passes CI and receives merge approval, merge it.
6. Run the **Signed release** workflow from `main` with the new version:
   ```bash
   gh workflow run release.yml --ref main -f version=MAJOR.MINOR.PATCH
   ```
7. Wait for the release workflow to publish all verified artifacts successfully.
8. Edit the GitHub release description. Add reviewed highlights and upgrade instructions above the generated pull request list.
9. Verify that the published description contains the guidance and retains the generated list.

A run without a version publishes a nightly, as the schedule does.
The run builds the commit `main` pointed at when you started it, even if `main` moves before a runner picks the run up. Merge nothing else between the version change and the run, and check the run's commit.
To recover a failed stable release, rerun that run instead of starting a new one.
The run starts the CI gates again. The release job runs only from `main`, with a public repository and immutable releases.
It refuses a version that differs from the project's.
After signing, it creates the `vMAJOR.MINOR.PATCH` tag at the commit it built, creates the release on that tag, checks the tag again and publishes the release.
After publication, the job verifies that the tag points at that commit, and checks the published state and immutable protection through the release API.
If this verification fails, inspect the published release before recovery.

The job signs every Sparkle component, signs Vault, notarizes the app, staples its ticket, and verifies Gatekeeper acceptance. It repeats notarization for the DMG. It then generates and verifies the signed feed and archive signatures.

Apple's timestamp, notarization and ticket services sometimes drop a connection. The ticket service, CloudKit, can drop most requests for minutes at a time. The release keeps trying each timestamped signature and each ticket request for about 10 minutes: it waits 5 seconds, then 20, then 30 between tries. It tries a notarization upload up to 4 times and the notary authentication check up to 3 times. It fails only when an outage outlasts these tries. Each retry appears as a warning in the job's log. A notarization upload whose response is lost leaves an extra submission in Apple's history.

The workflow publishes these assets together:

- `LPM-Vault-VERSION.dmg`
- `LPM-Vault-VERSION-macos-universal.zip`
- `LPM-Vault.dmg`
- `appcast.xml`
- `checksums.txt`
- `release-manifest.json`

GitHub generates release notes from merged pull requests.
The categories in [`.github/release.yml`](../.github/release.yml) use the primary labels described in [CONTRIBUTING.md](../CONTRIBUTING.md).
Before releasing, verify that merged pull requests have the correct labels and that their titles describe the changes.
Prepare migration requirements in the release preparation pull request before publication.
Generated notes include pull request titles and links, but not their descriptions.
Copy the reviewed guidance into the published release description through **Releases → Edit**.
Immutable releases protect published assets. Their descriptions remain editable.

If publication stops with a draft release, inspect its assets before recovery. The workflow refuses to replace an existing release. Published immutable assets cannot be replaced.

Never push, move or delete a `v*` tag by hand. A tag of the release's version at another commit stops the release until you delete it: before signing, before any draft if it appears during signing, or with the draft left in place if it moves after the workflow created it. A tag at the built commit, left by an earlier attempt, is reused.
A tag ruleset may block updating and deleting `v*` tags, but must not restrict creating them: the workflow creates each tag with its own token.

Every release that enters the update feed must have its tag on the commit it was built from. If the latest release of a channel fails that check, every later run stops at it, because the tag of an immutable release can't be moved. Delete that release, so the previous one is the latest of its channel again, and publish a new version.

Release runs wait for one another, and GitHub keeps only one waiting run. A later run, such as the scheduled nightly, replaces a run that is still waiting. If your stable run shows as cancelled before it started, run it again.

## Local verification

From the repository root:

```bash
swift test --package-path LPMVault --disable-automatic-resolution -Xswiftc -warnings-as-errors
bash LPMVault/Scripts/Tests/release-tooling-tests.sh
python3 -m unittest discover -s LPMVault/Scripts/Tests -p 'test_*.py'
node --test web/tests/test_analytics.cjs
python3 web/tests/test_routes.py
```

Run the universal bundle and nested-signing checks in [CONTRIBUTING.md](../CONTRIBUTING.md) before a release.
The [CI workflow](../.github/workflows/ci.yml) defines the complete required gate.

The signed interoperability test uses temporary accounts and the production Swift and Rust Keychain implementations:

```bash
export LPM_VAULT_PROVISIONING_PROFILE=/path/to/Vault.provisionprofile
export LPM_CLI_PROVISIONING_PROFILE=/path/to/CLI.provisionprofile
export CARGO_TARGET_DIR=/tmp/lpm-auth-interop-target
bash LPMVault/Scripts/Tests/signed-auth-interop.sh /path/to/rust-client
```

Rust writes a temporary credential. Swift reads and replaces it. Rust reads the replacement and deletes the test items.

For local release artifacts, configure notarization and run:

```bash
xcrun notarytool store-credentials lpm-vault-notary \
  --key /path/to/AuthKey.p8 --key-id YOUR_KEY_ID --issuer YOUR_ISSUER_UUID
export LPM_VAULT_PROVISIONING_PROFILE=/path/to/Vault.provisionprofile
export LPM_VAULT_AGENT_PROVISIONING_PROFILE=/path/to/VaultAgent.provisionprofile
export NOTARYTOOL_PROFILE=lpm-vault-notary
bash LPMVault/release-app.sh --version 1.0.0 --build 1
bash LPMVault/Scripts/fetch-sparkle-tools.sh /tmp/vault-sparkle-tools
bash LPMVault/Scripts/generate-appcast.sh LPMVault/release/LPM-Vault-1.0.0+1 /tmp/vault-sparkle-tools
```

Local scripts submit artifacts to Apple for notarization. They do not publish a GitHub release.

If an older profile fails authentication after an update, use a distinct profile name and verify it with `notarytool history`.

## First public release dependencies

The initial rollout requires verified signing credentials, public repository visibility, and the first notarized release. A product-page deployment alone does not make an installer available.

Before public launch, install the DMG on a clean Mac and verify Keychain access with the matching signed CLI. Then verify an update between two notarized builds through the public feed. This final end-to-end check needs two published release artifacts.
