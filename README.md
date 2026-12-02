# trackpad-subwoofer

Turns the Mac's Force Touch trackpad into a **subwoofer**, driven by the **system's audio output**.

```
system output  →  low-pass  →  bass gate  →  bass envelope + pitch  →  haptic motor  →  glass
```

Play music with a beat on, and the trackpad rumbles with the bass. Put it on a table, mute the
speakers, and feel the low end through the glass.

Built from the same idea as [nospeaker](https://github.com/os6/nospeaker) — that project makes the
trackpad *talk*; this one makes it *rumble*.

---

## Build

### Just download it

Grab the latest release and run it:

```sh
curl -fsLO https://github.com/Jimmytheprofessionaldumbass/trackpad-subwoofer/releases/latest/download/trackpad-subwoofer.zip
unzip trackpad-subwoofer.zip
./trackpad-subwoofer
```

Universal binary (Apple Silicon + Intel), macOS 14.2 or later. It is ad-hoc signed but **not
notarized**, so Gatekeeper may stop it the first time — right-click → Open, or build it yourself
below.

### Build from source

Needs Xcode or the Command Line Tools:

```sh
xcode-select --install      # if you don't have it
git clone https://github.com/Jimmytheprofessionaldumbass/trackpad-subwoofer
cd trackpad-subwoofer
./build.sh
```

## Run

```sh
./trackpad-subwoofer                 # rumble with whatever the Mac is playing
./trackpad-subwoofer --dry-run       # same analysis, but the trackpad stays still
./trackpad-subwoofer --selftest      # verify the filter, pitch tracking and tone shapes (no sound)
./trackpad-subwoofer --check         # what this Mac can do: haptics + capture path
./trackpad-subwoofer --help          # every option
```

`ctrl-c` stops it.

**Nothing is captured from the microphone by default.** The program captures what the system is
playing (with a CoreAudio process tap), so it hears your music, not your room.

### Not sure it's hearing your music?

Run `./trackpad-subwoofer --explore`. It opens a small read-only tool that lists every output
device (marking the default one — that's where your music is going) and then lets you watch a live
level meter on the system audio, or on any microphone, for comparison.

That distinction is the whole point. For a long time this program looked like it worked while it
was actually listening to the **microphone**, so a silent room produced a quiet 43 Hz rumble that
read like bass. The explorer makes the difference obvious: play music and the SYSTEM AUDIO meter
jumps; stay quiet and it falls to the floor.

```
  SYSTEM AUDIO: RMS  -13.4 dB   bass  60%   -> MUSIC (bass-heavy)
  ███████████████████████·····
```

It also needs Screen Recording permission (same as the main program), and it never plays a sound.

### Try it

1. Put the Mac on a table (or hold it — you'll feel it either way).
2. Play something with a beat. Music with a strong low end works best.
3. `./trackpad-subwoofer` and leave it running.

Start with `--dry-run` if you'd rather watch the meter first — it prints what the analyser sees
without moving anything. The meter shows the bass level in dB, the detected fundamental, and the
drive strength:

```
  bass -17.1 dB   f0  93.8 Hz   drive  93.8 Hz   level 0.80   conf 0.98   peak   7.5 dB
```

`peak` is the bass gate's bandwidth test: how far the loudest sample of the original signal sticks
out above the bass band. Under 18 dB it is bass; a click or a knock lands at 27 dB or more and is
refused.

If it feels more like a buzzer than bass, lower `--cutoff` and `--max-hz`. If it's too subtle,
raise `--gain` (or `--max-level`, up to 1.0).

## Options

| Option | Default | What it does |
|---|---|---|
| `--source WHICH` | `output` | `output` = what the system is playing, via the low-latency CoreAudio process tap. `screen` = the same audio via ScreenCaptureKit (~55 ms slower). `input` = the microphone. |
| `--exclude-app NAME` | — | Don't capture audio from apps whose bundle id contains `NAME`. |
| `--cutoff HZ` | 120 | Low-pass corner — the top of the sub band. Lower = more muffled, deeper. |
| `--highpass HZ` | 20 | DC blocker corner. Keeps infrasonic rumble out of the envelope. |
| `--min-hz HZ` | 93.75 | Lowest frequency the motor is asked to make. This is the hardware's real floor — see below. |
| `--max-hz HZ` | 150 | Highest frequency the motor is asked to make. |
| `--waveform WHICH` | `sine` | Tone shape: `sine`, `square` or `sawtooth`. Square and sawtooth carry harmonics, which is what makes a low fundamental audible. |
| `--floor-db DB` | -55 | Input level treated as silence. |
| `--ceiling-db DB` | -12 | Input level that means full drive. |
| `--gamma G` | 1.5 | Response curve. Higher = less eager, more "only the loud bass". |
| `--gain G` | 1.0 | Overall drive multiplier. |
| `--max-level L` | 0.8 | Hard ceiling on motor strength (0…1). |
| `--kick` | off | Fire a swept "kick" on each bass hit instead of following the bass. See below. |
| `--kick-ms MS` | 95 | Total kick length. |
| `--kick-hz HZ` | 220 | Where the kick's pitch sweep starts (it falls to `--min-hz`). |
| `--onset-db DB` | 5 | How far the bass must jump above its running level to count as a hit. |
| `--harmonic N` | 0 | Add a tone N× the fundamental, so it is audible as well as felt. |
| `--harmonic-amp A` | 0.35 | How loud that harmonic is, relative. |
| `--attack S` | 0.010 | Envelope attack time, seconds. |
| `--release S` | 0.120 | Envelope release time, seconds. |
| `--dry-run` | — | Capture and analyse, but don't drive the trackpad. |
| `--explore` | — | Open `device-explorer`: see what this Mac is playing and which device carries it. Read only, no sound. |
| `--selftest` | — | Verify the filter, pitch tracking and tone-shape encoding. No device, no sound. |
| `--check` | — | Report the haptic and capture paths, then exit. Captures nothing. |
| `--list-devices` | — | List input devices, then exit. |
| `--device WHICH` | default input | Which device to listen to in `--source input` mode: a device id, or part of its name. |
| `--fixed-hz HZ` | follow pitch | Drive one fixed frequency instead of tracking the bass pitch. |
| `--no-feedback-guard` | on | Don't damp the motor when it starts hearing itself (mic mode only). |
| `--feedback-decay DB` | 1.0 | How far the level may drift over the lock window and still count as a held hum. |
| `--no-meter` | — | No level meter. |
| `--external` | — | Drive an external Magic Trackpad instead of the built-in one. |

### Recipes

```sh
# deeper, for techno
./trackpad-subwoofer --cutoff 90 --max-hz 110 --gamma 1.2

# wider, for funk and R&B
./trackpad-subwoofer --cutoff 180 --max-hz 220 --ceiling-db -16

# audible as well as felt
./trackpad-subwoofer --harmonic 3 --harmonic-amp 0.5

# louder: square wave carries harmonics the trackpad can actually make
./trackpad-subwoofer --waveform square

# don't wake the whole house
./trackpad-subwoofer --floor-db -45 --max-level 0.5

# one steady tone you can feel, no pitch tracking
./trackpad-subwoofer --fixed-hz 94

# rumble with the room instead of the computer (uses the microphone)
./trackpad-subwoofer --source input

# don't let the program hear itself if you play music from a browser tab
./trackpad-subwoofer --exclude-app com.google.Chrome
```

## How it works

1. **Capture the system output.** This uses a **CoreAudio process tap** read by an `AudioDevice`
   IOProc: `AudioHardwareCreateProcessTap` with a `CATapDescription`, wrapped in a private
   aggregate device, with the IOProc attached to the aggregate.

   Measured: **0.77 ms** from render time to arrival, with a 5.33 ms buffer. That matters because
   `--source screen` (ScreenCaptureKit, below) adds **~55 ms**, which puts the haptics audibly
   behind the beat.

   `--source screen` still works and is the fallback if the tap ever fails: ScreenCaptureKit
   (`SCStream` with `capturesAudio = true`) needs Screen Recording permission, and macOS 13 rather
   than 14.2, but it is far slower.
2. **Mono mix** → **DC blocker** (one-pole high-pass at 20 Hz) → **8th-order Butterworth low-pass**
   (four biquads, Q = 0.510 / 0.601 / 0.900 / 1.962, at 120 Hz). High frequencies are gone; only the
   sub band is left.
3. **The bass gate.** A level on its own is not a licence to drive the motor. A UI click, or a
   knock on the desk, is loud enough to cross the level floor — and the low-pass turns its
   broadband energy into a ringing tone that looks like a clean fundamental. So every window is
   checked against the *original* signal: the peak has to be in the bass band (the ratio of the
   original peak to the filtered peak stays under 18 dB) and the bass-band energy has to be
   sustained rather than a transient (crest factor under 9 dB). Real music clears both by 15 dB
   or more; a click misses by 10 dB or more. A window that fails the gate drives nothing.
4. **Envelope.** RMS of the filtered signal → dBFS → normalised between `--floor-db` and
   `--ceiling-db` → gamma curve → gain, with fast attack and slow release so a kick drum hits hard
   and the rumble fades out.
5. **Pitch.** Normalised autocorrelation on the decimated filtered signal finds the fundamental
   (25 Hz up to twice the low-pass corner). It's slewed, not jumped, so the motor glides instead of
   clicking. The fundamental becomes the motor's drive frequency, clamped to `--min-hz`…`--max-hz`,
   and it only moves on windows the gate accepted — so the motor never buzzes at a frequency it
   has stopped hearing.
6. **Haptic.** `MultitouchSupport` (private framework, resolved with `dlopen`/`dlsym`):
   `MTActuatorCreateFromDeviceID` → `MTActuatorOpen` → `MTActuationCreateFromDictionary` →
   `MTActuationActuate`. Each segment is a whole number of cycles of the current drive frequency
   (capped at the encoder's 10.625 ms), so the sine never starts mid-cycle. The tone shape
   (`Sine`, `Square`, `Sawtooth`) goes in the same dictionary.

### `--kick` — event-driven, instead of a continuous tone

Following the bass pitch continuously makes the trackpad sound like **an oscillator**, because
that is what it is: one sine whose frequency tracks the music. It reads as a synth pad, not a drum.

`--kick` changes the model from *continuous* to *event-driven*. It watches the **1–4 kHz beater
band** — where a kick's click lives and where the bass never reaches — for a sharp rise above its
own running level. When one arrives it plays a short **swept boom**:

```
click  →  220 Hz, 2 ms, full amplitude      (the beater transient)
body   →  pitch falls 220 → 94 Hz          (exponential, front-loaded)
          amplitude falls faster than pitch
length →  ~95 ms, ~10 segments
```

Pitch and amplitude both drop fast, which is what makes a hit read as an impact rather than a
note. Segments are sized to fit the 10.625 ms encoder cap, so the sweep does not stutter.

### Why not watch the bass?

Because of **sidechaining**, which is standard in dance and rhythm-game music: the kick triggers a
compressor that *ducks the bass*, then lets it swell back over ~200 ms.

So at the instant a kick lands, the bass is at its **quietest**, and the bass is at its loudest
~35 ms later, on the compressor's release. A detector watching for a bass rise therefore fires
**late — on the release, not on the beat.** Measured on a synthetic 140 BPM track where bass and
kick were perfectly locked:

| detector | precision | recall |
|---|---|---|
| bass rise | 0.26 | 0.25 |
| 1–4 kHz beater attack | **0.98** | **1.00** |

That is the whole reason early `--kick` felt random on real music: it was watching a signal that
is *anti-correlated* with the event it wanted.

**What changed in v1.6: one press could fire twice.** The detector fired on any frame that cleared
the flux threshold. A single kick's decay stays above that threshold for several frames, so one
event produced two onsets. On a synthetic control that gave 276 onsets for 138 kicks (precision
0.500). Now it requires a **three-point local maximum** plus **hysteresis** — it will not re-arm
until the flux has decayed to half its peak. Same control: **138 onsets, precision 1.000**.

**What the score against the beat grid actually means.** That number was F ≈ 0.40 and seemed
disappointing. But the reference implementation (librosa's own onset detector) scores the same
F ≈ 0.40 against its own beat grid. Beats and onsets are different event sets by construction —
F(beat) cannot approach 1.0 for *any* detector. The real metrics that were measured:

On real tracks the beater detector is honest but not magic — it fires around the beat rate but
scores ~0.40 against one global tempo grid, because real music varies tempo and the 1–4 kHz band
also catches hi-hats and snares. Requiring bass presence as well raises precision to 0.72 but
collapses recall to 8/min, so it is not used. If it fires on hats, raise `--onset-db`.

Tuning:

- **Too few hits** → lower `--onset-db` (default 5 dB; 3 dB is busier).
- **Firing on everything** → raise `--onset-db`.
- **Firing on hi-hats but not kicks** → raise `--kick-level` (default 12 dB; the onset's beater-band
  level must be within this many dB of the recent peak). On a synthetic control, kicks measured
  −35 dB in the beater band and hats −54.5 dB — a 19.5 dB gap. On real music the gap is smaller
  (snares are louder than synthetic hats), so a value between 10–15 dB is a reasonable starting
  point; run `--selftest` to check the detector fires correctly on the built-in tone test.
- **Wrong character** → `--kick-hz` sets where the sweep starts (higher = clickier),
  `--kick-ms` its length (shorter = tighter).

Kick mode also polls every 8 ms instead of 25 ms and analyses a 32 ms window instead of 64 ms,
because reacting late is the whole problem it exists to fix.

**Latency, measured end to end on this Mac:** tap capture 0.77 ms, buffer 5.33 ms, analysis ~8 ms.
That is roughly an order of magnitude better than ScreenCaptureKit's ~55 ms, which is audible as
being off the beat.

### Notes on the range

The motor can't reproduce true sub-bass, so the program plays the trackpad's strong, felt range:
roughly **94–150 Hz**. Below that the Taptic engine just thuds; above it the glass gets buzzy
rather than deep. The default band is chosen so it *feels* like a subwoofer rather than sounding
like one.

**93.75 Hz is a hard floor, not a default.** This is measured against the encoder, not guessed
from Apple's tables. The frequency field is an 8-bit **period count at 24 kHz**, so the byte is
`round(24000 / f_Hz) - 1`, clamped to 0…255. Byte 255 means 24000/256 = **93.75 Hz** and
nothing below it can be represented. Apple's own actuation tables ask for 0.06 kHz (60 Hz) and
0.09 kHz (90 Hz) — **both encode to byte 255**, so they are indistinguishable after encoding and
both render at 93.75 Hz. Ask for less and you get 93.75 Hz, not less.

The grid is **linear in period**, so it is fine at the bottom and coarse at the top: below ~600 Hz
the steps are small, above it they are large (3.4 / 3.6 / 3.8 kHz all collapse to byte 5, i.e.
4 kHz). The drive is clamped to the hardware's real range (**93.75 Hz – 4 kHz**) so the meter
never claims a frequency the trackpad cannot produce.

**Durations are clipped at 10.625 ms.** Duration and delay are 8-bit counts of 24 kHz samples, so
the longest the encoder carries is 255 samples = 255/24 = **10.625 ms**. Anything longer is
silently truncated — which would leave audible gaps between tones, because the driver sleeps for
the full segment but the motor only plays the clipped part. Segments are therefore sized to fit
inside the cap.

The trackpad has no speaker — it has a motor that taps the glass. Driving it at 94–150 Hz makes
the glass move in slow thumps you can feel through a desk. `--waveform square` adds harmonics that
land in the trackpad's loudest octave (around 1 kHz), which is what turns a faint thump into
something you can actually hear.

### Ten things that bite when you build this

Worth recording, because each one cost a debugging round:

- **`AudioQueueNewInput` with a NULL device does not open "the tap". It opens the microphone.**
  The queue binds to `AQDefaultDevice`, the default *input* device, and reports exactly that if you
  ask it via `kAudioQueueProperty_CurrentDevice`. This shipped for a while: output mode looked
  plausible because the mic delivered a steady −44 dB of room noise with a ~43 Hz rumble, which
  reads like "quiet bass". It was the room. Always bind explicitly and always check what you got.
- **`AudioQueueSetProperty(kAudioQueueProperty_CurrentDevice, …)` wants the address of a variable
  holding a `CFStringRef`** — C semantics, `&uid`. Passing
  `Unmanaged.passUnretained(uid).toOpaque()` hands over the address of the CFString *object*, so
  CoreAudio reads an ISA pointer where it expects a `CFStringRef` and **segfaults**. It fails the
  same way whether you meant to succeed or not, which makes it look like a permissions problem.
- **The tap list needs `kAudioSubDeviceUIDKey`, not a literal `"uid"`.** Writing
  `kAudioAggregateDeviceTapListKey: [["uid": tapUID]]` compiles, creates a healthy 2-channel
  aggregate, and then **delivers no samples forever** — no error anywhere. The constant *is* the
  string `"uid"`, but the dictionary has to be built with the constant so the failure is visible.
  This one cost a full rewrite to ScreenCaptureKit before I found it.
- **An aggregate with a tap but no sub-device does not tick.** `AudioQueueStart` on it returns
  `-66628` and an IOProc attached to a *second* aggregate in the same process gets no callbacks.
  Adding any real device to `kAudioAggregateDeviceSubDeviceListKey` makes it run.
- **Only one tap per process delivers.** A second tap created later in the same process yields
  0 callbacks even with identical settings. Create it once.
- **The aggregate device must be private AND have `kAudioAggregateDeviceTapAutoStartKey: 1`.**
  With a public aggregate the tap never activates and the aggregate reports zero input channels.
  With auto-start missing, the same. The combination that works is `IsPrivateKey: 1` plus
  `TapAutoStartKey: 1`.
- **A tap's UID comes from `kAudioTapPropertyUID` ('tuid'), not `kAudioDevicePropertyDeviceUID`.**
  Asking a tap for a device UID doesn't return an error — it **crashes** CoreAudio (SIGSEGV inside
  the property marshaller).
- **The tone-type string is case-sensitive.** `"Sine"` encodes as type 1, `"Square"` as 2,
  `"Sawtooth"` as 3 — but `"sine"` or `"square"` silently become 0 (Gaussian). No error, just the
  wrong waveform, so the program maps its option to the exact dictionary string.
- **The feedback guard only matters in microphone mode.** With system-output capture there is no
  acoustic path from the motor back to the source, so no loop is possible. Switch to
  `--source input` and the built-in mic sits right next to the trackpad: the motor shakes the
  glass, the glass shakes the air, the mic hears the motor. The guard handles that (runaway → 150 ms
  mute; steady self-locked hum → halved drive), and `--device "BlackHole 2ch"` avoids the loop
  entirely.
- **A level gate is not a bass gate.** Early versions drove the motor whenever the filtered level
  crossed `--floor-db`, whatever the sound actually was. A knock on the desk is broadband, so the
  low-pass made a convincing-looking fundamental out of it — and because the pitch tracker only
  *updated* the frequency when it was confident, the motor kept buzzing at whatever it was already
  tracking. It started at a made-up 60 Hz, so a knock produced a 60 Hz buzz, and the harder the
  knock, the louder it buzzed. The fix is the bass gate above: the drive only happens for a window
  confirmed as bass, and the tracked frequency starts at the hardware floor instead of 60 Hz.

## Safety

- The motor is never driven past `--max-level` (default 0.8, hard-capped at 1.0). nospeaker's
  finding: past full strength the driver starts to stall, so this stays below that.
- Nothing is written to disk and nothing leaves the machine. The captured audio is processed in
  memory and thrown away. The program makes no network connections.
- It never changes your default input or output device, and it never unmutes anything.

## Requirements

- Force Touch trackpad: a MacBook from 2015 on, or a Magic Trackpad 2 or newer.
- **macOS 14.2 or later.** System output is captured with ScreenCaptureKit and needs **Screen
  Recording permission** (System Settings → Privacy & Security → Screen Recording). The program
  asks once; without it the audio path stops with a pointer to that setting.
- A display must be present — ScreenCaptureKit filters by display even when only audio is read.
- `MultitouchSupport` is private and undocumented — a macOS update could move the functions this
  needs.

## Credits

The haptic layer (`dlopen` of `MultitouchSupport`, `MTActuator*`, `MTActuation*`, the terminal
silencing trick) comes from **[nospeaker](https://github.com/os6/nospeaker)** by Cody Collier —
MIT licensed, Copyright (c) 2026 Cody Collier. The audio analysis, filtering, envelope, pitch
tracking, and the whole subwoofer concept are new work by Jimmy Zeng.

```
MIT License

Copyright (c) 2026 Cody Collier
```

See `LICENSE.nospeaker` for the full text of the upstream license, and `LICENSE` for this project.

---

## Why this exists

nospeaker proved the trackpad can be made to *speak*. That raises an obvious question: can it be
made to *rumble*? The answer is yes, and it turns out to be more useful than expected — it's a
way of feeling a track's low end without the speakers, which is handy on a desk, on a train, or at
2am.

This is also a decent demonstration of three fairly obscure macOS APIs in one small program:
ScreenCaptureKit for system-audio capture, aggregate devices for wrapping a CoreAudio process tap,
and the private `MultitouchSupport` framework for driving the haptic motor.
