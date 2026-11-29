# SlimePlay

A personal, free, low-latency game streaming app for iPhone, iPad, Apple TV and Mac.
**Phase 1: PS5 Remote Play.** PC/Steam (Moonlight) and Xbox come next on the same pipeline.

Not affiliated with or endorsed by Sony Interactive Entertainment. Built on
[chiaki-ng](https://github.com/streetpea/chiaki-ng)'s libchiaki.

## What's built for low latency and 4K

| Stage | What SlimePlay does |
|---|---|
| Network → decoder | Each complete frame goes straight from libchiaki's network thread into VideoToolbox (real-time mode, async decode, no reorder buffer). |
| Decoder → screen | Decoded frames are rendered the moment they arrive. If a newer frame lands while an older one waits for the display, the older one is skipped. No frame is ever held in reserve. |
| 4K | The PS5 sends at most 1080p60. MetalFX spatial upscaling renders it at the screen's native resolution (3840×2160 on an Apple TV 4K). Falls back to bilinear where MetalFX isn't available. |
| HDR | HEVC HDR10 streams are shown in HDR (EDR on iPad/Mac; Apple TV switches the TV's mode when "Match Content" is on). |
| Input | Every button/stick/trigger has its own handler on a dedicated high-priority queue (never the main thread) and is sent the instant it changes. Very short taps are held for 50 ms on release so the console doesn't miss them; presses are never delayed. |
| Mac | Optional "V-Sync off" for the lowest latency (may tear). The app is in the Games category, so macOS Game Mode kicks in when full screen. |
| Audio | ~30 ms jitter buffer; if it grows past 80 ms the oldest audio is trimmed so sound never drifts behind the picture. |
| Measuring | A live HUD shows network RTT, decode, GPU, time-to-glass, total client pipeline and input delay, averaged per second (max in brackets). |

DualSense: adaptive triggers (mapped to Apple's trigger modes), rumble (Core Haptics on both grips), lightbar colour,
player LEDs, touchpad, and experimental motion. True voice-coil "HD haptics" aren't exposed by Apple's APIs.

## Requirements

- Apple Silicon Mac with Xcode 26 or later
- `brew install cmake xcodegen`
- Apple Developer Program membership ($99/yr) for TestFlight
- PS5 with **Settings › System › Remote Play › Enable Remote Play** on. For waking from rest mode, also
  **Settings › System › Power Saving › Features Available in Rest Mode › Stay Connected to the Internet**.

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

## Pair your PS5 (once)

1. Find the PS5's IP: **Settings › Network › Connection Status**. Give it a fixed IP in your router.
2. Get your **PSN account ID** (base64, e.g. `AbCdEfGhIjk=`). This is not your Online ID. chiaki-ng on a
   computer shows it after you sign in to PSN in its registration screen.
3. On the PS5: **Settings › System › Remote Play › Link Device** shows an 8-digit PIN.
4. In SlimePlay: **+** → IP → Find console → account ID → PIN → Pair.

The pairing is stored in iCloud Keychain, so it appears on your other Apple devices automatically.

## Playing away from home

Internet holepunching isn't included (it needs several extra native libraries). Instead run a
**Tailscale subnet router** on an always-on machine at home (advertise your LAN, e.g. `192.168.1.0/24`) and
connect to the PS5's normal LAN IP. Check it's a *direct* connection (`tailscale status`), not a relay.

## Auto-discovery (optional)

Finding consoles by broadcast on iPhone/iPad needs Apple's multicast entitlement. Request it at
<https://developer.apple.com/contact/request/networking-multicast>, then uncomment
`com.apple.developer.networking.multicast` in `project.yml` and re-run `xcodegen generate`.
Everything works without it by entering the IP.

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
