<p align="center">
  <img src="docs/assets/icon.png" width="104" alt="Moonlid crescent">
</p>
<h1 align="center">Moonlid</h1>
<p align="center"><strong>See your Mac on your iPhone. Hold Talk and use your AirPods to control it.</strong></p>
<p align="center">
  <a href="https://daniyal.md/media/video/moonlid.mp4"><img src="docs/assets/demo-poster.jpg" width="820" alt="Play the Moonlid demo. An iPhone mirrors a Mac's desktop with Talk held down, and the Mac shows the spoken request: Open Claude and ask Claude Code to build me a tic-tac-toe app."></a>
</p>
<p align="center">
  <a href="https://daniyal.md/media/video/moonlid.mp4"><strong>▶ Watch the 37-second demo</strong></a>
  &nbsp;·&nbsp;
  <a href="#install-with-your-coding-agent"><strong>Install Moonlid</strong></a>
</p>
<p align="center"><sub>Touch and the keyboard work on their own. Talk needs OpenAI's Skydive and a <a href="#voice">one-time microphone setup</a> on your Mac. Away from your Wi-Fi, you need <a href="#away-from-wi-fi">Tailscale or your own relay</a>.</sub></p>
<p align="center">
  <a href="#getting-started">Get started</a> ·
  <a href="#away-from-wi-fi">Away from Wi-Fi</a> ·
  <a href="#voice">Voice</a> ·
  <a href="#agent-alerts">Agent alerts</a> ·
  <a href="#closed-lid">Closed lid</a> ·
  <a href="docs/README.md">Docs</a> ·
  <a href="PRIVACY.md">Privacy</a>
</p>

## Install with your coding agent

Moonlid is a source-only alpha. You’ll need a Mac with Apple silicon (macOS 14+), an iPhone (iOS 16.4+), a USB cable, Xcode 27.1 or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an Apple account signed in to Xcode.

Paste this into Claude Code, Codex, or your coding agent on the Mac.

```text
Install Moonlid on this Mac. Clone the main branch of
https://github.com/DaniyalMughal1/moonlid with --depth 1 into a new
folder under ~/Developer.
Review scripts/install.sh, run it with --check, and explain any missing tools.
Build and launch the Mac app, then help me sign and install the iPhone app.
Guide me through Developer Mode, permissions, and pairing one step at a time.
Let me handle sign-in and approvals. If the installer stops with a next
command, ask me before running it. Ask before installing extra software or
changing system settings. Help me control the desktop and set up my agent.
```

A free Xcode Personal Team works, but its iPhone app opens for at most seven days at a time. [Renew it](#moonlid-is-no-longer-available) from the same folder with `scripts/install.sh --iphone`. The iPhone app can remind you two days and one day before. Running the installer again keeps your pairing and permissions.

<a name="install-by-hand"></a>
<details>
<summary><strong>Install by hand</strong></summary>

1. Open Xcode once and add your Apple account. In Terminal, run the following commands.

   ```sh
   git clone --depth 1 https://github.com/DaniyalMughal1/moonlid.git ~/Developer/moonlid
   cd ~/Developer/moonlid
   scripts/install.sh --check
   scripts/install.sh --mac
   ```

2. Connect your unlocked iPhone by cable, tap **Trust**, and pair it in Xcode.
3. On the iPhone, open **Settings → Privacy & Security → Developer Mode**. Turn it on, restart, and confirm.
4. Run `scripts/install.sh --iphone` with the phone unlocked. If prompted, trust your developer profile under **Settings → General → VPN & Device Management**.

</details>

## Getting started

1. Open Moonlid on both devices. **Getting Started** on the Mac's Overview lists only the steps left. Allow screen recording on the Mac and local network access on the iPhone.
   To pair, click **Pair New Device** on the Mac. On the iPhone, tap **Add Mac** and choose the name the Mac shows. The Mac offers pairing for two minutes, under a random name that's all others on the Wi-Fi can see. Confirm only if the codes match on both screens. A cable works too: plug the iPhone in and check the codes.
2. Choose **Mirror** to see your Mac desktop. To interact, grant Moonlid Accessibility access on the Mac, allow input for this phone, then tap **Request Control** on the iPhone.
3. Open the agent tray. **Manual desktop** gives you direct control. Choose **Skydive** if it's set up in ChatGPT on your Mac. With [Freefall](docs/guides/SKYDIVE_SETUP.md#agents) and Ollama, a local model previews actions without executing them.

## Away from Wi-Fi

If both devices are on a private network such as Tailscale, add the Mac's address as described in [Remote Access](docs/guides/SETUP.md#remote-access--tailscale-setup). Otherwise, run your own relay and [point your Mac build at it](Relay/README.md#point-a-build-at-a-relay); this project doesn't host one. Then, while the iPhone is connected to your paired Mac, turn on **Connect from Anywhere** on the iPhone and choose **Allow** on the Mac. Leave Moonlid running and keep the Mac awake.

## Voice

For Skydive, connect your AirPods to the iPhone. Install [BlackHole 2ch](https://existential.audio/blackhole/) on your Mac.

- **Mac** — In Moonlid → Settings → System → **Live Speech from iPhone**, choose BlackHole and play the test phrase. Once Skydive hears it, confirm and allow live speech from your phone. Turn on **Switch Mac input while talking**: your usual microphone comes back when you let go.
- **iPhone** — In the tray settings, select your AirPods under **Microphone → Input**. Hold **Talk** to speak and release to mute. To interrupt a task, tap **Stop on Screen**, then tap Skydive’s **Stop** button.
- **Dictate** — To review your words first, choose **Dictate** under **Voice** in the tray and run **Insert Check** once on the Mac. The Mac turns your speech into text, and **Insert into Skydive** types it into Skydive’s prompt. You send it on the Mac.

## Agent alerts

In Moonlid on the Mac, open **Settings → System**, turn on **Alert my iPhone when an agent needs me**, and choose **Preview and Enable Hooks…** for Claude Code. On the iPhone, tap the bell next to **Talk** (or open **Settings → General → Agent Alerts**) and choose when to be notified. While Moonlid on the iPhone is connected to the Mac, it plays a sound when Claude Code needs you or finishes, even with Skydive closed and the mic off. Alerts while Moonlid is closed need [push](Relay/README.md#agent-alert-push-optional), which takes a paid Apple Developer team and your own relay.

## Closed lid

Keep the MacBook plugged in on a hard, ventilated surface. Start **Availability** in Moonlid’s System settings and choose **Extend**. The **Before you close the lid** list there checks power, the iPhone's Wi-Fi connection, live frames and sleep, and **Move a Window** puts your agent and TextEdit on the iPhone display. Close the lid only when it reads **Ready to close the lid**; the iPhone's tray shows the same line.

> **Experimental.** Under **Settings → System → Availability**, enabling **Stay Awake with Lid Closed** changes sleep for the entire Mac. It can stay on after Moonlid quits or crashes. Never put the MacBook in a bag while it’s running.

## Updating

Update the Mac first, then the iPhone. In your Moonlid folder, run:

```bash
git pull
scripts/install.sh --mac
scripts/install.sh --iphone
```

Your pairing and permissions carry over. A Mac still on Moonlid 0.1 finds an updated iPhone only over the cable.

## Recovery

### “Moonlid” Is No Longer Available

iOS shows this when you tap an app whose signing has expired. Your pairing and settings are still there, so don't delete the app. Renew it from your Mac:

1. Connect the iPhone by cable and unlock it.
2. In the Moonlid folder you installed from, run the following. That folder's `.env` holds your signing team and app ID, so the new build replaces the old app.

   ```bash
   scripts/install.sh --iphone
   ```

3. Look for **Renewed: Moonlid now opens until…** with a later date than the **Before** line under it. **Not renewed** means Xcode reused the old signing profile, and the installer says what to do next.
4. Unplug the cable and open Moonlid from the Home Screen.

To see the date at any time, run `scripts/install.sh --check`. For a warning without opening the app, tap **Remind Me** under your Macs on the iPhone.

[Free Personal Team profiles expire seven days from issuance](https://developer.apple.com/help/account/basics/about-your-developer-account), not from the day you install, and a rebuild can reuse the one you have. No free signing lasts longer. With a paid Apple Developer Program membership, you can share builds through TestFlight, where [each build works for up to 90 days](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/), or publish on the App Store, where apps don't expire this way. Read the [distribution notes](docs/release/distribution.md) first: Moonlid is GPL-3.0.

### Sleep, screen and microphone

Choose **Turn Sleep Back On** under **Availability** when you finish. Ending the timer alone leaves the system setting unchanged. See the [recovery guide](docs/guides/SKYDIVE_SETUP.md#6-recovery) for screen and microphone issues.

To uninstall, restore sleep first, run `scripts/install.sh --uninstall` on the Mac, and remove the iPhone app.

[Privacy](PRIVACY.md) · [Security](.github/SECURITY.md) · [Get help](.github/SUPPORT.md)

## Credits and license

Moonlid is an independent [GPL-3.0](LICENSE) fork of [MeowDisplay](https://github.com/raiseCatError/meowdisplay) v2.2.0, built on [OpenDisplay](https://github.com/peetzweg/opendisplay) by Philip Poloczek. We adapted the streaming and remote input code in December 2026 and added agent controls, voice routing, agent alerts and an optional relay. See [third-party notices](THIRD_PARTY_NOTICES.md) for attribution and changes.

Moonlid is independent of OpenAI and Apple and comes without warranty.
