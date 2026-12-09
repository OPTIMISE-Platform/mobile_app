# Releases and versioning

How a commit becomes a build, a tag and a GitHub release, and where the version
comes from. The short version: the branch decides the channel, the tags and
commits decide the version, and nothing in the tree is bumped by hand.

## Scope

Covers `.github/workflows/android-release.yml`, the scripts
`.github/scripts/release-version.sh` and `.github/scripts/play-upload.py` it
calls, the iOS build it runs next to the APK, the release topics the app
subscribes to, and the Google Play build. Not about the
signing material itself — the keystore, `key.properties` and the iOS
certificate and profile are reconstructed from repository secrets at build
time and exist nowhere in the tree.

## The branch decides the channel

| Push to | Result |
|---|---|
| `dev` | APK and ad hoc IPA, tag `0.1.0-dev.3+412`, GitHub release with `prerelease: true`; App Bundle to the Play internal test |
| `master` | APK and ad hoc IPA, tag `0.1.0+420`, GitHub release marked latest; App Bundle to the Play closed test `Main/Master` |
| pull requests | `checks.yml`: analyzer, `flutter test`, the versioning script's tests |

On `dev` and `master`, the release workflow runs `checks.yml` as its first job
and goes on only when it passes:

```
checks ─▶ version ─┬─▶ build-apk (APK) ───────────────┬─▶ publish (GitHub release, notification)
                   ├─▶ build-ios (IPA, install manifest) ┘
                   └─▶ play (App Bundle, Google Play track)
```

Every job sets up Flutter through `.github/actions/setup-flutter`, which takes
the version from `environment.flutter` in `pubspec.yaml` and writes `.env`.
`publish` creates the release as a draft with all assets and publishes it
afterwards, so a visible release always has the APK, the IPA and the manifest.
It needs both builds: a failed iOS build holds up the Android release until
"Re-run failed jobs" succeeds.

A failing check therefore reserves no tag and uses up no build number.

A merge from `dev` to `master` builds and releases on its own, with a new build
number, so stable users get an update. Prerelease users get it too, because its
build number is higher than every prerelease before it.

`workflow_dispatch` on any other branch does nothing, and a run on a commit that
already carries a tag of its channel is skipped.

## The version comes from the tags

`release-version.sh` computes three things:

- **Build number**: the highest `+N` of all tags plus one. It is the Android
  `versionCode` and what the in-app updater compares
  (`lib/services/app_update.dart`), so it has to grow across both channels.
  The `version` job runs one at a time and pushes the tag right away, which
  reserves the number before the ten-minute build starts.
- **Version**: the last stable tag, raised by the Conventional Commits since
  then — `fix` and everything else raise the patch, `feat` the minor, `!` or a
  `BREAKING CHANGE:` footer the major. Below 1.0 a breaking change raises the
  minor. Without a stable tag of this scheme yet, it is `0.1.0`; the older
  `0.0.N+N` tags are ignored as a baseline because most of them were
  prereleases.
- **Prerelease suffix**: `-dev.K`, counting up per target version.

The tag is `<version>+<build>`, and the workflow passes the parts to
`flutter build --build-name --build-number`. The app reads them back from the
installed package (`lib/shared/app_version.dart`), not from `.env`. The
`version:` in `pubspec.yaml` is a placeholder for local builds and stays as it
is.

## When a run fails

A failure in `checks` ends the run before any tag exists; fix it and push
again. The tag exists from the moment the `version` job is done, so:

- **Build or notification failed**: use "Re-run failed jobs". It keeps the
  reserved version. `publish` leaves a published release alone and replaces a
  draft left by a failed attempt.
- **"Re-run all jobs" does nothing**: the commit already carries its tag and is
  skipped. To start over with a new number, delete the tag first.
- **A tag without a release** still counts. Its build number is used up, and a
  stable one is the baseline for the next version.

## iOS

The `build-ios` job builds an ad hoc IPA and a `manifest.plist` for installing
it over the air, next to the Android build. `publish` attaches both to the
release as `mobile_app.ipa` and `manifest.plist`.

The iOS version is the tag's version without `-dev.K`, since
`CFBundleShortVersionString` only takes numbers; the build number is the same
as on Android.

Signing comes from three secrets: `IOS_P12` (distribution certificate with its
key, base64), `IOS_P12_PASSWORD`, and `IOS_PROVISIONING_PROFILE` (the ad hoc
profile, base64). The Xcode project names the profile `optimise_25`, so a
renewed profile has to keep that name. An ad hoc build only installs on the
devices listed in the profile; adding a device means a new profile and a new
`IOS_PROVISIONING_PROFILE`.

An iPhone installs a release by opening
`itms-services://?action=download-manifest&url=<manifest asset URL, percent-encoded>`.
The app does this from its update dialog (`AppUpdater.showUpdateDialog`); iOS
then asks, downloads and replaces the app itself. The asset URLs redirect to
`release-assets.githubusercontent.com`, which the installer follows for both
files, so nothing besides GitHub has to serve them.

A local build uses the same export options:

```bash
flutter build ipa --release --no-tree-shake-icons --build-name 0.2.0 --build-number 422 --export-options-plist ios/ExportOptions-adhoc.plist
```

## Release topics

Both release kinds send a `release_info` message over Firebase Cloud Messaging.
The app subscribes every Android install to `android` and, while "Get
Pre-Releases" is on, to `android-prerelease` (`NotificationMixin.syncReleaseTopics`).

Stable releases go to `android`. Prereleases go to the topic in
`PRERELEASE_TOPIC` at the top of the workflow, which is still `android`: builds
from before the prerelease topic existed listen on nothing else. Switching it to
`android-prerelease` stops prerelease notices from reaching stable users, and
is safe once the installed base carries the subscription.

## Google Play

A Play build is the same app with `DISTRIBUTOR=play` in `.env` instead of the
`DISTRIBUTOR=github` the workflow writes. Every value other than `github`
leaves out two things:

- the in-app updater with its release topics and the "Get Pre-Releases" switch
  (`AppUpdater.updateSupported`);
- `REQUEST_INSTALL_PACKAGES`, which `android/app/build.gradle.kts` merges from
  `android/app/src/github/AndroidManifest.xml` only for `github`.

Google Play does not allow an app to update itself, and rejects the permission
when it serves that purpose. A local build without `DISTRIBUTOR` set is
therefore already a Play build.

### Tracks

The `play` job builds the App Bundle with the version of the run and rolls it
out with `play-upload.py`:

| Push to | Play track | Review |
|---|---|---|
| `dev` | internal test (`internal`) | none, on devices within minutes |
| `master` | closed test `Main/Master` | by Google before testers get it |

Play gives each device the highest version code of all tracks its account is
a tester in. Internal testers therefore get dev and master builds, the closed
test only master builds; the tester lists take the place of the "Get
Pre-Releases" switch.

Being on a tester list is not enough: each tester accepts the invitation once
per track, with the Google account the Play Store on the device uses, through
the track's opt-in link ("Copy link" on the track's Testers tab). Internal and
closed tests have separate links. An account that accepted only the closed
test gets master builds and never a dev build, while the console shows the
tester as listed. After a late opt-in the Play Store on the device keeps the
old tester state: clearing its cache is not enough, clearing its storage
("Clear data") makes it offer the update.

The job does not hold up the GitHub release, and a
re-run assigns a bundle that was already uploaded instead of uploading it
again. The upload replaces the releases on the track with this one and rolls
it out to all testers of the track; on the closed test that starts the review.
Where Play does not send changes for review on its own, for example after a
rejected update, the release is saved without review and the job warns; it
then has to be sent for review in the Play Console. A version code below the
one already on the track is refused, since no tester could update to it.

### Access

The job signs in as a service account of the Google Cloud project
`optimise-mobile-app`, the Firebase project of the app, with the Google Play
Android Developer API enabled. Its JSON key is the repository secret
`PLAY_SERVICE_ACCOUNT`. Without it the job ends after a notice and the run
stays green, so the workflow works before the account exists; a deleted or
renamed secret shows only as that notice. The account needs no IAM role in the project; in the Play
Console, an admin invites its e-mail under "Users and permissions" with the
permission to release to testing tracks for this app.

### Local build and upload

A local build takes the version of a tag, here with the Flutter version from
`.fvmrc`:

```bash
fvm flutter build appbundle --release --no-tree-shake-icons --build-name 0.3.0-dev.27 --build-number 478
```

`play-upload.py` also runs locally, with a personal access token instead of
the key: an OAuth client of type "Desktop app" in the project, then

```bash
gcloud auth application-default login --client-id-file=client.json \
  --scopes=https://www.googleapis.com/auth/androidpublisher,https://www.googleapis.com/auth/cloud-platform
PLAY_ACCESS_TOKEN=$(gcloud auth application-default print-access-token) \
  .github/scripts/play-upload.py build/app/outputs/bundle/release/app-release.aab internal 478 "478 (0.3.0-dev.27)"
```

A build number used locally has to be reserved with a tag first, as
`0.3.0-dev.27+478` was, or the next run of the workflow takes it as well and
Play rejects that upload.

### Signing

Play App Signing signs with the key from `sepl.keystore`, uploaded once, so a
Play install and a GitHub APK carry the same signature and install over each
other. Play signs with it since the key upgrade on 2026-12-01, and only
bundles uploaded after that; the bundles 476 and 477 carry Google's earlier
key and do not install over a GitHub APK.

Play accepts each `versionCode` once. Taking it from a tag keeps it unique
across both channels.

## Keeping the Flutter version in step

The SDK version is pinned in five places, and they have drifted apart before:

- `.fvmrc`
- `pubspec.yaml` (`environment: flutter:`)
- `.vscode/settings.json` (`dart.flutterSdkPath`, rewritten by `fvm use`)
- the `flutter-version` inputs in both workflows (the release workflow has three)

A CI version older than what `pubspec.yaml` requires fails in `flutter pub get`,
which is why the workflows carry a comment at that input.
