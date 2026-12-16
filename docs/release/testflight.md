# TestFlight checklist (iPhone and iPad app)

Nothing in this repository uploads a build, creates certificates or profiles,
or invites testers. Every step marked **owner** needs the owner's account and
explicit decision. Read the App Store and GPL-3.0 section of
[distribution.md](distribution.md#app-store-and-testflight-vs-gpl-30) first:
whether to distribute through Apple at all is an open licensing decision.

## 1. Local checks (any Mac with Xcode)

```sh
scripts/release/archive-ios.sh
```

Archives `OpenSidecariOS` in Release for generic iOS from the committed tree and
writes a report (PASS / FAIL / WARN / UNMET) to the log folder. It checks:

- [ ] bundle ID is `<BUNDLE_ID_PREFIX>.ios`, and the prefix is the permanent,
      owned one (a `local.` prefix is fine for development, not for the store)
- [ ] `CFBundleShortVersionString` = `version.txt` (1-3 integers) and
      `CFBundleVersion` = commit count, higher than any build already uploaded
      for that version
- [ ] built with the iOS 26 SDK or later (required since 28 April 2026)
- [ ] `PrivacyInfo.xcprivacy` at the bundle root: no tracking, no tracking
      domains, required-reason APIs declared (UserDefaults CA92.1,
      FileTimestamp C617.1 and 3B52.1); the report flags any other category
      whose APIs the binary references (SystemBootTime, DiskSpace,
      ActiveKeyboards) so someone checks the call sites
- [ ] purpose strings for what the app uses: microphone (live speech), local
      network and Bonjour services, Face ID, add-to-Photos
- [ ] `ITSAppUsesNonExemptEncryption` = NO (TLS through Apple's frameworks only)
- [ ] no App Transport Security exceptions
- [ ] 1024 x 1024 App Store icon in the asset catalog
- [ ] arm64 only, no stray dylibs or executables
- [ ] a local `app-store-connect` export with
      `scripts/release/ExportOptions-AppStoreConnect.template.plist`
      (destination `export`, so nothing is sent, and without
      `-allowProvisioningUpdates`, so nothing is created in the account). With
      a free Personal Team it fails, and the report quotes Xcode: "No profiles
      for '<bundle ID>' were found ... couldn't find any iOS App Store
      provisioning profiles", and App Store Connect answers "No provider
      associated with App Store Connect user" (the Apple account belongs to no
      App Store Connect team).

## 2. Account (owner)

- [ ] Apple Developer Program membership for the team that will publish.
- [ ] Register the App ID (`<prefix>.ios`) under that team; keep the same
      capabilities the app uses today (none beyond the defaults).
- [ ] In App Store Connect, create the app record: platform iOS, name (check
      "Moonlid" is available), primary language, bundle ID, SKU. Decide whether
      the iPad app may run on Apple silicon Macs (on by default).
- [ ] App Privacy answers matching `PrivacyInfo.xcprivacy`: no data collected,
      no tracking.
- [ ] Export compliance: the app uses only exempt encryption (matches
      `ITSAppUsesNonExemptEncryption`).
- [ ] Decide on the GPL-3.0 question (distribution.md) before any build leaves
      the team. If going ahead, add a custom EULA that defers to GPL-3.0 or a
      recorded additional permission from the copyright holders.

## 3. Build and upload (owner)

- [ ] Set `.env` `DEVELOPMENT_TEAM` to the paid team and `BUNDLE_ID_PREFIX` to
      the permanent prefix, then run `scripts/release/archive-ios.sh` again; the
      report should show only the account-related UNMET lines gone.
- [ ] Upload from Xcode: Window > Organizer > the archive > Distribute App >
      TestFlight Internal Only (keeps it off external TestFlight and the App
      Store). Or copy the template, set `teamID`, change `destination` to
      `upload` deliberately and run `xcodebuild -exportArchive` with
      `-allowProvisioningUpdates`.
- [ ] Wait for processing; read the email from App Store Connect for warnings
      (missing purpose strings, privacy manifest reasons, SDK).

## 4. Internal testing (owner)

- [ ] Create an internal group (up to 100 App Store Connect users of the team)
      and add the build. Internal builds need no review. Builds expire after 90
      days.
- [ ] "What to Test": pairing on the same Wi-Fi, Observe then Control with
      consent, live speech (BlackHole on the Mac), closed-lid availability,
      reconnect after Wi-Fi loss, Demo Mode.
- [ ] Testers still pair with a Mac running a Moonlid build of the same
      version (source install or the Mac disk image).

## 5. External testing / App Store (owner, later)

- [ ] Only after the licensing decision. External groups and public links need
      Beta App Review: give review notes for Demo Mode (no Mac needed),
      why `audio` background mode is used (Picture in Picture of the stream),
      and that control of a Mac requires that Mac's explicit consent.

## References

- Distributing your app for beta testing and releases: https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases
- Preparing your app for distribution: https://developer.apple.com/documentation/xcode/preparing-your-app-for-distribution
- Privacy manifest files: https://developer.apple.com/documentation/bundleresources/privacy-manifest-files
- Describing use of required reason API: https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api
- TestFlight overview: https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview
- Add internal testers: https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers
- Upcoming requirements (SDK minimums): https://developer.apple.com/news/upcoming-requirements/
- Membership comparison (free vs paid): https://developer.apple.com/support/compare-memberships/
