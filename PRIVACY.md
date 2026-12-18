# Moonlid privacy

Moonlid is two apps you build and install yourself: one on your Mac and one on your iPhone.
There is no Moonlid server, account, analytics or advertising. Nobody running this project
receives anything from your devices.

## What leaves your Mac, and where it goes

| Data | Goes to | When |
|---|---|---|
| Your Mac's screen (video) | Only the iPhone you paired, encrypted end to end | While that iPhone is connected and showing it |
| Pointer, scroll and typing from the iPhone | Your Mac | Only after you allow input for that iPhone on the Mac |
| Your voice | From the iPhone to your Mac, where it plays into a virtual microphone (Skydive) or is transcribed on the Mac (Freefall) | Only while you hold Talk or turn on hands-free. Never recorded or kept by Moonlid |
| Agent status (for example "Stop sent", Freefall's proposed action, a local text reply) | Your iPhone | While connected |

On your Wi-Fi, Moonlid announces itself without your name, your computer's name or a permanent
ID: just "Moonlid" with four random letters, plus short codes that change every 10 minutes and
that only your paired devices recognize. Your Mac offers pairing to nearby devices only while
**Pair New Device** is open, for up to two minutes. During that time the device that starts
pairing learns your Mac's name before you compare the codes.

Moonlid doesn't send your screen, voice or text to any cloud service. Skydive is OpenAI's agent
in the ChatGPT app: what you say to it is handled by ChatGPT under OpenAI's terms, as if you
spoke into your Mac's microphone. Moonlid never reads ChatGPT's data or credentials. Freefall
uses a model on your Mac through Ollama on 127.0.0.1 only. Cloud models stay off unless you
explicitly turn them on.

## What stays on your devices

- Pairing keys, in each app's keychain items. Remove a device in the app to revoke it.
- Settings, in each app's preferences.
- The optional Camera Trackpad Test processes front-camera video, depth maps, fingertip positions and phone tilt on the iPhone. It keeps the estimated desk surface and hit counts in memory during the test. No camera data is saved or sent to the Mac.
- Diagnostic logs on the Mac (`~/Library/Logs/Moonlid*/`) and in the iPhone app's container.
  They hold connection events and counts, never screen content, typed text or speech.

## Permissions

- **Mac**: Screen & System Audio Recording (to stream), Accessibility (for input you allow),
  Speech Recognition (on-device transcription for Freefall), and your administrator password
  only if you turn on *Stay Awake with Lid Closed*.
- **iPhone**: Local Network (to find your Mac), Camera and device motion (only for Camera Trackpad Test), Microphone (only for Talk), and Face ID or your
  passcode to confirm a new pairing.

Questions or concerns: open an issue at https://github.com/DaniyalMughal1/moonlid, or for a
vulnerability, use the repository's private **Security ▸ Report a vulnerability** form.
