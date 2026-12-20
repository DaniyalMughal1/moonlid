# Moonlid privacy

Moonlid is two apps you build and install yourself: one on your Mac and one on your iPhone.
There is no Moonlid server, account, analytics or advertising. Nobody running this project
receives anything from your devices. The one exception is optional and yours to run: a relay
for **Connect from Anywhere**, which only builds you point at it use, and only for devices you
turn it on for (see below).

## What leaves your Mac, and where it goes

| Data | Goes to | When |
|---|---|---|
| Your Mac's screen (video) | Only the iPhone you paired, encrypted end to end | While that iPhone is connected and showing it |
| Pointer, scroll and typing from the iPhone | Your Mac | Only after you allow input for that iPhone on the Mac |
| Your voice | From the iPhone to your Mac, where it plays into a virtual microphone for the app in front (Skydive, Claude or another app you set up), or is transcribed on the Mac (Freefall, Dictate text) | Only while you hold Talk or turn on hands-free. Never recorded or kept by Moonlid |
| Dictated text | From your Mac back to the iPhone that dictated it, for you to review | Only after a Dictate text press. Never typed or sent until you insert it |
| Agent status (for example "Skydive listening", Freefall's proposed action or a local text reply) | Your iPhone | While connected |
| Agent alerts (which coding agent needs you or finished, and that session's name or a label you set) | Your paired iPhone, over the same encrypted connection | Only with **Agent Alerts** on at the Mac and alerts on at the iPhone, while connected |
| Text you paste with Paste to Mac | Your Mac, typed or put on its clipboard | Only when you tap Paste and then Type on Mac or Put on the Mac's Clipboard. Moonlid never presses Return |
| Files you drop on the Remote Finder | The folder open in the Remote Finder on your Mac | Only after you drop them, into a folder the Mac allows uploads to |
| Your encrypted Moonlid session (all of the above, unreadable to the relay) | Your relay, which forwards it between your Mac and iPhone | Only with Connect from Anywhere on for that iPhone, when it reaches the Mac from another network |
| One small picture of the Mac's screen (Look) | Your Apple Watch, through your iPhone | Only with Allow Look Previews on, while the Mac's screen is open on the iPhone. Kept in the watch's memory for 30 seconds at most |

On your Wi-Fi, Moonlid announces itself without your name, your computer's name or a permanent
ID: just "Moonlid" with four random letters, plus short codes that change every 10 minutes and
that only your paired devices recognize. Your Mac offers pairing to nearby devices only while
**Pair New Device** is open, for up to two minutes. During that time the device that starts
pairing learns your Mac's name before you compare the codes.

Moonlid doesn't send your screen, voice or text to any cloud service. Skydive is OpenAI's agent
in the ChatGPT app: what you say to it is handled by ChatGPT under OpenAI's terms, as if you
spoke into your Mac's microphone. Moonlid never reads ChatGPT's data or credentials and never
asks for a ChatGPT password, token or API key. Freefall uses a model on your Mac through Ollama
on 127.0.0.1 only. Cloud models stay off unless you explicitly turn them on.

**OpenDive** is the one agent that would use a cloud service, and it's off. The standard build
contains none of its code; the optional Mac build includes it but keeps its real actions
disabled until they're verified on a Mac, and sends nothing to Google until then. Once enabled,
it would send the task you typed (or dictated, transcribed on your Mac and reviewed by you) and
screenshots of the app and display you chose to Google's Gemini API, under Google's terms and on
your own API account, which may cost money. Its actions would happen on your real desktop.
Moonlid tells you this before you can turn it on. Your Gemini key stays in one Keychain item of
Moonlid's on that Mac (this device only, never synced); the iPhone never receives it and it's
never written to logs. **Remove Gemini Key** deletes it. The offline demo in the agent picker
uses a fake engine and sends nothing anywhere.

## Connect from Anywhere (optional)

Off unless your build has a relay address and you turn it on for an iPhone, and someone at the
Mac allows it. The relay is a small service you (or someone you trust) run; this project doesn't
run one. It forwards the same end-to-end encrypted connection your devices use on Wi-Fi, so it
can't see your screen, audio, voice, typing, clipboard, files or device names, and it can't
decrypt them.

What the relay does see: that a pair of devices exists (as a random-looking ID made from keys
created only for the relay), when your Mac is online, when a connection opens and closes, how
many bytes pass, and your devices' IP addresses, as any server you connect to does. It stores
nothing about you; its log (which it can turn off) holds pair IDs and byte counts, never IP
addresses. A list of revoked pair IDs is the only thing it keeps on disk.

A message from the relay can't unlock anything: your Mac only connects back, and approval, Allow
Input, App Lock and the Mac's lock work exactly as nearby. Turning it off, Forget or Block
revokes the pair at the relay and ends any connection through it.

## Agent Alerts (optional)

Off until you turn on **Alert my iPhone when an agent needs me** in the Mac's System settings. It
needs no extra macOS permission and never starts, answers or approves anything.

- **Hooks.** **Preview and Enable Hooks…** shows the exact lines Moonlid adds to Claude Code's
  (or Codex's) own settings file before saving them; **Remove Hooks…** takes out only those lines.
  Each hook runs a small helper inside Moonlid that passes on only the event, the session and turn
  IDs and a kind of tool (for example "a question"), over a private socket on the Mac. Moonlid
  never reads prompts, transcripts, files, commands or terminal history.
- **Status checks.** Moonlid runs `claude agents --json --all` now and then and keeps only each
  session's state and its name (up to 60 characters).
- **On the iPhone.** The session's name, or a short label you set on the Mac, shows only inside
  Moonlid. A notification on the lock screen says only which agent and "On *your Mac*. Tap to
  review." Sounds you import stay on that iPhone.
- **Push (optional).** Only a build set up for push sends alerts to a locked iPhone, through your
  relay and Apple's push service. Those carry a fixed title and text, a sound name and a random
  ID, nothing about the session ([details](Relay/README.md#agent-alert-push-optional)).

## What stays on your devices

- Pairing keys, in each app's keychain items. Remove a device in the app to revoke it.
- Connect from Anywhere keys (one per paired device, made only for the relay), in each app's
  keychain items on that device only. Turning it off or removing the device deletes them.
- Settings, in each app's preferences.
- Talk profiles (which app, its shortcut, how it behaves), in the Mac app's preferences only.
  The iPhone never sends or sees one.
- Which agent each Mac uses, in that Mac's preferences. Each Mac keeps its own choice; the iPhone
  only sees the choices the connected Mac offers.
- Diagnostic logs on the Mac (`~/Library/Logs/Moonlid*/`) and in the iPhone app's container.
  They hold connection events and counts, never screen content, typed or dictated text, speech,
  clipboard or file contents, or window titles.

## The shared virtual microphone

While a Talk press is live with **Switch Mac input while talking** on, the Mac's default input is
the virtual microphone, so any app using the default input hears the phone during that press,
not only the app in front. Your normal microphone comes back when the press ends. What the app
you talk to does with your voice is up to that app (for Skydive, ChatGPT under OpenAI's terms;
for Claude, Anthropic's terms), as if you spoke into your Mac's microphone.

To press an app's voice shortcut for you, the Mac reads which app and window are in front (the
app's identity and a window number, never a window's title or contents) and whether that app is
capturing audio (from macOS's audio system, never the audio itself). **Check Skydive Mic** reads
only that. Moonlid doesn't measure how much of your ChatGPT allowance anything uses.

For Skydive, Moonlid also reads the labels of buttons in the running Skydive app through macOS
Accessibility, to find its microphone button (start, cancel or mute). The search covers only
that app (its "Skydive Launcher" panel when open, found by comparing window titles), stops after
a few hundred elements or a quarter of a second, and compares button labels with Skydive's known
English labels. It never reads text, fields, web content or the
conversation, and nothing it reads is stored, logged or sent to the phone: the phone gets only
Moonlid's own status line ("Skydive listening", "Phone muted · Check Skydive").

## Permissions

- **Mac**: Screen & System Audio Recording (to stream), Accessibility (for input you allow and
  Talk's shortcuts), Speech Recognition (on-device transcription for Freefall and Dictate text),
  and your administrator password only if you turn on *Stay Awake with Lid Closed*.
- **iPhone**: Local Network (to find your Mac), Microphone (only for Talk), Notifications (only
  if you turn on agent alerts), and Face ID or your
  passcode to confirm a new pairing and, if you turn on App Lock, before Moonlid shows your Mac or
  switches to another. Sleep Mac from Siri also asks for it every time. Face ID results stay on
  the iPhone; Moonlid never sees, stores or types a Mac password.

Questions or concerns: open an issue at https://github.com/DaniyalMughal1/moonlid, or for a
vulnerability, use the repository's private **Security ▸ Report a vulnerability** form.
