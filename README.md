# macos-audio-recorder

Swift CLI that records macOS system audio and microphone to separate tracks using ScreenCaptureKit. No virtual audio driver, no aggregate device.

The executable is named `audiorec`. The primary use case is recording video conference calls: system (application) audio and the microphone are captured simultaneously through a single `SCStream`, written to separate lossless CAF track files, and optionally mixed down to a single AAC file afterwards. Nothing is ever mixed live.

## Requirements

- macOS 15 or later (developed and tested on macOS 26.5, Apple Silicon)
- Xcode toolchain with the macOS 15+ SDK (`swift build` from the command line is sufficient)
- No third-party dependencies except swift-argument-parser, resolved automatically

## Build and sign

```
make
```

This builds the release binary, embeds the `Info.plist` into the `__TEXT,__info_plist` section (done by linker flags in `Package.swift`), code signs it, and verifies both. The binary lands at `.build/release/audiorec`; copy it anywhere on your `PATH`.

Build from the package root. The linker flag that embeds `Resources/Info.plist` uses a path relative to the package root, so `swift build` invoked from another directory will fail to find it.

Signing uses an ad-hoc identity by default because that requires no certificate. Ad-hoc signing changes the binary's signature on every rebuild, and macOS then treats each build as a different program, which re-triggers the permission prompts. To keep permission grants across rebuilds, sign with a stable identity:

```
make IDENTITY="Apple Development: Your Name (TEAMID)"
```

Any codesigning certificate in your keychain works, including a self-signed one created with Keychain Access (Certificate Assistant > Create a Certificate > Code Signing).

## First-run permission grant

The tool needs two permissions:

- Screen Recording (named "Screen & System Audio Recording" in current System Settings). ScreenCaptureKit gates all capture behind this, including microphone-only capture.
- Microphone, only when the microphone track is enabled.

Run the interactive one-time setup from a local GUI session:

```
audiorec permissions
```

This reports the current state, triggers the consent prompts where possible, and exits non-zero if either permission is missing. Screen Recording consent cannot be granted programmatically: it requires a one-time interactive approval in the prompt or System Settings, or an MDM PPPC configuration profile. The prompt will not appear over SSH. There is no headless path. Once granted, unattended runs work.

If a prompt was previously denied, macOS will not prompt again; flip the toggle manually in System Settings under Privacy & Security.

## Usage

### audiorec record

```
audiorec record                                  Record everything until Ctrl-C
audiorec record --duration 3600                  Stop after one hour
audiorec record --target-bundle-id us.zoom.xos   Only Zoom's audio, plus the mic
audiorec record --no-mic                         System audio only
audiorec record --no-system                      Microphone only
audiorec record --mic-device <uid>               Specific microphone (uid from "audiorec devices")
audiorec record --output ~/Recordings --name standup
audiorec record --mix --mic-gain 1.5 --system-gain 0.8
audiorec record --mix --reduce-bleed normal      Recording on speakers, not headphones
audiorec record --quiet
```

Two track files are always written separately, never mixed live:

- `<name>-system.caf` - system audio
- `<name>-mic.caf` - microphone

`<name>` defaults to a timestamp such as `20260724-153042`. The files are 32-bit float PCM CAF at whatever sample rate and channel count the streams actually deliver; formats are read from the incoming buffers, not assumed. CAF survives an unclean termination far better than containers that require a finalized header.

On `SIGINT` (Ctrl-C) or `SIGTERM` the writers are finalized cleanly, the written paths are reported, and the exit code is 0. Elapsed time and per-track peak levels are printed to stderr every two seconds unless `--quiet` is given. If the stream fails mid-capture (display reconfigured, target application quit, audio device removed), whatever was captured is finalized and the exit code is non-zero.

`--mix` produces `<name>-mix.m4a` (stereo AAC, 192 kbps) as a discrete second step after the track files are finalized. The mixdown resamples each track to the higher of the two sample rates; `--mic-gain`, `--system-gain`, and `--reduce-bleed` apply only during mixdown and are invalid without `--mix`. See Speaker bleed below for `--reduce-bleed`.

### audiorec mix

```
audiorec mix session-system.caf session-mic.caf
audiorec mix session-system.caf session-mic.caf --reduce-bleed normal
audiorec mix session-system.caf session-mic.caf --output ~/Desktop/call.m4a --mic-gain 1.5
```

Mixes two already-finalized track files into one m4a. This is the same mixdown that `record --mix` performs, exposed separately so a mix can be produced or re-produced afterwards with different gains or bleed reduction, without recording again. The track files are only read, never modified, so you can try several settings against the same recording.

With `--output` omitted, the output name is derived from the system track: a trailing `-system` is replaced with `-mix`, so `20260724-235014-system.caf` becomes `20260724-235014-mix.m4a` in the same directory.

## Speaker bleed

If you record with open speakers rather than headphones, the microphone also picks up the system audio acoustically. The mic track then holds a delayed, room-filtered copy of the far end, and summing it with the clean system track in the mix produces an audible doubling or slap-back echo. The individual track files are unaffected; only the mix is.

Headphones eliminate this at the source and remain the recommended setup. When that is not possible, `--reduce-bleed` attenuates the microphone during passages where it appears to be carrying only bleed:

```
audiorec mix session-system.caf session-mic.caf --reduce-bleed normal
```

| Strength | Bleed-only passages | Overlapping speech |
| --- | --- | --- |
| light | -20 dB | -6 dB |
| normal | -40 dB | -12 dB |
| aggressive | muted | -18 dB |

This is a sidechain ducker keyed by the system track, not echo cancellation. It removes the artifact where only the far end is speaking, which is where doubling is most audible. When both parties speak at once it attenuates the whole microphone signal by the smaller amount shown above, because a single gain cannot separate your voice from the bleed underneath it; some doubling therefore remains during overlapping speech, masked by the two voices.

The strengths differ only in attenuation depth, never in how readily a passage is judged to be bleed. Detection is deliberately conservative in all three, because leaving some bleed audible is recoverable while cutting a speaker off mid-sentence is not.

Before processing, the two envelopes are correlated to confirm bleed is actually present. If it is not, as when the recording was made on headphones, the microphone track is mixed unchanged and the reason is reported. Passing `--reduce-bleed` to a headphone recording is therefore harmless.

### audiorec devices

```
audiorec devices
audiorec devices --json
```

Lists microphone input devices with the unique IDs accepted by `--mic-device`, and running applications with the bundle identifiers accepted by `--target-bundle-id`. Application enumeration goes through ScreenCaptureKit and therefore requires the Screen Recording permission; microphone enumeration does not.

### audiorec permissions

```
audiorec permissions
```

Reports the TCC authorization state for Screen Recording and Microphone, triggers the consent prompts if not yet decided, and exits non-zero if either is missing.

## Known limitations

- ScreenCaptureKit has no audio-only mode. A content filter over a display is required, so an unavoidable video stream runs alongside the audio; it is configured to 2x2 pixels at one frame per second and its frames are discarded.
- Screen Recording permission is required even for microphone-only capture, because the microphone is captured through the same `SCStream`.
- System audio delivery is capped at 48 kHz by ScreenCaptureKit.
- The tool's own process audio is excluded from system capture, so its output can never feed back into the recording.
- `--reduce-bleed` is a ducker, not echo cancellation. It cannot remove bleed from underneath your own voice, so overlapping speech keeps some doubling; see Speaker bleed.
- Ad-hoc signed builds re-trigger permission prompts after every rebuild; see Build and sign.
- A bare `swift build` binary works, but only `make` (or an equivalent codesign invocation) produces the signed binary with the embedded bundle identifier that keeps TCC grants attached to the tool rather than to the invoking terminal.

## Recording consent

This tool records without the in-call recording indicator that conferencing applications display for their own recording features. Recording participants generally requires their consent, and in some jurisdictions the consent of every party on the call. You are responsible for complying with the laws that apply to you.
