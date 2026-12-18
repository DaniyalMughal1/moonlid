# Handoff: Camera Trackpad (desk contact → trackpad gestures)

Branch: `feat/ios-desk-contact-lab`. Experimental, iPhone-only, local preview.
User-facing description: README → "Camera Trackpad Test".

## Build and test locally in Xcode

1. Create `.env` in the repo root (gitignored):
   ```
   DEVELOPMENT_TEAM=YOURTEAMID
   BUNDLE_ID_PREFIX=com.yourname.moonlid
   ```
   `scripts/install.sh --check` reports what else is missing.
2. `./generate.sh` (needs `xcodegen`) → produces `MeowDisplay.xcodeproj`.
3. Unit tests: open the project, select the **OpenSidecarMac** scheme, Product → Test
   (⌘U). The trackpad logic lives in `MacTests/DeskTrackpadTests.swift` and
   `MacTests/DeskContactTests.swift`. Or from the shell:
   `xcodebuild test -project MeowDisplay.xcodeproj -scheme OpenSidecarMac -only-testing:OpenSidecarMacTests/DeskTrackpadTests`
4. On device: build the **OpenSidecariOS** scheme to an iPhone with a front TrueDepth
   camera (the simulator has no depth camera). In the app: Settings & Help → Input →
   **Camera Trackpad Test** → Start Camera → **Pointer** view. No Mac or pairing needed.
5. Manual checks (see README for the full list): one-finger slide moves the cursor;
   tap clicks; double tap; tap-then-hold drags; two-finger slide scrolls; quick
   two-finger tap right-clicks; hovering for 10 s causes no hits; covering the desk
   with your hand doesn't drop to **Unknown**.

## What's done

- `Shared/DeskContact.swift`, `iOS/DeskCamera.swift`: fingertip contact detection from
  TrueDepth + Vision with automatic desk-plane fit (no desk scan), tilt-aware gap.
- `Shared/DeskTrackpad.swift` (new, UIKit-free so the Mac test target covers it):
  - `DeskSurface` / `DeskSurfaceAxes`: fingertip ray ∩ desk plane → desk millimetres,
    plane frozen for the whole touch sequence.
  - `DeskPointFilter`: One Euro smoothing; position frozen while the finger rises.
  - `DeskTrackpadRecognizer`: drives the existing `PointerGestureEngine` in Trackpad
    mode for one finger; handles two-finger scroll and right-click tap itself.
  - `DeskPointerPreview`: virtual-screen model for the on-phone preview.
- `iOS/DeskContactView.swift`: new **Pointer** view showing the preview.
- Review fixes: the last agreed desk is kept when the plane fit fails; the inverted
  Vision pass retries only every fifth empty frame.

## Not built yet

- **Sending to the Mac.** The recognizer emits `PointerCommand`s, but they only feed
  `DeskPointerPreview` ("Local preview, not sent to the Mac"). The real path is
  `dispatchPointerCommands` in `iOS/OpenSidecarPhoneApp.swift` (the touchscreen
  trackpad's `pointerEngine` → `StreamReceiver`). Wiring needs per-device input
  consent intact, a protocol-version check like `usesTrackpadPoints`, and a way to run
  camera capture alongside the video stream.
- No sensitivity control in the UI (`DeskTrackpadRecognizer.sensitivity` exists).
- No momentum/inertial scrolling (the screen trackpad uses `ScrollMomentum`).
- No LiDAR/rear-camera or iPad path for the trackpad; front TrueDepth only.
- No UI test for the Pointer view (`iOSUITests/DemoModeSmokeTests.swift` covers the lab
  screen only).

## Open issues

- **Not run on hardware or in Xcode from this handoff.** The last commit was assembled
  in a Linux container; the unit tests and the device build still need a first run on
  a Mac. Expect possible compile fixes.
- Tuning constants are first guesses: `pointsPerMillimetre = 3`, `motionGain = 2.0`,
  `scrollSlop = 3 mm`, `rightTapMaxDuration = 0.4 s`, `rightTapMaxMovement = 4 mm`.
  Camera latency adds a frame or two to each tap.
- Low hovers and occlusion (finger shape, depth noise) can still flip contact; a false
  touch during a hover becomes a click.
- Desk axes fall back to image-up when the lens looks straight down; check orientation
  in landscape and at steep angles.
- `run.sh` mentions a `./generate-local.sh` that doesn't exist (use `./generate.sh`).

## Next steps

1. Run the OpenSidecarMac tests and a device build; fix anything that breaks.
2. Do the README's manual test pass at two or three phone angles; record hit/false-hit
   counts and tune the constants above.
3. Add a sensitivity slider to the Pointer view.
4. Behind an explicit opt-in, route recognizer output through
   `dispatchPointerCommands` to a paired Mac, then test with the Mac receiver.
5. Add momentum scrolling and a UI smoke test for the Pointer view.
