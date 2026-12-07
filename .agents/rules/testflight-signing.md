---
description: TestFlight lanes, unattended signing with a throwaway keychain, and setting up a build Mac
paths:
  - "app/MultiSessionAIManager/fastlane/**"
  - "app/MultiSessionAIManager/project.yml"
  - "tests/test_testflight_keychain.rb"
trigger: glob
globs: "app/MultiSessionAIManager/fastlane/**, app/MultiSessionAIManager/project.yml, tests/test_testflight_keychain.rb"
---
# TestFlight lanes and signing

Sources: `app/MultiSessionAIManager/fastlane/Fastfile`, `docs/development.md` (TestFlight,
Fresh Mac setup), `tests/test_testflight_keychain.rb`. Uploads and anything in App Store Connect
need the owner's explicit approval (AGENTS.md section 5).

## What `build_testflight` does, in order

1. It loads the App Store Connect API key from `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_PATH`.
   `ENV.fetch` fails fast if one is missing.
2. It runs `xcodegen generate` so the project matches `project.yml`.
3. It writes `CFBundleVersion` = `YYYYMMDDHHMM`. That number is unique and monotonic, so App Store
   Connect never rejects a duplicate. Never hand-set or reuse a build number.
4. It runs `with_build_keychain` (see below).
5. If the org's Apple Distribution identity isn't already visible, it calls `cert(api_key:)`.
6. It downloads the App Store provisioning profile with the API key into `build/profiles`.
7. It switches the Release configuration to manual signing with that profile
   (`update_code_signing_settings`) and exports `app-store` with `signingStyle: manual`. It doesn't
   ask Xcode to refresh provisioning again, because that can break non-interactive exports on a
   restored Mac.

`project.yml` keeps Release on Automatic signing. The lane forces manual signing only at build
time. If `fastlane beta` ever fails to sign, the comment in `project.yml` names the three Release
lines to restore.

## The throwaway signing keychain

If both files named by `LOCAL_DISTRIBUTION_CERT` and `LOCAL_DISTRIBUTION_KEY` are present in
`app/MultiSessionAIManager/`, each build does the following:

- It takes an exclusive non-blocking `flock` on `~/Library/Keychains/.msam-build-signing.lock`. A
  second build fails with "Another MSAM build is using the signing keychain".
- It snapshots the user keychain search list, creates a keychain with a random password under
  `/private/tmp`, and copies Apple's WWDR intermediates in from the login and System keychains.
- It imports the certificate and key (the `.p12` is an unencrypted PEM despite its name), sets the
  key partition list, and checks that an "Apple Distribution" identity is valid.
- It makes that keychain the searched and default keychain while it signs.
- In `ensure`, with signals deferred, it restores the login keychain as default and restores the
  original search list. It tries both even if one fails and never masks the build's own error.

With the two files in place, the lane never needs the login keychain, which is why builds work
over SSH. If the files are absent, the lane falls back to whatever identity is installed in the
user's keychains, and a build started over SSH cannot unlock the login keychain.

After any change to `with_build_keychain` or the lane, run `ruby tests/test_testflight_keychain.rb`
on a Mac (the lane uses `/private/tmp`). It evaluates the real Fastfile with `security` and Apple
actions mocked, and checks six scenarios: success, build failure, setup failure, SIGTERM, a failed
restore, and a second build blocked by the lock.

## Upload checks

`upload_testflight` and `beta` call `verify_host_resources`. Every file matching `Resources/msam-*`
must be in the IPA's app bundle with the same SHA-256 as the source. A new host script is therefore
checked automatically, and it must be in the app target's sources (the `Resources` path in
`project.yml`).

## Setting up or retiring a build Mac

- Install full Xcode 26+ (Command Line Tools alone cannot build the app). Then run
  `xcode-select --switch`, `xcodebuild -license accept`, `-runFirstLaunch` and
  `-downloadComponent MetalToolchain`, and install an iOS simulator runtime with
  `xcodebuild -downloadPlatform iOS`.
- Run `brew install fastlane xcodegen`.
- Put the three `ASC_*` exports in `~/.appstoreconnect/env` and the `.p8` in
  `~/.appstoreconnect/private_keys/`. Set modes to 700 on the folders and 600 on the files. Apple
  lets you download a `.p8` only once; if it is lost, create a new key rather than looking for one.
- Restore the distribution certificate **and its private key** as the two files above. A `.cer`
  alone has no private key. If no valid identity appears, install Apple's WWDR G3 intermediate into
  the signing keychain and keep Apple's default trust settings.
- To retire a Mac, delete `~/.appstoreconnect`, the two signing files and the clone. The clone's
  `build/` folder holds signed IPAs and the provisioning profile.

## Gotchas

- In a sandbox that injects `GIT_CONFIG_*` variables, SwiftPM cannot resolve the Citadel /
  swift-nio-ssh fork. Prefix the lane with
  `env -u GIT_CONFIG_COUNT -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0`.
- `cert(api_key:)` auth flags belong in `xcargs`, not `export_xcargs`.
- On a device, an in-place upgrade fails if the installed build was signed by a different team.
  Delete the app first.
- Never print the contents of the env file, the `.p8`, or the signing files, and never paste key or
  issuer IDs into code, docs or chat.
