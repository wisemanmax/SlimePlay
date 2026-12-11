# SlimePlay

A personal, free, low-latency game streaming app for iPhone, iPad, Apple TV and Mac.
Streams your **PS5 and PS4** (Remote Play), your **Xbox** (remote play from your own console, on iPhone, iPad and
Mac) and your **PC** (Sunshine or Apollo, including Steam Big Picture).

Not affiliated with or endorsed by Sony Interactive Entertainment, NVIDIA, Valve or Microsoft. Built on
[chiaki-ng](https://github.com/streetpea/chiaki-ng)'s libchiaki,
[moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c) and Google's WebRTC.

## What's built for low latency and 4K

| Stage | What SlimePlay does |
|---|---|
| Network → decoder | Each complete frame goes straight from the protocol core's network thread (libchiaki at high-priority QoS, moonlight-common-c with direct submit) into VideoToolbox (real-time mode, async decode, no reorder buffer). Lost frames and decoder resets ask the host for a keyframe straight away. |
| Decoder → screen | Decoded frames are rendered the moment they arrive. The renderer waits for a drawable first, then draws the newest frame, so one that decoded during the wait wins. No frame is ever held in reserve, and at most one present queues behind the one on screen. ProMotion iPhones, iPads and Macs run at 120 Hz while streaming. |
| 4K | A PC streams natively at the screen's resolution and refresh rate (up to 4K and 120 Hz). The PS5 sends at most 1080p60, so MetalFX spatial upscaling renders it at the screen's native resolution (3840×2160 on an Apple TV 4K). Falls back to bilinear where MetalFX isn't available. |
| HDR | HEVC HDR10 is requested only when the screen can show it. It's drawn as 10-bit PQ with the stream's HDR10 metadata (EDR on iPhone/iPad/Mac; Apple TV switches the TV's mode when "Match Content" is on). |
| Picture | **Fit** (whole picture), **Fill** (zooms until the screen is covered and crops the rest, edge to edge on an iPhone) or **Stretch**. Optional contrast-adaptive sharpening (the RCAS pass of AMD's FidelityFX Super Resolution 1) brings back detail that video compression softens; it backs off on noisy areas so artefacts aren't amplified. Both can be changed from the stream menu while playing. |
| Input | Every button/stick/trigger has its own handler on a dedicated high-priority queue (never the main thread) and is sent the instant it changes. Very short taps are held for 50 ms on release so the console doesn't miss them; presses are never delayed. |
| Mac | Optional "V-Sync off" for the lowest latency (may tear). The app is in the Games category, so macOS Game Mode kicks in when full screen. |
| Audio | ~30 ms jitter buffer (60 or 100 ms if you'd rather have fewer gaps on busy Wi-Fi), trimmed 1 ms at a time when it runs long (at once when 50 ms over) so sound never drifts behind the picture. Its own volume and a mute button. Recovers by itself after calls, Siri, AirPods and HDMI mode switches. |
| Connection | If the connection drops mid-game the stream starts again by itself after a 3-second countdown (up to three times in a row; never when the console or PC ended the stream). A **Fix Picture** button rebuilds the decoder and asks for a fresh keyframe. |
| Measuring | A live overlay in any corner. Detailed: decode, GPU, time-to-glass, total client pipeline and input delay, averaged per second (max in brackets), plus bitrate, loss and RTT. Compact: frame rate, client delay, bitrate and RTT in one line. |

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
- For Xbox: an Xbox Series X|S or One with **Settings › Devices & connections › Remote features › Enable remote
  features** on and **Power mode** set to **Sleep** (so it can be woken), signed in with your Microsoft account.
- For PC streaming: a Windows (or Linux) PC running [Sunshine](https://github.com/LizardByte/Sunshine) or
  [Apollo](https://github.com/ClassicOldSong/Apollo), both free.

## Build

```bash
./scripts/bootstrap.sh          # chiaki-ng + moonlight-common-c → OpenSSL/Opus → ChiakiCore, MoonlightCore, SlimeDeps → Xcode project
cp Config/Local.xcconfig.example Config/Local.xcconfig   # bootstrap does this once; then add your Team ID
open SlimePlay.xcodeproj
```

Schemes: **SlimePlay** (iPhone/iPad), **SlimePlayTV** (Apple TV), **SlimePlayMac** (Mac).
The first bootstrap takes a while (OpenSSL × 5 slices). Later runs reuse the build folder.
To build fewer slices: `SLIMEPLAY_PLATFORMS="iphoneos macosx" ./scripts/build-deps.sh && ./scripts/build-chiaki.sh && ./scripts/build-moonlight.sh`.
OpenSSL and Opus are linked once, from `SlimeDeps.xcframework`, for both protocol cores.

For UI work without a console, a Debug build launched with `-SlimePlayDemo YES` shows sample consoles and a PC
(never saved; optionally `-SlimePlayDemoAddress <ip>` points the first console at a real one). **Play** on a sample
console starts a test-card stream that goes through the real renderer, so picture modes, sharpening, the stats
overlay and the stream menu can all be tried; `-SlimePlayDemoStream ps|xbox|pc` opens one straight away.

## Pair your console (once)

1. In SlimePlay: **+** → **Scan network** and pick your console, or type its IP (**Settings › Network ›
   Connection Status** on the console). Give it a fixed IP in your router.
2. **PSN account ID** (base64, e.g. `AbCdEfGhIjk=`; not your Online ID): on iPhone, iPad or Mac tap
   **Sign in to PlayStation Network** and it's filled in for you. Only the ID is kept.
3. On the console, show the 8-digit PIN: **Settings › System › Remote Play › Link Device** (PS5) or
   **Settings › Remote Play Connection Settings › Add Device** (PS4). Enter it and tap **Pair**.

The pairing is stored in iCloud Keychain, so it appears on your other Apple devices automatically. That's the
easiest way onto an Apple TV, which can't show Sony's sign-in page.

## Sign in to Xbox (once per device)

1. In SlimePlay: **+** → **Sign In to Xbox**. It shows a short code.
2. Open **microsoft.com/link** (the button opens it, or scan the QR code with your phone), enter the code and sign
   in with the Microsoft account you use on the Xbox. SlimePlay never sees your password.
3. Your consoles appear in an **Xbox** section, with their power state. **Play** wakes a sleeping Xbox and starts
   streaming. **Settings › Xbox** picks 720p, 1080p or 1080p High Quality and has **Sign Out**.

Xbox remote play runs over Microsoft's servers (WebRTC), so it works at home and away the same way. Apple TV isn't
supported yet: Google's WebRTC isn't built for tvOS.

## Add your PC (once)

1. Install **Sunshine** or **Apollo** on the PC and finish its setup in the web UI (`https://localhost:47990` on the PC).
   Add Steam Big Picture there if you want it (Sunshine has a ready-made entry; set it to launch *detached*).
2. In SlimePlay: **+** → **Add a PC**. PCs on your network appear by themselves (Bonjour); otherwise type its IP.
3. SlimePlay shows a 4-digit PIN. On the PC, open the web UI's **PIN** page and enter it.
4. Tap **Play** on the PC to choose an app: Desktop, Steam Big Picture, or anything you added in Sunshine/Apollo.

Like consoles, the pairing syncs through iCloud Keychain, so it's on all your devices. If the stream won't connect,
let the PC's firewall allow TCP 47984, 47989, 47990 and 48010 and UDP 47998–48010.

In a PC stream the keyboard and mouse go to the PC: on a Mac the pointer is captured while you play (⌘⎋ opens
the menu and releases it). Game controllers work as on consoles, including DualSense rumble, lightbar and (with
Apollo/Sunshine passthrough) adaptive triggers.

**Touch (iPhone and iPad)** is either a trackpad (drag to move, tap to click, two-finger tap for right-click,
two-finger drag to scroll) or the on-screen controller. A small bar at the top of the stream switches between the
two, brings up the keyboard, and has the shortcuts used most: the app switcher, Start, Esc and Close Window. The
bar folds away with its chevron; Settings › Controls turns it off.

**The on-screen controller** (iPhone and iPad, on every kind of stream, whenever no controller is connected) is
drawn by the app and has the whole pad: both sticks, the d-pad, the four face buttons, L1/R1 and L2/R2 (LB/RB and
LT/RT on PC and Xbox streams), both stick clicks and the centre buttons. **Arrange** in the stream menu, or
Settings › Controls › Arrange Controls, lets you drag each control where you want it, resize or hide it, and set
the size and opacity of them all. Landscape and portrait are arranged separately.

**PC Controls** in the stream menu has every Windows shortcut ⌘ can't type, grouped: switching and closing apps
(Alt + Tab, the app switcher that stays open, Task View, Alt + F4, snapping, minimise, Show Desktop), the system
(Start, Settings, Control Panel, Task Manager, sound and display settings, Run, Ctrl + Alt + Del), games
(full screen, Steam overlay, Game Bar), media keys and editing keys. Control Panel and the like are opened through
Run (Win + R, then the command), so they work on any Windows.

**The controller as a mouse**: hold **View + Menu** (Create + Options) for a moment, or use **Pad** in the stream
menu. The left stick moves the pointer (L2 slower, R2 faster), the right stick scrolls, A / B / X are left, right
and middle click, Y is Enter, L1 is Esc, the d-pad is the arrow keys, R1 shows all windows, View switches apps and
Menu opens Start. Hold the two buttons again to go back to the game. Made for the couch and Apple TV, where there
is no mouse to reach a launcher or a dialog with.

The picture is encrypted when the PC offers it: in Sunshine or Apollo, set **Network › LAN encryption mode** to 1
(it is off by default at home). The detailed stats overlay says whether it is. Input and audio always are.

## Playing away from home

Internet holepunching isn't included (it needs several extra native libraries). Instead run a
**Tailscale subnet router** on an always-on machine at home (advertise your LAN, e.g. `192.168.1.0/24`) and
connect to the PS5's normal LAN IP. Check it's a *direct* connection (`tailscale status`), not a relay.
A PC can run Tailscale itself: add it by its Tailscale IP. PC streams lower their packet size automatically on
remote connections.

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

## Settings

On iPhone, iPad and Apple TV, Settings is the second tab; on a Mac it's the Settings window (⌘,), one tab per group.

| Group | What's there |
|---|---|
| Video | Picture size (Fit / Fill / Stretch), MetalFX upscaling, sharpening, HDR output, V-Sync off (Mac) |
| Audio | Stream volume, audio buffer (30 / 60 / 100 ms) |
| Controls | Rumble strength, adaptive triggers, controller light, stick dead zone, swap A/B and X/Y, motion controls, on-screen controls and where each of them sits (iPhone/iPad), and for PC streams: touch as trackpad or controller, the shortcut bar, trackpad speed and scroll direction |
| General | Reconnect automatically, stats overlay (on/off, compact or detailed, which corner) |
| Appearance (iPhone/iPad) | The Home Screen name and icon you want, applied with `scripts/apply-appearance.sh` (see below) |
| PlayStation, Xbox, PC | Resolution (PlayStation down to 360p for slow connections), frame rate, codec, HDR, bitrate; the Xbox account |
| Diagnostics | A record of each stream, with what went wrong in it; share or delete them (see below) |
| About | Version, source, licences, **Reset All Settings** |

## Diagnostics

SlimePlay keeps a small record of each stream on the device, so a bad session can be looked at afterwards instead
of described from memory: every ten seconds the frame rate, lost frames, bitrate, network delay, audio gaps and
audio trimmed to keep up; warnings from the streaming libraries; controller and audio-route changes; and why the
stream ended. **Settings › Diagnostics** lists them, marks the ones with trouble (dropped, audio gaps, lost
frames, slow network) and can share or delete them. The newest 40 are kept (8 MB at most).

```sh
./scripts/pull-logs.sh               # copy them from the connected iPhone, iPad or Apple TV and summarise
./scripts/pull-logs.sh --mac         # ...from the Mac app
./scripts/session-report.py logs/<device> --last 10
./scripts/session-report.py logs/<device>/<one>.jsonl -v     # one stream, line by line
```

The summary compares the newest streams of each kind with the ones before, which is how to tell whether a change
made things better. Nothing is sent anywhere, and no addresses, account IDs, keys or passcodes are written:
text from the streaming libraries has those taken out first. Release builds also keep them out of the system log.

## Your own name and icon

iOS and tvOS only take an app's Home Screen name and icon from the build, so changing them means building the app
again with the new ones and installing it. One command does that:

```bash
./scripts/apply-appearance.sh
```

It reads the name and picture you chose in **Settings › Appearance** on the connected iPhone or iPad (trusted and
unlocked; `--device "Name"` when several are connected), builds the app with them and installs it. The Appearance
page shows what's on the Home Screen now and whether your choice has been applied yet. Nothing changes inside the app.

Without a device: `./scripts/apply-appearance.sh --name "My Play" --image ~/Pictures/icon.png`. Add `--no-install` to
only write the name and icons, then build any target in Xcode: the Mac app (then called `My Play.app`) and the Apple TV
app use them too. `--reset` goes back to SlimePlay and its own icon.

The name and icons live in `Config/Appearance.xcconfig` and `Platforms/*/Custom.xcassets`, which git ignores, so a
personal picture never ends up in the repository. Don't upload a build to TestFlight with artwork you don't own.

## Controls

| Action | How |
|---|---|
| Stream menu | **L1 + R1 + Options + Create**, Siri Remote Back (Apple TV), Esc on a Mac (⌘⎋ in PC streams, where Esc goes to the PC), ••• button (iPhone/iPad) |
| In the stream menu | Create / Home / Touchpad / Options buttons, Fix Picture, PC Controls and Keyboard (PC), controller as gamepad or mouse (PC), picture size, sharpening, stats, volume and mute, rest mode or quit, Disconnect |
| Controller as a mouse (PC) | Hold **View + Menu** (Create + Options) to switch; left stick pointer, right stick scroll, A/B/X clicks, Y Enter, L1 Esc, R1 all windows |
| PS button on Mac | Touchpad click + Options (macOS grabs the PS button for Game Center), or the menu's PS button |
| Keyboard (PlayStation) | WASD / IJKL sticks, arrows d-pad, Return ✕, Backspace ○, F □, R △, Q/E L1/R1, Z/C L2/R2, O Options, Y Create, Tab touchpad, H PS |
| Keyboard (Xbox) | As for PlayStation: Return A, Backspace B, F X, R Y, O Menu, Y View, H Xbox button |
| Keyboard and mouse (PC) | Sent to the PC, except ⌘ and ⌘ shortcuts, which stay on the Mac or iPad (so ⌘Tab doesn't open the Start menu) |

## Layout

```
Sources/
  Core/         StreamBackend protocol, stream options, stats, latency meter, stream records, Keychain
  Render/       Annex-B → VideoToolbox decoder, Metal presenter, MetalFX upscaler, shaders (colour, sharpening)
  Audio/        Low-latency PCM player and its adaptive jitter buffer
  Input/        Backend-neutral gamepad state, controller input, controller-as-mouse, rumble/trigger/light feedback
  PlayStation/  libchiaki session, pairing, discovery/wake, stream settings
  PC/           moonlight-common-c session, GameStream pairing and control API, Bonjour discovery, settings
  Xbox/         Microsoft sign-in and Xbox Live tokens, console list, xHome session API, WebRTC session,
                data-channel protocol (input, vibration), playout-only audio device
  App/          SwiftUI screens
Platforms/      Per-OS Metal hosting, icons
ChiakiCore/     CMake + module that build libchiaki for Apple platforms
MoonlightCore/  CMake + module for moonlight-common-c, plus C helpers (HTTPS client, pairing crypto, Opus)
scripts/        Dependency, XCFramework and icon builders; apply-appearance.sh for your own name and icon;
                pull-logs.sh and session-report.py for the stream records
```

Backends plug into `StreamBackend` and reuse `VideoDecoder`, `MetalPresenter`, `AudioPlayer` and `GamepadInput`.

## License

GNU AGPL-3.0 with the OpenSSL linking exception (see `LICENSE`, `LICENSE-OpenSSL-exception`), because it links
chiaki-ng's libchiaki. It also links moonlight-common-c (GPL-3.0), which AGPL-3.0 section 13 allows, and Google's WebRTC (BSD-3-Clause,
via [stasel/WebRTC](https://github.com/stasel/WebRTC)).
If you share builds with anyone, share this source with them too.
Source: <https://github.com/wisemanmax/SlimePlay> (also linked from the app's Settings › About).

Credits: [chiaki-ng](https://github.com/streetpea/chiaki-ng) (libchiaki, AGPL-3.0);
[inficity/chiaki-ios](https://github.com/inficity/chiaki-ios) and [Piggy90/chiaki-tvos](https://github.com/Piggy90/chiaki-tvos)
(AGPL-3.0), whose build scripts, session lifecycle, pairing, discovery, audio and input code SlimePlay adapts;
[moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c) (GPL-3.0) with ENet (MIT) and nanors (MIT),
and the pairing and launch steps of [moonlight-qt](https://github.com/moonlight-stream/moonlight-qt) (GPL-3.0);
the Xbox protocol as documented by the open-source clients
[unknownskl/xbox-xcloud-player](https://github.com/unknownskl/xbox-xcloud-player), [Greenlight](https://github.com/unknownskl/greenlight),
[xal-node](https://github.com/unknownskl/xal-node) and [XStreaming](https://github.com/Geocld/XStreaming) (MIT; SlimePlay's Xbox code is
written from their descriptions, not copied); the sharpening pass after AMD's
[FidelityFX Super Resolution 1](https://github.com/GPUOpen-Effects/FidelityFX-FSR) RCAS (MIT; notice in `Sources/Render/Shaders.metal`);
OpenSSL (Apache-2.0); Opus (BSD-3-Clause); nanopb (zlib); Jerasure and GF-Complete (BSD-3-Clause).
