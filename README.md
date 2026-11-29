# SlimePlay

A personal, free, low-latency game streaming app for iPhone, iPad, Apple TV and Mac.
**Phase 1: PS5 and PS4 Remote Play.** PC/Steam (Moonlight) and Xbox come next on the same pipeline.

Not affiliated with or endorsed by Sony Interactive Entertainment. Built on
[chiaki-ng](https://github.com/streetpea/chiaki-ng)'s libchiaki.

## What's built for low latency and 4K

| Stage | What SlimePlay does |
|---|---|
| Network → decoder | Each complete frame goes straight from libchiaki's network thread (high-priority QoS) into VideoToolbox (real-time mode, async decode, no reorder buffer). Lost frames and decoder resets ask the console for a keyframe straight away. |
| Decoder → screen | Decoded frames are rendered the moment they arrive. The renderer waits for a drawable first, then draws the newest frame, so one that decoded during the wait wins. No frame is ever held in reserve, and at most one present queues behind the one on screen. ProMotion iPhones, iPads and Macs run at 120 Hz while streaming. |
| 4K | The PS5 sends at most 1080p60. MetalFX spatial upscaling renders it at the screen's native resolution (3840×2160 on an Apple TV 4K). Falls back to bilinear where MetalFX isn't available. |
| HDR | HEVC HDR10 is requested only when the screen can show it. It's drawn as 10-bit PQ with the stream's HDR10 metadata (EDR on iPhone/iPad/Mac; Apple TV switches the TV's mode when "Match Content" is on). |
| Input | Every button/stick/trigger has its own handler on a dedicated high-priority queue (never the main thread) and is sent the instant it changes. Very short taps are held for 50 ms on release so the console doesn't miss them; presses are never delayed. |
| Mac | Optional "V-Sync off" for the lowest latency (may tear). The app is in the Games category, so macOS Game Mode kicks in when full screen. |
| Audio | ~30 ms jitter buffer, trimmed 1 ms at a time when it runs long (at once past 80 ms) so sound never drifts behind the picture. Recovers by itself after calls, Siri, AirPods and HDMI mode switches. |
| Measuring | A live HUD shows decode, GPU, time-to-glass, total client pipeline and input delay, averaged per second (max in brackets), plus bitrate, loss and the RTT measured while connecting. |

DualSense: adaptive triggers (mapped to Apple's trigger modes, including per-position effects), vibration on both grips
(PS5 games send it as a haptics stream, which SlimePlay turns into Core Haptics rumble), the console's vibration and
trigger intensity settings, lightbar colour, player LEDs, touchpad, and motion with recentring. True voice-coil
"HD haptics" aren't exposed by Apple's APIs. Other controllers connect in DualShock mode and get rumble.

## Requirements

- Apple Silicon Mac with Xcode 26 or later
- `brew install cmake xcodegen`
- Apple Developer Program membership ($99/yr) for TestFlight
- PS5 with **Settings › System › Remote Play › Enable Remote Play** on. For waking from rest mode, also
  **Settings › System › Power Saving › Features Available in Rest Mode › Stay Connected to the Internet**.
- Or a PS4 on system software 7.0 or later with Remote Play enabled (H.264 only, no HDR).

## Build

```bash
./scripts/bootstrap.sh          # chiaki-ng v1.10.0 → OpenSSL/Opus → ChiakiCore.xcframework → SlimePlay.xcodeproj
cp Config/Local.xcconfig.example Config/Local.xcconfig   # bootstrap does this once; then add your Team ID
open SlimePlay.xcodeproj
```

Schemes: **SlimePlay** (iPhone/iPad), **SlimePlayTV** (Apple TV), **SlimePlayMac** (Mac).
The first bootstrap takes a while (OpenSSL × 5 slices). Later runs reuse the build folder.
To build fewer slices: `SLIMEPLAY_PLATFORMS="iphoneos macosx" ./scripts/build-deps.sh && ./scripts/build-chiaki.sh`.

This code was written outside Xcode, so expect a few small compile fixes on the first build.

## Pair your console (once)

1. In SlimePlay: **+** → **Scan network** and pick your console, or type its IP (**Settings › Network ›
   Connection Status** on the console). Give it a fixed IP in your router.
2. **PSN account ID** (base64, e.g. `AbCdEfGhIjk=`; not your Online ID): on iPhone, iPad or Mac tap
   **Sign in to PlayStation Network** and it's filled in for you. Only the ID is kept.
3. On the console, show the 8-digit PIN: **Settings › System › Remote Play › Link Device** (PS5) or
   **Settings › Remote Play Connection Settings › Add Device** (PS4). Enter it and tap **Pair**.

The pairing is stored in iCloud Keychain, so it appears on your other Apple devices automatically. That's the
easiest way onto an Apple TV, which can't show Sony's sign-in page.

## Playing away from home

Internet holepunching isn't included (it needs several extra native libraries). Instead run a
**Tailscale subnet router** on an always-on machine at home (advertise your LAN, e.g. `192.168.1.0/24`) and
connect to the PS5's normal LAN IP. Check it's a *direct* connection (`tailscale status`), not a relay.

## Finding consoles

**Scan network** sends a discovery packet to every address in the device's private /24 network(s), so it needs no
special entitlement. Broadcast discovery on iPhone/iPad would need Apple's multicast entitlement
(<https://developer.apple.com/contact/request/networking-multicast>, then uncomment
`com.apple.developer.networking.multicast` in `project.yml`), but SlimePlay doesn't depend on it.

## TestFlight (internal testing, no App Review)

1. App Store Connect › Apps › **+ New App**: platforms iOS, tvOS and macOS, bundle ID `<prefix>.SlimePlay`.
2. In Xcode: pick the scheme, **Any iOS Device** (or tvOS / My Mac) → **Product › Archive** → Distribute App ›
   App Store Connect › Upload. Repeat for each platform.
3. App Store Connect › TestFlight › **Internal Testing**: add yourself. Builds expire after 90 days, so upload a fresh one at least every couple of months.

Keep it to internal testers: an external group would trigger Beta App Review.

## Controls

| Action | How |
|---|---|
| Stream menu | **L1 + R1 + Options + Create**, Siri Remote Back (Apple TV), Esc (Mac), ••• button (iPhone/iPad) |
| PS button on Mac | Touchpad click + Options (macOS grabs the PS button for Game Center), or the menu's PS button |
| Keyboard | WASD / IJKL sticks, arrows d-pad, Return ✕, Backspace ○, F □, R △, Q/E L1/R1, Z/C L2/R2, O Options, Y Create, Tab touchpad, H PS |

## Layout

```
Sources/
  Core/         StreamBackend protocol, stats, latency meter, Keychain
  Render/       Annex-B → VideoToolbox decoder, Metal presenter, MetalFX upscaler, shaders
  Audio/        Low-latency PCM player
  Input/        Backend-neutral gamepad state, controller input, rumble/trigger/light feedback
  PlayStation/  libchiaki session, pairing, discovery/wake, stream settings
  App/          SwiftUI screens
Platforms/      Per-OS Metal hosting, icons
ChiakiCore/     CMake + umbrella header that build libchiaki for Apple platforms
scripts/        Dependency, XCFramework and icon builders
```

Next backends plug into `StreamBackend` and reuse `VideoDecoder`, `MetalPresenter`, `AudioPlayer` and `GamepadInput`.

## License

GNU AGPL-3.0 with the OpenSSL linking exception (see `LICENSE`, `LICENSE-OpenSSL-exception`), because it links
chiaki-ng's libchiaki. If you share builds with anyone, share this source with them too.
Source: <https://github.com/wisemanmax/SlimePlay> (also linked from the app's Settings › About).

Credits: [chiaki-ng](https://github.com/streetpea/chiaki-ng) (libchiaki, AGPL-3.0);
[inficity/chiaki-ios](https://github.com/inficity/chiaki-ios) and [Piggy90/chiaki-tvos](https://github.com/Piggy90/chiaki-tvos)
(AGPL-3.0), whose build scripts, session lifecycle, pairing, discovery, audio and input code SlimePlay adapts;
OpenSSL (Apache-2.0); Opus (BSD-3-Clause); nanopb (zlib); Jerasure and GF-Complete (BSD-3-Clause).
