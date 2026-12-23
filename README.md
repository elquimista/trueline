# TrueLine

A fast, native, lightweight SIP softphone for macOS: audio calls and text messaging, with no Qt, no Electron and no third-party code. The whole app is about **4.5 MB** and is built on Apple frameworks only.

- **Calls:** make and receive calls; hold, resume, mute, DTMF keypad, transfer (right away, or after talking to the other person first), call waiting with swap, declining with a text, early media and ringback.
- **Audio:** Opus (HD voice) and G.711 μ-law/A-law, Apple voice processing (echo cancellation, noise suppression, gain control), an adaptive jitter buffer with loss concealment, and DSCP-marked RTP.
- **Messaging:** SIP `MESSAGE` texting in both directions, including CPIM, delivery status, retry, saved drafts, clickable links and phone numbers, one-click copy for sign-in codes, search through every text, and notification banners with inline reply. Texts written offline go out once you're back online, and texts that come late show when they were sent if your provider says so. Pictures that come with a text are mentioned but not shown yet.
- **Accounts:** several accounts at once, UDP/TCP/TLS, DNS SRV, digest auth (MD5 and SHA-256), NAT detection with contact rewrite, keep-alives, auto-reconnect on network change and wake, optional STUN, and passwords stored in the Keychain.
- **Mac-native UX:**
  - a floating, non-activating call banner that never steals focus
  - a menu bar extra with quick dial
  - Contacts integration for names, photos and search, and a separate contact list for any account that should have its own
  - `tel:`/`sip:`/`callto:` link handling
  - Dock badges, Do Not Disturb, launch at login
  - blocked numbers: their calls don't ring and their texts are hidden
  - full keyboard control (⌘N new call, ⇧⌘A answer, ⇧⌘E end, ⇧⌘M mute, ⇧⌘H hold, ⌘1–4 sections)
  - a built-in SIP log for troubleshooting
- **Updates:** TrueLine asks GitHub once a day whether there's a new release, and installs it when you agree. Turn that off in Settings → General, or check any time with TrueLine → Check for Updates….
- **Encrypted calls:** SRTP with keys exchanged in the call setup (SDES; AES-CM-128 with HMAC-SHA1-80 or -32), set per account to Off, When Available or Required. It starts as When Available for TLS accounts and Off for the others, because without TLS the keys can be read on the way. A lock in the call window means both the audio and the call setup are encrypted between your Mac and your phone service; what happens beyond that is up to the service.
- **Security:** requests from addresses other than your server are ignored by default, which blocks SIP scanners and "ghost calls". Audio keys are left out of the SIP log.

## Build and run

You need Xcode 16 or later (Swift 6 toolchain); TrueLine runs on macOS 14 Sonoma or later.

```bash
make app        # builds build/TrueLine.app (hardened runtime)
make run        # builds and launches
make universal  # Apple silicon + Intel
make test       # engine unit tests + end-to-end call-flow tests
```

Local builds are signed with your Apple Development certificate when your keychain has one (Xcode → Settings → Accounts creates it), and ad-hoc signed otherwise. To pick an identity yourself, set `SIGN_IDENTITY`; `SIGN_IDENTITY=-` forces ad-hoc:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" scripts/build-app.sh universal
```

### Releases

Pushing a version tag builds a universal app on GitHub Actions ([release.yml](.github/workflows/release.yml)), runs the tests, and publishes `TrueLine-<version>.zip` with a SHA-256 checksum as a GitHub release:

```bash
git tag v1.0.0
git push origin v1.0.0
```

The tag sets the app version (`v1.2.3` → 1.2.3), and the number of commits becomes the build number. Local builds follow the same rule, taking the version from the latest tag, so a local build and a release of the same commit match. A tag with a suffix, such as `v1.1.0-beta.1`, is published as a pre-release.

The app updates itself from the latest release that isn't a pre-release. It only installs an app signed by the same team as itself, so releases must stay signed with a certificate from that team. Ad-hoc-signed copies can't check that and offer the download page instead, and `TrueLine Dev` doesn't check for updates.

How a release is signed depends on the certificate in the repository's secrets:

| Certificate | Permissions and keychain access carry over between versions | Opens on other Macs without asking |
| --- | --- | --- |
| None (ad-hoc) | No | No |
| Apple Development | Yes | No |
| Developer ID Application, notarized | Yes | Yes |

The secrets (the last two are only for notarizing a Developer ID build):

| Secret | Value |
| --- | --- |
| `MACOS_CERTIFICATE_P12` | Your "Developer ID Application" or "Apple Development" certificate and key exported as .p12, base64-encoded (`base64 -i cert.p12 \| pbcopy`) |
| `MACOS_CERTIFICATE_PASSWORD` | The .p12 export password |
| `APPLE_ID` | The Apple ID email used for notarization |
| `APPLE_APP_PASSWORD` | An app-specific password for that Apple ID |

The team ID that notarization needs is read from the certificate. An Apple Development certificate is named after your Apple ID email, which anyone who downloads the app can read from its signature.

You can open `Package.swift` in Xcode to edit and debug. Launch the bundled app (`make run`) when you need microphone, Contacts or notification permissions, because macOS grants those to app bundles.

`make dev` builds and launches **TrueLine Dev**: a debug build with a dark icon marked DEV and its own settings, accounts and history, so it can run beside the real app. It doesn't open `tel:` or `sip:` links.

> An ad-hoc-signed rebuild looks like a new app to macOS privacy controls, so you'll be asked for microphone access again after each one. Builds signed with your Apple Development certificate keep their permissions.

## Try it without a provider

`trueline-demo` is a local SIP server with an echo test and a bot:

```bash
make demo
```

In TrueLine, add the account: username **me**, any password, server **127.0.0.1:5080**, transport UDP. Then:

- call **600** for an echo test: you hear yourself, which proves audio works in both directions
- call or text **bob**: a bot that answers after a few rings and replies to texts
- type `call`, `text hello` or `hangup` in the demo terminal to have Bob call you, text you or hang up

## Architecture

```
Sources/
  TrueLineKit/            Pure-Swift engine (no UI, no dependencies)
    Support/              UDP sockets, DNS SRV (dnssd), TCP/TLS (Network.framework), locks, ring buffers
    SIP/                  Message parser/serializer, URIs, Via, digest auth, SIP trace
    SDP/                  Session descriptions and offer/answer negotiation
    Media/                RTP, jitter buffer, G.711, Opus (AudioToolbox), resampling,
                          Core Audio device I/O with voice processing, DTMF (RFC 4733), STUN, tones
    Engine/               PhoneEngine (queues, codecs, network monitor), SIPAgent (one per account:
                          transport, transactions, registration, calls, REFER, MESSAGE, MWI), models
  TrueLine/               SwiftUI + AppKit app
    App/                  App entry, delegate (links, quit, wake), PhoneModel, ringer, notifications
    Stores/               JSON persistence, Keychain, Contacts
    Views/                Keypad, Recents, Messages, Contacts, Settings, menu bar, SIP log
    Windows/              Floating call panel (NSPanel hosting SwiftUI)
  TrueLineDemo/           Local SIP server + bot for development and demos
Tests/TrueLineKitTests/   Parser/SDP/media unit tests and full call flows over real sockets
```

Threading model:

- **SIP queue:** all SIP state lives on one serial queue (transactions, dialogs, registration), so there are no locks in the protocol code.
- **Media queue:** a 10 ms clock pumps capture → encode → RTP and RTP → jitter buffer → playback rings.
- **Device queue:** audio devices are opened and closed on their own queue, so a slow device can't stall the UI or media.
- **Real-time audio thread:** only touches lock-light ring buffers.

The microphone is open only while a call needs it, or while you test it in Settings.

## Status and roadmap

The project has 92 tests, including end-to-end flows between two agents through a digest-authenticating proxy: registration, calls with two-way Opus RTP, hold/resume, DTMF, mute, cancel, decline, unknown number, two-way texting, texts written offline, and blind and attended transfer. Encrypted calls are tested the same way, with hold/resume, fallback to plain audio and refusal when encryption is required, and the encryption itself is checked against the RFC 3711 test vectors.

Not done yet, in rough priority order:

1. **Interop testing** against your provider(s), Asterisk/FreePBX and FreeSWITCH, including encrypted calls and attended transfer, which haven't been tried with a real provider yet. Use the SIP log (⌥⌘L) to diagnose anything that doesn't connect.
2. **ICE** for difficult NATs, and IPv6 for UDP signalling and media (TCP/TLS already handle IPv6).
3. **Texting through provider APIs:** for providers that only offer SMS over HTTP (Twilio, Telnyx, Bandwidth). The messaging layer is ready for this.
4. Conferencing, call recording, SUBSCRIBE for voicemail (MWI) when the server doesn't send it unsolicited, and PRACK (100rel).
5. A notarized release, signed with a Developer ID.
