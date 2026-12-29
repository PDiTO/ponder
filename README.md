<div align="center">
  <img src="macos/assets/AppIcon.svg" width="96" height="96" alt="Ponder icon" />
  <h1>Ponder</h1>
  <p><strong>Ultra-low-latency voice dictation for macOS.</strong><br/>Run completely on-device with Apple Silicon Core ML, or pair with a Linux CUDA server over LAN or Tailscale.</p>
</div>

---

Ponder is a native SwiftUI/AppKit menu-bar dictation app backed by NVIDIA **Parakeet TDT 0.6B v3** (via Rust + [`scriptrs`](https://crates.io/crates/scriptrs)). Hold a key, speak, release, and text lands at your cursor in ~100–200 ms without leaving your microphone open when idle or hijacking your AirPods.

## How it works

<p align="center">
  <img src="docs/architecture.svg" alt="Ponder architecture: Client-only Core ML mode and Client + Linux CUDA Server mode" width="100%" />
</p>

### Key design choices

- **Closed mic when idle:** Uses a pre-bound CoreAudio HAL C callback (`AudioDeviceCreateIOProcID` with 128-frame buffers) instead of `AVAudioEngine`. Mic capture starts in **~52 ms** (vs ~300–600 ms with `AVAudioEngine`), with zero orange mic dot while idle.
- **Instant feedback:** Pre-warmed `96×34` floating HUD capsule appears in **< 2 ms** and morphs cleanly in place from live audio bars to the millisecond readout. Start/stop chimes run on a CoreAudio `DefaultOutput` AudioUnit (**~29 ms** cold, **~1–3 ms** warm, 0% idle CPU).
- **Focus-safe paste:** Captures your active app and Accessibility target before transcription. If you switch windows while waiting, Ponder keeps the transcript in History instead of pasting into the wrong app. Your clipboard is restored automatically after pasting, and `⇧⌘V` re-pastes your last dictation anytime without touching the clipboard.
- **Zero-loss recovery:** If a network or transcription request fails, the raw 16 kHz audio clip is saved locally for 7 days so you can retry with one click.
- **Local history, with audio:** Every dictation's text is kept in **Settings -> History** for 7 days. By default its audio is kept for the same 7 days as a 16 kHz mono WAV in `~/Library/Application Support/Ponder/recordings/`, next to the transcript, so you can replay a take or benchmark models against it. Audio is capped at 1 GB (oldest deleted first), is deleted with its transcript and by **Clear History**, and the saved files are never uploaded anywhere. To stop saving it, turn off **Settings -> History -> Keep audio for 7 days**; Ponder then offers to delete the audio already saved.
- **Per-app mic pinning:** Pin a dedicated desk mic (e.g. Wave XLR) so Bluetooth headsets stay in A2DP stereo and never drop into low-quality HFP call mode.
- **Fast deterministic text cleanup:** Optional < 1 ms post-processing in `ponder-core` (enabled by default, toggleable under **Settings -> Engine -> Text cleanup**) converts spoken versions (`v0.2.0`), decimals (`0.2`), alphanumeric codes (`T3`, `T3456`, `M5 Max`, `RTX 2080 Ti`), numbers 10+ (`120`, `1,000`), percentages (`50%`), technical units (`35 ms`), and strips hesitation fillers (`um`, `uh`) before custom Vocabulary rules run. It also resolves explicit spoken corrections: "send it Tuesday, no wait, Wednesday" becomes "Send it Wednesday", and "scratch that" drops the abandoned clause. A correction is only applied when the words on both sides of the marker clearly line up (two numbers, two days, two names, or a repeated word like "on"); otherwise the text is left as spoken.

### Measured latency (M5 Max Mac Studio + RTX 2080 Ti over Tailscale)

| Stage | Measured |
| --- | --- |
| Hotkey -> floating HUD | **< 2 ms** |
| Hotkey -> chime audio | **~29 ms** cold / **~1–3 ms** warm |
| Hotkey -> first mic sample | **~52 ms** (closed mic when idle) |
| Server inference (Parakeet TDT v3 CUDA) | **~50–100 ms** (~150–450× real-time) |

---

## Option 1: Client-only on Apple Silicon (no server needed)

You can run Ponder standalone on any Apple Silicon Mac (macOS 14+). Everything stays 100% local and offline.

### Install from GitHub Releases

1. Download `Ponder-v0.3.4-macos-arm64.zip` from the [Releases](https://github.com/PDiTO/ponder/releases) page (Developer ID signed and Apple notarized).
2. Unzip, move `Ponder.app` into `/Applications/`, and open it.
3. Click the Ponder menu bar icon and grant **Accessibility** (for the global hotkey and paste) and **Microphone**. Permissions persist across future updates.
4. Open **Settings -> Engine -> Local model** and click **Download** (~600 MB Parakeet TDT v3 Core ML model). The local helper loads on demand and uses 0 MB RAM when you switch to Network mode.
5. Ponder opens when you log in. To change that, use **Settings -> General -> Open at login**.

### Build the Mac app from source

Requires Xcode / Swift 5.9+ and Rust (`rustup`).

```bash
git clone https://github.com/PDiTO/ponder.git
cd ponder
./macos/build-app.sh
cp -R macos/build/Ponder.app /Applications/Ponder.app
open /Applications/Ponder.app
```

> **Tip for rebuilding locally:** `macos/build-app.sh` automatically signs with your `Apple Development` certificate if one is installed in your login keychain (or pass `CODESIGN_IDENTITY="..."`). That keeps macOS Accessibility permissions intact across rebuilds so you don't have to re-grant them.

---

## Option 2: Client + Linux CUDA Server (fastest + multi-Mac sync)

If you have a Linux machine with an NVIDIA GPU on your LAN or Tailscale network, run `ponder-server` there and point as many Macs at it as you like.

### 1. Build and install `ponder-server` on Linux

Requires Rust (`rustup`) and CUDA libraries (e.g. `/usr/local/cuda/lib64`).

```bash
git clone https://github.com/PDiTO/ponder.git
cd ponder
cargo build --release -p ponder-server
mkdir -p ~/.local/bin
cp target/release/ponder-server ~/.local/bin/ponder-server
```

On first run, `ponder-server` downloads the Parakeet TDT 0.6B v3 weights into `~/.cache/ponder` (or `$PONDER_MODELS_DIR`).

### 2. Run as a `systemd` user service

```bash
mkdir -p ~/.config/systemd/user
cp deploy/ponder-server.socket deploy/ponder-server.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now ponder-server.socket
systemctl --user enable ponder-server.service
```

systemd owns port 8765 and starts `ponder-server` when a request arrives. After 15 minutes without dictation the server exits, which frees all of its GPU memory. The Mac sends `POST /v1/warm` the moment you press the hotkey, so the model reloads (about 1 s) while you're still speaking. Connections that arrive while the server is starting or exiting wait in the socket's queue instead of failing.

To change the timeout, edit `PONDER_IDLE_MINUTES` in `~/.config/systemd/user/ponder-server.service`, then run `systemctl --user daemon-reload && systemctl --user restart ponder-server`. Set it to `0` to keep the model loaded all the time, as earlier versions did.

To free the GPU right away, run `systemctl --user stop ponder-server`. The next dictation starts it again.

Check health:

```bash
curl http://127.0.0.1:8765/health
```

Environment variables supported by `ponder-server`:

| Variable | Default | Description |
| --- | --- | --- |
| `PONDER_IDLE_MINUTES` | `15` under systemd, `0` otherwise | Minutes without dictation before the server exits to free GPU memory. `0` keeps the model loaded. Only works with `ponder-server.socket`, which restarts the server on the next request. |
| `PONDER_BIND` | `0.0.0.0:8765` | Bind address and port when not started by `ponder-server.socket` |
| `PONDER_MODELS_DIR` | `~/.cache/ponder` | Directory for downloaded Parakeet weights |
| `PONDER_VOCAB` | `~/.config/ponder/vocab.json` | Shared vocabulary JSON file |

### 3. Connect your Mac(s)

1. Open **Ponder -> Settings -> Engine**.
2. Switch to **Network**, enter your server URL (e.g. `http://your-gpu-host.tailnet.ts.net:8765`), and click **Test**.
3. Optionally install the **Local model** below and keep **Auto-fallback to Local** enabled so dictation keeps working seamlessly when you're offline.
4. The popover footer shows the app's version. The bottom of the Settings sidebar shows it with the server's, marked **older** when the server needs updating.

---

## Hotkeys & controls

| Action | Default | Configurable |
| --- | --- | --- |
| **Dictate** | `⌥⌘` (either Option + either Command) | Right `⌥`, Right `⌘`, `Fn`, `⌃Space` |
| **Hold to talk** | Hold >= 280 ms, release to transcribe | Shortcuts like `⌥⌘I`, `⌥⌘V`, `⌥⌘Esc`, `⌥⌘`-click pass through |
| **Tap to toggle** | Quick tap < 280 ms to start, tap again to stop | `Esc` cancels active recording |
| **Paste last transcript** | `⇧⌘V` | `⌃⌘V`, `⌥⇧V`, or Off |

---

## Transcribe a recording

Ponder can also transcribe an audio or video file, such as an hour-long meeting. There are two ways in:

- Drag the file from Finder onto the Ponder menu bar icon.
- In **Settings -> History**, click **Transcribe file…**, or drop files anywhere on the History page.

Ponder reads m4a, mp3, wav, aiff, caf and flac, and the audio of mp4, mov and m4v videos. macOS 27 also reads Ogg and Opus. WebM and MKV don't work. Ponder cuts the audio into pieces of up to two minutes at pauses and sends them one after another through your current engine, Text cleanup and Vocabulary, so there's no length limit. A 65 minute recording takes about 30 s on the local model. The floating capsule shows the file's name and position, and History shows the same with a Cancel button.

When it's done, Ponder copies the whole transcript to the clipboard without pasting it, and saves it in History under the file's name, with a blank line at each cut. It doesn't copy the file's audio. Dictation always goes first. If you dictate while a file is running, the file waits, and your dictation waits for at most the one piece already in flight. Several files run one at a time, and each one is copied as it finishes. If a piece keeps failing or you cancel, History keeps the text so far, marked incomplete.

---

## Vocabulary: Words vs Replacements

Both run in Rust right after transcription on the server and on the local Core ML helper, and sync automatically across every Mac connected to the same server:

| Feature | Use it for | Example |
| --- | --- | --- |
| **Words** | Proper nouns, camelCase, acronyms, dotted or hyphenated names. Ponder auto-generates spoken variants. | `AVAudioEngine` fixes `"av audio engine"` and `"a v audio engine"`; `whisper.cpp` fixes `"whisper dot cpp"` |
| **Replacements** | Phonetic mishearings or shorthand (`heard -> written`). Overrides auto-generated Word rules. | `rtx 2080 t` -> `RTX 2080 Ti`, `p dito` -> `PDiTO` |

With **Text cleanup** on, Words also fix close mishearings of up to three spoken words, so `Tailscale` fixes `"tail skale"` and `Parakeet` fixes `"parakete"`. To stay safe this only applies to Words of six or more letters, needs the heard text to sound alike and be one or two letters off, and never rewrites an ordinary English word (`Ponder` leaves `"wonder"` alone); Replacements always match exactly.

When running in **Network** mode, edits push immediately to `PUT /v1/vocab` on the server and pull automatically on startup, wake, or refresh across your other Macs. Edits made in **Local** mode stay queued and push automatically when you connect to a server.

---

## Server API

- `GET /health`: Server status, host name, engine, model, vocab counts, `model_loaded` and `idle_minutes`. Never loads the model.
- `POST /v1/warm`: Resets the idle timer and starts loading the model in the background if it isn't loaded. Returns immediately.
- `POST /v1/transcribe`: Raw `audio/pcm` (16 kHz mono s16le) or `audio/wav` returning JSON with `text`, `raw_text`, and per-stage `timings_ms` (optional `?cleanup=off|fast` and `?raw=true`)
- `POST /v1/audio/transcriptions`: OpenAI Whisper-compatible multipart endpoint
- `GET /v1/vocab` & `PUT /v1/vocab`: Read and update shared `words` and `aliases`

---

## Project layout

```text
crates/
  ponder-core/     Shared PCM/WAV decode, silence detection, vocabulary normalizer
  ponder-server/   Linux CUDA HTTP server (axum + scriptrs Parakeet TDT v3)
  ponder-local/    macOS Core ML helper (status, download, remove, localhost serve)
macos/
  PonderApp/       Native SwiftUI/AppKit macOS menu-bar client
  assets/          AppIcon.svg, AppIcon-1024.png, MenuBarIcon.svg
  build-app.sh     Assembles and signs macos/build/Ponder.app
deploy/
  ponder-server.socket
  ponder-server.service
```

## License

MIT. See [LICENSE](LICENSE).
