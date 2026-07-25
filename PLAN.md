# Plan: Speaker Bleed Reduction in Mixdown

## Problem

When recording with open speakers, the microphone picks up the system audio
acoustically. The mic track then contains a delayed, room-filtered copy of the
system audio, and the mixdown sums that copy with the clean system track,
producing an audible doubling artifact. The raw tracks are individually fine;
only the mix is affected.

Headphones eliminate the problem at the source and remain the recommended
setup, but open-speaker use is a requirement here, so the mix needs a software
mitigation.

## Decisions already made

- One outcome-named flag, `--reduce-bleed`, not one flag per mechanism. The
  flag names what the user wants, so the implementation underneath can be
  upgraded later without breaking the CLI.
- Bleed reduction runs at mixdown time only. Raw track files are never
  processed; they remain the pristine primary artifact and any processing can
  be re-run with different settings.
- Capture-time echo cancellation (AVAudioEngine voice processing) is rejected
  regardless of whether it works: it would bake irreversible processing into
  the archived mic track, its cancellation of other applications' audio on
  macOS is unverified, and it colors the mic sound.
- Naive align-and-subtract is rejected: the acoustic path (speaker, room,
  microphone response) filters the bleed, so static subtraction cancels almost
  nothing. Cancellation requires an adaptive filter, which is deferred to
  phase 2.
- A standalone `mix` subcommand is added so bleed reduction and gain changes
  can be applied and re-applied to existing recordings.

## CLI changes

### New subcommand: `audiorec mix`

```
audiorec mix <system-track> <mic-track> [--output <file>] [--system-gain <g>] [--mic-gain <g>] [--reduce-bleed <strength>]
```

- Two positional arguments: the system track file, then the mic track file.
- `--output` names the m4a file directly (a single file, so no directory and
  prefix split). Default: the system track's name with a `-system` suffix
  replaced by `-mix` when present, otherwise the system track's basename plus
  `-mix.m4a`, in the system track's directory.
- `--system-gain` and `--mic-gain` behave exactly as in `record --mix`.
- `--reduce-bleed` takes `light`, `normal`, or `aggressive`. Omitted means no
  bleed processing, matching current behavior.

### Change to `audiorec record`

- `record --mix` gains the same `--reduce-bleed <strength>` option and passes
  it through to the shared mixdown path.
- Validation: `--reduce-bleed` without `--mix` is a usage error, same rule as
  the gain flags.

## Status

Phase 1 is implemented. Verified against synthetic tracks carrying a bleed
stand-in at a frequency distinct from the system audio, so bleed survival and
near-voice survival could be measured separately per segment:

| Segment | light | normal | aggressive |
| --- | --- | --- | --- |
| far-end only, bleed | -20.0 dB | -40.1 dB | muted |
| near only, near voice | unity | unity | unity |
| double-talk, near voice | -6.0 dB | -12.0 dB | -18.0 dB |

The no-bleed control (a stand-in for a headphone recording) reported an envelope
correlation of -0.16, below the detection threshold, and was mixed unprocessed.

Phase 2 has not been started and remains contingent on how phase 1 performs on
real recordings.

## Phase 1: sidechain ducker

A gate/ducker applied to the mic signal during mixdown, keyed by the system
track. It does not cancel bleed; it attenuates the mic when the mic is likely
carrying only bleed, which removes the artifact where it is most audible
(passages where only the far end is speaking) and relies on masking during
double-talk.

### Architecture

New type `BleedReducer` in `Sources/audiorec/Output/BleedReducer.swift`. It
reads the mic track and the system track, computes a time-varying gain for the
mic, and writes a processed mic track to a temporary CAF file. The existing
`MixdownProcessor` then consumes the processed file unchanged. This keeps the
ducker and the mixer separated; `MixdownProcessor` is not modified. The
temporary file is deleted after the mix is written.

### Signal processing

- Envelope followers on both tracks: RMS over 10 ms windows (`vDSP_rmsqv`),
  smoothed with fast attack (about 5 ms) and slow release (about 200 ms).
  Envelope timing is computed in seconds, so differing track sample rates need
  no cross-rate conversion.
- The acoustic delay between system playback and mic pickup (roughly 5 to
  50 ms) is not estimated. Instead the system-activity signal is extended with
  a hold of about 100 ms on both sides, which covers the delay at gating
  granularity.
- The sidechain reference is the hold-extended **raw** system envelope, not the
  release-smoothed one. Using the smoothed envelope was measured to keep the
  reference above the activity floor for several hundred milliseconds after the
  far end stopped, ducking the first words of the reply by up to 12 dB. The hold
  supplies the intended tail; the release time constant must not.
- Per-window decision:
  - System inactive: mic gain is unity.
  - System active and mic envelope below the bleed threshold (a multiple of
    the system envelope): the mic is presumed bleed-only; attenuate hard.
  - System active and mic envelope above the threshold: double-talk; duck
    partially rather than mute, to keep the near voice natural.
- Gain transitions are ramped per sample between windows to avoid zipper
  noise.

### Strength presets

| Preset | Bleed-only attenuation | Double-talk duck |
| --- | --- | --- |
| light | -20 dB | -6 dB |
| normal | -40 dB | -12 dB |
| aggressive | mute | -18 dB |

Detection is deliberately not part of the preset. An earlier draft varied a
threshold bias per preset, making `aggressive` more willing to classify a window
as bleed-only. Measurement showed that this silences the near speaker: with a
bias of 4.0, genuine double-talk fell below the threshold and the near voice was
muted outright rather than ducked 18 dB. Since a ducker applies one gain to the
whole microphone signal, a trigger-happy classifier cannot remove more bleed, it
can only destroy more near speech. The threshold bias is therefore a single
conservative constant (2.0) shared by all presets, which errs toward leaving
bleed audible rather than toward deleting the near voice.

### Constraints

- Pure vDSP and Accelerate; no new dependencies.
- No changes to the capture path, writers, or track file format.
- Swift 6 strict concurrency, zero warnings, same as the rest of the package.

## Phase 2 (contingent): adaptive echo cancellation

Only if phase 1 is judged insufficient on real recordings. The mixdown holds an
unusual advantage: the clean system track is the exact reference signal for the
bleed, on the same clock as the mic track, and processing is offline so it can
be non-causal and multi-pass.

- Replace the internals of `--reduce-bleed` with a partitioned-block
  frequency-domain NLMS adaptive filter: delay estimated once by
  cross-correlation, filter tail covering the room response, the phase 1 ducker
  retained as the residual echo suppressor.
- Realistic cancellation depth is 15 to 25 dB, limited by speaker
  nonlinearity; combined with the residual suppressor this is normally enough
  to remove the doubling perception entirely.
- The choice between hand-rolled NLMS and a vendored C library (speexdsp, or
  extracting WebRTC AEC3) is deferred until this phase begins. It is the point
  where the no-third-party-dependencies rule would be reconsidered.
- The CLI does not change: same flag, same presets, better internals.

## Documentation changes

- README: new section describing speaker bleed, recommending headphones as the
  real fix, and documenting `--reduce-bleed` and the `mix` subcommand.
- README known limitations: note that bleed reduction is a ducker, not echo
  cancellation, and what that means for double-talk.

## Acceptance criteria

- A speakers-open recording mixed with `--reduce-bleed normal` has no audible
  doubling during far-end-only speech.
- Double-talk passages remain intelligible with the near voice dominant.
- Raw track files are byte-identical whether or not bleed reduction is used.
- `audiorec mix` reproduces `record --mix` output exactly when given the same
  inputs, gains, and no `--reduce-bleed`.
- No new dependencies in phase 1; package builds with zero warnings under
  Swift 6 strict concurrency.

## Out of scope

- Real-time or capture-time processing of any kind.
- Changes to the capture architecture or track file formats.
- Loudness normalization, compression, or any mix processing beyond gains and
  bleed reduction.
