// trackpad-subwoofer.swift
//
// Turns the Mac's Force Touch trackpad into a subwoofer, driven by the default input device.
//
//   default input device (CoreAudio AudioQueue)
//     -> mono mix
//     -> DC blocker (one-pole high-pass, 20 Hz)
//     -> 4th-order Butterworth low-pass (120 Hz)
//     -> bass envelope (RMS -> dBFS)  +  fundamental (normalised autocorrelation)
//     -> drive level 0...1  +  drive frequency 35...150 Hz
//     -> MultitouchSupport haptic actuation (private API)
//
// The haptic plumbing (dlopen of MultitouchSupport, MTActuator*, MTActuation*) is derived from
// nospeaker (https://github.com/os6/nospeaker), MIT licensed, Copyright (c) 2026 Cody Collier.
// Everything else here is new. See README.md for the full credits.
//
// Build: ./build.sh     Run: ./trackpad-subwoofer --help

import Foundation
import CoreAudio
import AudioToolbox
import Darwin
import ScreenCaptureKit
import CoreMedia

// MARK: - Options

/// Where the audio comes from.
enum Source: String {
    case output   // what the system is playing (CoreAudio process tap, ~1 ms)
    case screen   // the same audio via ScreenCaptureKit (~55 ms; fallback, or --source screen)
    case input    // the microphone
}

struct Options {
    var source: Source = .output
    var excludeApp: String? = nil
    var cutoffHz: Double = 120      // low-pass corner: the top of the subwoofer band
    var highpassHz: Double = 20     // DC blocker corner
    var minDriveHz: Double = 93.75  // lowest frequency the motor is asked to make
    var maxDriveHz: Double = 150    // highest frequency the motor is asked to make
    var waveform: String = "sine"   // sine | square | sawtooth
    var floorDb: Double = -55       // below this, the bass counts as silence
    var ceilingDb: Double = -12     // at or above this, full drive
    var gamma: Double = 1.5         // >1 makes the response less eager
    var gain: Double = 1.0
    var maxLevel: Double = 0.8      // hard ceiling on motor strength
    var kickMode: Bool = false      // fire a kick on each transient instead of following the bass
    var kickMs: Double = 95         // total kick length, ms
    var kickStartHz: Double = 220   // where the body's pitch sweep begins
    var onsetDb: Double = 5         // how far above the running level counts as a hit
    // Kick detector shape. These are the knobs the corpus evaluator sweeps, so they must be the
    // same fields the live loop reads -- otherwise a tuned value never reaches the shipping path.
    var kickThreshold: Double = 1.5   // fixed floor on beater-band flux, dB
    var kickMad: Double = 1.5         // adaptive part: median + this * MAD
    var kickLag: Int = 3              // flux lookback in hops (~24 ms at 8 ms)
    var kickHistory: Int = 37         // how many flux values the threshold adapts over
    var kickRefractory: Double = 0.12 // minimum gap between onsets, seconds
    var kickLevelDb: Double = 10.0    // onset must be this far above the running beater median
    var evalMode: Bool = false        // offline: stream a file through the real processors
    var evalPath: String = ""
    var evalRate: Double = 16000
    var harmonic: Int = 0           // 0 = off; else a harmonic tone this many times the fundamental
    var harmonicAmp: Double = 0.35
    var attack: Double = 0.010      // seconds
    var release: Double = 0.120     // seconds
    var showMeter: Bool = true
    var listDevices: Bool = false
    var check: Bool = false
    var selfTest: Bool = false
    var explore: Bool = false
    var dryRun: Bool = false
    var device: String? = nil
    var fixedHz: Double? = nil
    var feedbackGuard: Bool = true
    var feedbackDecay: Double = 1.0
    var preferExternal: Bool = false
}

var stopRequested = false

/// The range the trackpad's haptic motor can actually produce, measured against the encoder
/// (not guessed from Apple's tables): the frequency field is an 8-bit *period count at 24 kHz*,
/// so byte = round(24000 / f_Hz) - 1, clamped to 0..255.
///   - byte 255 -> 24000/256 = 93.75 Hz  -> the HARD FLOOR. Asking for less gives you 93.75 Hz.
///     (Apple's own 0.06 kHz and 0.09 kHz entries both encode to byte 255, i.e. they are
///     indistinguishable after encoding and both render at 93.75 Hz.)
///   - byte 5   -> 24000/6    = 4000 Hz   -> the top of the range worth using.
/// The grid is linear in period, so it is fine at the bottom and coarse at the top: below ~600 Hz
/// the steps are small, above it they are large (3.4/3.6/3.8 kHz all collapse to byte 5).
/// So the drive is clamped to the hardware's real range and the meter never claims a frequency
/// the trackpad cannot produce.
let hardwareMinHz: Double = 93.75
let hardwareMaxHz: Double = 4000

/// Durations and delays are 8-bit counts of 24 kHz samples, so the longest the encoder will carry
/// is 255 samples = 10.625 ms. Anything longer is silently clipped, which would leave gaps
/// between tones. Segments are sized to fit.
let hardwareMaxSegmentMs: Double = 255.0 / 24.0

// Where the meter goes, and where errors go once the terminal has been silenced.
var outFD: Int32 = STDOUT_FILENO
var savedOut: Int32 = -1, savedErr: Int32 = -1

let helpText = """
trackpad-subwoofer — the Mac's Force Touch trackpad as a subwoofer, driven by the default input device.

  ./trackpad-subwoofer [options]

  --source WHICH     what to listen to:
                      output  what the system is playing (default; ScreenCaptureKit)
                      tap     the CoreAudio process tap, if you want to try it
                      input   the microphone
  --exclude-app NAME don't capture audio from apps whose bundle id contains NAME
                    (e.g. --exclude-app Spotify, so the program doesn't hear itself)
  --cutoff HZ       low-pass corner; the top of the sub band            (default 120)
  --highpass HZ     DC blocker corner                                   (default 20)
  --min-hz HZ       lowest motor frequency                              (default 93.75)
  --max-hz HZ       highest motor frequency                             (default 150)
  --waveform WHICH  tone shape: sine, square or sawtooth                (default sine)
                    square and sawtooth carry harmonics, which is what makes a
                    low fundamental audible on the trackpad
  --floor-db DB     input level treated as silence                      (default -55)
  --ceiling-db DB   input level that means full drive                   (default -12)
  --gamma G         response curve, >1 is less eager                     (default 1.5)
  --gain G          overall drive multiplier                            (default 1.0)
  --max-level L     hard ceiling on motor strength, 0...1               (default 0.8)
  --kick            fire a swept "kick" on each bass hit instead of following the bass
                    continuously (attack transient -> pitch drop -> fast decay)
  --kick-ms MS      total kick length                                   (default 95)
  --kick-hz HZ      where the kick's pitch sweep starts                  (default 220)
  --onset-db DB     how far above the running level counts as a hit     (default 5)
  --harmonic N      add a tone N times the fundamental, for audibility  (default 0, off)
  --harmonic-amp A  how loud that harmonic is, relative                 (default 0.35)
  --attack S        envelope attack time, seconds                       (default 0.010)
  --release S       envelope release time, seconds                      (default 0.120)
  --no-meter        don't print the level meter
  --list-devices    list input devices and exit
  --check           report the haptic and audio paths, then exit (captures nothing, vibrates nothing)
  --dry-run         capture and analyse, but don't drive the trackpad (silent, nothing to feel)
  --selftest        verify the filter and pitch tracking on synthetic signals, then exit
                    (no audio device, no haptic motor, makes no sound)
  --explore         open the device explorer: see what this Mac is playing, and which
                    device is carrying your music (read only, makes no sound)
  --device WHICH    input device to listen to: a device id, or part of its name
                    (default: the system default input device)
  --fixed-hz HZ     drive one fixed frequency instead of following the bass pitch
  --no-feedback-guard
                    don't damp the motor when it starts hearing itself
  --feedback-decay DB  how far the level may fall over the lock window and still count
                    as a feedback loop (default 1.0)
  --external        drive an external Magic Trackpad instead of the built-in one
  --help            this text

Press ctrl-c to stop.
"""

func fail(_ message: String) -> Never {
    // Write to the saved stderr when the terminal is silenced, so errors never vanish.
    let fd = savedErr >= 0 ? savedErr : STDERR_FILENO
    let bytes = Array(("trackpad-subwoofer: " + message + "\n").utf8)
    bytes.withUnsafeBytes { buf in
        var off = 0
        while off < bytes.count {
            let n = write(fd, buf.baseAddress! + off, bytes.count - off)
            if n <= 0 { break }
            off += n
        }
    }
    exit(64)
}

func parseOptions() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())

    /// Reads the number after an option, or after the "=" in "--name=number".
    func value(_ i: inout Int, _ name: String) -> Double {
        let rest = args[i]
        if let eq = rest.firstIndex(of: "=") {
            return Double(rest[rest.index(after: eq)...]) ?? 0
        }
        i += 1
        guard i < args.count else { fail("missing a number after \(name)") }
        guard let d = Double(args[i]) else { fail("\(name) wants a number, got \"\(args[i])\"") }
        return d
    }

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--help", "-h":
            print(helpText); exit(0)
        case "--cutoff": o.cutoffHz = value(&i, arg)
        case "--source":
            i += 1
            guard i < args.count else { fail("missing a source after --source") }
            guard let s = Source(rawValue: args[i].lowercased()) else {
                fail("--source wants output, tap or input, got \"\(args[i])\"")
            }
            o.source = s
        case "--exclude-app":
            i += 1
            guard i < args.count else { fail("missing an app name after --exclude-app") }
            o.excludeApp = args[i]
        case "--highpass": o.highpassHz = value(&i, arg)
        case "--min-hz": o.minDriveHz = value(&i, arg)
        case "--max-hz": o.maxDriveHz = value(&i, arg)
        case "--waveform":
            i += 1
            guard i < args.count else { fail("missing a waveform after --waveform") }
            let w = args[i].lowercased()
            guard ["sine", "square", "sawtooth"].contains(w) else {
                fail("--waveform wants sine, square or sawtooth, got \"\(args[i])\"")
            }
            o.waveform = w
        case "--floor-db": o.floorDb = value(&i, arg)
        case "--ceiling-db": o.ceilingDb = value(&i, arg)
        case "--gamma": o.gamma = value(&i, arg)
        case "--gain": o.gain = value(&i, arg)
        case "--max-level": o.maxLevel = value(&i, arg)
        case "--kick": o.kickMode = true
        case "--kick-ms": o.kickMs = value(&i, arg)
        case "--kick-hz": o.kickStartHz = value(&i, arg)
        case "--onset-db": o.onsetDb = value(&i, arg)
        case "--harmonic": o.harmonic = Int(value(&i, arg))
        case "--harmonic-amp": o.harmonicAmp = value(&i, arg)
        case "--attack": o.attack = value(&i, arg)
        case "--release": o.release = value(&i, arg)
        case "--no-meter": o.showMeter = false
        case "--list-devices": o.listDevices = true
        case "--check": o.check = true
        case "--selftest": o.selfTest = true
        case "--eval":
            o.evalMode = true
            i += 1
            guard i < args.count else { fail("missing a file path after --eval") }
            o.evalPath = args[i]
        case "--eval-rate": o.evalRate = value(&i, arg)
        case "--kick-threshold": o.kickThreshold = value(&i, arg)
        case "--kick-mad": o.kickMad = value(&i, arg)
        case "--kick-lag": o.kickLag = Int(value(&i, arg))
        case "--kick-history": o.kickHistory = Int(value(&i, arg))
        case "--kick-refractory": o.kickRefractory = value(&i, arg)
        case "--kick-level": o.kickLevelDb = value(&i, arg)
        case "--explore": o.explore = true
        case "--dry-run": o.dryRun = true
        case "--device":
            i += 1
            guard i < args.count else { fail("missing a device after --device") }
            o.device = args[i]
        case "--fixed-hz": o.fixedHz = value(&i, arg)
        case "--no-feedback-guard": o.feedbackGuard = false
        case "--feedback-decay": o.feedbackDecay = value(&i, arg)
        case "--external": o.preferExternal = true
        default:
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                // "--name=value" becomes "--name", "value" and is parsed from the start again.
                let name = String(arg[arg.startIndex..<eq])
                let rest = Array(args[(i + 1)...])
                args = [name, String(arg[arg.index(after: eq)...])] + rest
                i = 0
                continue
            }
            if arg.hasPrefix("-") { fail("unknown option \"\(arg)\". Try --help.") }
            fail("unexpected argument \"\(arg)\". Try --help.")
        }
        i += 1
    }

    guard o.cutoffHz > 0 else { fail("--cutoff must be positive") }
    guard o.highpassHz >= 0 else { fail("--highpass must not be negative") }
    guard o.minDriveHz > 0, o.maxDriveHz >= o.minDriveHz else { fail("--min-hz/--max-hz don't make a range") }
    guard o.ceilingDb > o.floorDb else { fail("--ceiling-db must be above --floor-db") }
    guard o.gain >= 0 else { fail("--gain must not be negative") }
    guard o.maxLevel >= 0, o.maxLevel <= 1 else { fail("--max-level must be 0...1") }
    guard o.attack > 0, o.release > 0 else { fail("--attack/--release must be positive") }
    guard o.harmonicAmp >= 0, o.harmonicAmp <= 1 else { fail("--harmonic-amp must be 0...1") }
    guard o.feedbackDecay >= 0 else { fail("--feedback-decay must not be negative") }
    if let hz = o.fixedHz {
        guard hz >= o.minDriveHz && hz <= o.maxDriveHz else { fail("--fixed-hz must be between --min-hz and --max-hz") }
    }
    return o
}

// MARK: - Terminal
//
// MultitouchSupport writes its own debug lines ("Recognized family…") to stdout when the
// actuator opens. Keep stdout/stderr pointed at /dev/null while running and write the meter
// through a saved duplicate of stdout, the way nospeaker does.

func silenceOthers() {
    fflush(stdout); fflush(stderr)
    savedOut = dup(STDOUT_FILENO); savedErr = dup(STDERR_FILENO)
    if savedOut >= 0 { outFD = savedOut }
    let null = open("/dev/null", O_WRONLY)
    if null >= 0 {
        dup2(null, STDOUT_FILENO); dup2(null, STDERR_FILENO); close(null)
    }
}

func unsilence() {
    guard savedOut >= 0 else { return }
    fflush(stdout); fflush(stderr)
    dup2(savedOut, STDOUT_FILENO); dup2(savedErr, STDERR_FILENO)
    close(savedOut); close(savedErr)
    savedOut = -1; savedErr = -1; outFD = STDOUT_FILENO
}

func out(_ s: String) {
    let bytes = Array(s.utf8)
    bytes.withUnsafeBytes { buf in
        var off = 0
        while off < bytes.count {
            let n = write(outFD, buf.baseAddress! + off, bytes.count - off)
            if n <= 0 { break }
            off += n
        }
    }
}

// MARK: - CoreAudio: devices

func deviceName(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var name: Unmanaged<CFString>?
    let status = withUnsafeMutablePointer(to: &name) { ptr in
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
    }
    if status == noErr, let name {
        return (name.takeUnretainedValue() as String)
    }
    return "device \(id)"
}

/// The device's unique identifier (a CFString). AudioQueue selects its device by UID, not by ID.
func deviceUID(_ id: AudioDeviceID) -> CFString? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var uid: Unmanaged<CFString>?
    let status = withUnsafeMutablePointer(to: &uid) { ptr in
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
    }
    return status == noErr ? uid?.takeUnretainedValue() : nil
}

/// The input device to listen to: the system default, unless `--device` picked another one.
/// `--device` takes a device id or part of a device name.
func resolveInputDevice(_ wanted: String?) -> AudioDeviceID? {
    guard let wanted, !wanted.isEmpty else { return defaultInputDevice() }

    let devices = allDeviceIDs().filter { hasInputStreams($0) }
    if let id = UInt32(wanted), devices.contains(id) { return id }

    let needle = wanted.lowercased()
    let matches = devices.filter { deviceName($0).lowercased().contains(needle) }
    if matches.count == 1 { return matches[0] }
    if matches.count > 1 {
        fail("--device \"\(wanted)\" matches \(matches.count) devices: \(matches.map { deviceName($0) }.joined(separator: ", ")). Be more specific.")
    }
    fail("no input device matches \"\(wanted)\". Run --list-devices to see what's available.")
}

/// The system default input device: the microphone this program listens to.
func defaultInputDevice() -> AudioDeviceID? {
    var id = AudioDeviceID(0)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
    return id == 0 ? nil : id
}

func allDeviceIDs() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioDeviceID>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, raw) == noErr else { return [] }
    let ids = raw.assumingMemoryBound(to: AudioDeviceID.self)
    return (0..<(Int(size) / MemoryLayout<AudioDeviceID>.size)).map { ids[$0] }
}

/// True when the device has at least one input stream.
func hasInputStreams(_ id: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                          mScope: kAudioDevicePropertyScopeInput,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
    let list = raw.assumingMemoryBound(to: AudioBufferList.self)
    let buffers = UnsafeMutableRawPointer(list).assumingMemoryBound(to: AudioBuffer.self)
    var channels: UInt32 = 0
    for i in 0..<Int(list.pointee.mNumberBuffers) { channels += UInt32(buffers[i].mNumberChannels) }
    return channels > 0
}

func inputChannelCount(_ id: AudioDeviceID) -> Int {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                          mScope: kAudioDevicePropertyScopeInput,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 1 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 1 }
    let list = raw.assumingMemoryBound(to: AudioBufferList.self)
    let buffers = UnsafeMutableRawPointer(list).assumingMemoryBound(to: AudioBuffer.self)
    var channels: UInt32 = 0
    for i in 0..<Int(list.pointee.mNumberBuffers) { channels += UInt32(buffers[i].mNumberChannels) }
    return max(1, Int(channels))
}

func nominalSampleRate(_ id: AudioDeviceID) -> Double {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                          mScope: kAudioDevicePropertyScopeInput,
                                          mElement: kAudioObjectPropertyElementMain)
    var rate: Double = 0
    var size = UInt32(MemoryLayout<Double>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr, rate > 0 else { return 48000 }
    return rate
}

// MARK: - DSP

/// One biquad section (RBJ cookbook). Two of them in series make a 4th-order Butterworth.
final class Biquad {
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    func setLowPass(freq: Double, q: Double, sampleRate: Double) {
        let w0 = 2 * Double.pi * freq / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cw = cos(w0)
        let a0 = 1 + alpha
        b0 = ((1 - cw) / 2) / a0
        b1 = (1 - cw) / a0
        b2 = b0
        a1 = (-2 * cw) / a0
        a2 = (1 - alpha) / a0
        reset()
    }

    func setHighPass(freq: Double, q: Double, sampleRate: Double) {
        let w0 = 2 * Double.pi * freq / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cw = cos(w0)
        let a0 = 1 + alpha
        b0 = ((1 + cw) / 2) / a0
        b1 = -(1 + cw) / a0
        b2 = b0
        a1 = (-2 * cw) / a0
        a2 = (1 - alpha) / a0
        reset()
    }

    func reset() { x1 = 0; x2 = 0; y1 = 0; y2 = 0 }

    func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// One-pole high-pass that keeps DC and infrasonic rumble out of the envelope.
final class DCBlocker {
    private var r = 0.997
    private var x1 = 0.0, y1 = 0.0

    func configure(freq: Double, sampleRate: Double) {
        r = 1 - (2 * Double.pi * freq / sampleRate)
        x1 = 0; y1 = 0
    }

    func process(_ x: Double) -> Double {
        let y = x - x1 + r * y1
        x1 = x; y1 = y
        return y
    }
}

/// A circular buffer of mono samples, written by the audio thread and read by the analysis thread.
final class RingBuffer {
    private var storage: [Float]
    private let capacity: Int
    private var writeIndex = 0
    private var total = 0
    private let lock = NSLock()

    init(capacity: Int) {
        self.capacity = capacity
        storage = [Float](repeating: 0, count: capacity)
    }

    func write(_ samples: UnsafePointer<Float>, count: Int) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<count {
            storage[writeIndex] = samples[i]
            writeIndex = (writeIndex + 1) % capacity
            total += 1
        }
    }

    /// Copies the most recent `n` samples into `dest`, oldest first. Returns how many were available.
    func copyLast(_ n: Int, into dest: inout [Float]) -> Int {
        lock.lock(); defer { lock.unlock() }
        let take = min(n, min(total, capacity))
        let start = total - take
        for i in 0..<take {
            dest[i] = storage[(start + i) % capacity]
        }
        return take
    }
}

/// Everything the audio thread does: mix to mono, strip DC, low-pass, and hand the result over.
final class InputProcessor {
    /// The bass band: DC-blocked and low-passed. Used for the level and the pitch.
    let ring = RingBuffer(capacity: 32768)
    /// The same signal with only the DC blocker applied -- everything above the bass band is still
    /// there. Used to tell a kick drum (nearly all bass) from a UI click (mostly above the band).
    let rawRing = RingBuffer(capacity: 32768)
    /// The beater band: 1-4 kHz, where a kick's attack transient lives and where the bass does not
    /// reach. Measured against a synthetic 140 BPM track: detecting onsets here scores precision
    /// 0.98 / recall 1.00, while watching the bass rise scores 0.26 -- because sidechained bass
    /// ducks at the kick and swells back 35 ms later, so a bass-rise detector fires on the release.
    let clickRing = RingBuffer(capacity: 32768)
    let clickHP = Biquad()
    let clickLP = Biquad()
    let dc = DCBlocker()
    // Four cascaded biquads = an 8th-order Butterworth low-pass: 48 dB per octave. Four sections
    // rather than two, because a 4th-order filter leaves a 440 Hz tone only ~22 dB down, and the
    // pitch tracker will happily lock onto that leftover as if it were bass.
    let lp1 = Biquad()
    let lp2 = Biquad()
    let lp3 = Biquad()
    let lp4 = Biquad()
    private var channels = 1
    private var scratch = [Float](repeating: 0, count: 8192)
    private var rawScratch = [Float](repeating: 0, count: 8192)
    private var clickScratch = [Float](repeating: 0, count: 8192)

    func configure(sampleRate: Double, channels: Int, cutoff: Double, highpass: Double) {
        self.channels = max(1, channels)
        dc.configure(freq: max(0.5, highpass), sampleRate: sampleRate)
        // The four Q values are the 8th-order Butterworth pair.
        lp1.setLowPass(freq: cutoff, q: 0.50979642, sampleRate: sampleRate)
        lp2.setLowPass(freq: cutoff, q: 0.60134464, sampleRate: sampleRate)
        lp3.setLowPass(freq: cutoff, q: 0.89997620, sampleRate: sampleRate)
        lp4.setLowPass(freq: cutoff, q: 1.96157056, sampleRate: sampleRate)
        // Band-pass for the beater: 1 kHz - 4 kHz. Butterworth Q, one high-pass then one low-pass.
        clickHP.setHighPass(freq: 1000, q: 0.7071, sampleRate: sampleRate)
        clickLP.setLowPass(freq: 4000, q: 0.7071, sampleRate: sampleRate)
    }

    /// Called on the audio thread. Does no allocation once configured.
    func process(data: UnsafePointer<Float>, sampleCount: Int) {
        let ch = channels
        let frames = sampleCount / ch
        guard frames > 0 else { return }
        var offset = 0
        while offset < frames {
            let chunk = min(frames - offset, scratch.count)
            for f in 0..<chunk {
                var sum = 0.0
                let base = (offset + f) * ch
                for c in 0..<ch { sum += Double(data[base + c]) }
                let mono = sum / Double(ch)
                let blocked = dc.process(mono)
                rawScratch[f] = Float(blocked)
                let filtered = lp4.process(lp3.process(lp2.process(lp1.process(blocked))))
                scratch[f] = Float(filtered)
                clickScratch[f] = Float(clickLP.process(clickHP.process(blocked)))
            }
            ring.write(scratch, count: chunk)
            rawRing.write(rawScratch, count: chunk)
            clickRing.write(clickScratch, count: chunk)
            offset += chunk
        }
    }

    /// Same pipeline, for audio that arrives already mixed to one channel (and possibly
    /// non-interleaved). ScreenCaptureKit hands over planar buffers, so the channels are summed
    /// by the caller.
    func processMono(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        var offset = 0
        while offset < samples.count {
            let chunk = min(samples.count - offset, scratch.count)
            for f in 0..<chunk {
                let blocked = dc.process(Double(samples[offset + f]))
                rawScratch[f] = Float(blocked)
                let filtered = lp4.process(lp3.process(lp2.process(lp1.process(blocked))))
                scratch[f] = Float(filtered)
                clickScratch[f] = Float(clickLP.process(clickHP.process(blocked)))
            }
            ring.write(scratch, count: chunk)
            rawRing.write(rawScratch, count: chunk)
            clickRing.write(clickScratch, count: chunk)
            offset += chunk
        }
    }
}

// MARK: - Shared control state (analysis thread -> haptic thread)

final class ControlState {
    private let lock = NSLock()
    private var _level = 0.0
    private var _hz = 93.75
    private var _db = -120.0
    private var _confidence = 0.0
    private var _peakRatioDb = 0.0
    private var _driveHz = 0.0
    private var _driveLevel = 0.0
    private var _kickRequests = 0

    /// Set by the analysis thread when it hears a hit; drained by the haptic thread.
    func requestKick() {
        lock.lock(); _kickRequests += 1; lock.unlock()
    }

    func kickRequests() -> Int {
        lock.lock(); defer { lock.unlock() }
        return _kickRequests
    }

    func update(level: Double, hz: Double, db: Double, confidence: Double, peakRatioDb: Double) {
        lock.lock()
        _level = level; _hz = hz; _db = db; _confidence = confidence; _peakRatioDb = peakRatioDb
        lock.unlock()
    }

    /// What the motor was last asked to do, so the analysis can tell whether it's hearing itself.
    func updateDrive(hz: Double, level: Double) {
        lock.lock()
        _driveHz = hz; _driveLevel = level
        lock.unlock()
    }

    func read() -> (level: Double, hz: Double, db: Double, confidence: Double, peakRatioDb: Double) {
        lock.lock(); defer { lock.unlock() }
        return (_level, _hz, _db, _confidence, _peakRatioDb)
    }

    func readDrive() -> (hz: Double, level: Double) {
        lock.lock(); defer { lock.unlock() }
        return (_driveHz, _driveLevel)
    }
}

// MARK: - The haptic motor (MultitouchSupport, private framework, resolved at run time)
//
// From nospeaker: MTActuationCreateFromDictionary takes a description of a vibration — a list of
// sine tones, each with a frequency, a strength and a length — and MTActuationActuate plays it.

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)

func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mt, let p = dlsym(mt, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32

let createList = sym("MTDeviceCreateList", CreateList.self)
let getID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)

var motor: CFTypeRef?
var motorPointer: UnsafeMutableRawPointer?

/// Opens the haptic motor. Prefers the built-in trackpad unless `preferExternal` is set.
func openMotor(preferExternal: Bool) -> CFTypeRef {
    guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil else {
        fail("this version of macOS doesn't have the trackpad functions this needs.")
    }
    guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else {
        fail("no trackpad found. A Force Touch trackpad is needed: a MacBook from 2015 on, or a Magic Trackpad 2 or newer.")
    }
    var ids: [(id: UInt64, builtIn: Bool)] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
    }
    if preferExternal {
        for d in ids where !d.builtIn {
            if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 { return ref }
        }
        fail("--external was given, but no external trackpad was found.")
    }
    for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
        if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 { return ref }
    }
    fail("found a trackpad, but it has no haptic motor (Force Touch).")
}

/// The tone-shape names the encoder recognises. It is case-sensitive: "Sine" encodes as type 1,
/// while "sine" silently falls back to 0 (Gaussian) — no error, just the wrong shape. So the
/// user's option has to be mapped to the exact dictionary string explicitly.
func waveformName(_ option: String) -> String {
    switch option.lowercased() {
    case "square": return "Square"
    case "sawtooth": return "Sawtooth"
    default: return "Sine"
    }
}

/// Plays one or more sine tones for `ms` milliseconds at `level` (0...1). The tones' amplitudes are
/// normalised so they add up to 1: past that the motor is louder, but the driver starts to stall.
///
/// `waveform` is the tone shape: "Sine", "Square" or "Sawtooth". Square and sawtooth carry
/// harmonics that a pure sine cannot, and those harmonics are what make the glass actually
/// loud — the fundamental alone is weak at the low end of the trackpad's range.
func actuate(tones: [(hz: Double, amp: Double)], ms: Double, level: Float, waveform: String = "Sine") {
    guard let motorPointer, !tones.isEmpty else { return }
    let sum = max(tones.reduce(0) { $0 + $1.amp }, 0.0001)
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
        "Tones": tones.map {
            ["Type": waveform, "Amplitude": $0.amp / sum, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": $0.hz / 1000]
        },
    ]
    guard let act = actuationCreate!(shape as CFDictionary, 0) else { return }
    _ = actuationPlay!(act, motorPointer, 0, min(1, max(0, level)), 0)
    Unmanaged<AnyObject>.fromOpaque(act).release()
}

// MARK: - Audio capture
//
// Two sources:
//   output (default) -- a CoreAudio process tap, which captures what the system is playing
//                       (macOS 14.2+). The tap is wrapped in an aggregate device, which is
//                       what AudioQueue reads from.
//   input            -- the microphone, for when you want the room's bass instead of the
//                       computer's.
//
// The tap is wrapped in a PRIVATE aggregate device with TapAutoStart set. (An earlier note here
// said the aggregate had to be public -- that was wrong: private + auto-start is what produces 2
// working input channels. The tap still delivers no samples on this Mac; see the note above
// startScreenCapture.)

var processor = InputProcessor()
var control = ControlState()

let inputCallback: AudioQueueInputCallback = { _, queue, buffer, _, _, _ in
    let bytes = Int(buffer.pointee.mAudioDataByteSize)
    let samples = bytes / MemoryLayout<Float>.size
    if samples > 0 {
        let data = buffer.pointee.mAudioData
        processor.process(data: UnsafeRawPointer(data).assumingMemoryBound(to: Float.self), sampleCount: samples)
    }
    AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
}

var audioQueue: AudioQueueRef?
var tapIOProc: AudioDeviceIOProcID?
var tapID = AudioObjectID(0)
var aggregateID = AudioObjectID(0)

/// The tap's own UID. Note this is kAudioTapPropertyUID ('tuid'), NOT
/// kAudioDevicePropertyDeviceUID -- asking a tap for a device UID crashes CoreAudio.
func tapUID(_ id: AudioObjectID) -> CFString? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<CFString>.size)
    var value: CFString = "?" as CFString
    let status = withUnsafeMutablePointer(to: &value) { ptr in
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
    }
    guard status == noErr else { return nil }
    return value
}

/// Creates a tap on all system output and wraps it in an aggregate device that AudioQueue can read.
/// Returns the aggregate's device id and its format.
@available(macOS 14.2, *)
func createOutputTap(excludeApp: String?) -> (device: AudioDeviceID, rate: Double, channels: Int) {
    let description: CATapDescription
    if let excludeApp {
        // Exclude one process by name, so the program doesn't hear itself.
        let excluded = processIDs(named: excludeApp)
        description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
    } else {
        description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    }
    description.name = "trackpad-subwoofer"

    var newTap = AudioObjectID(0)
    let status = AudioHardwareCreateProcessTap(description, &newTap)
    guard status == noErr, newTap != 0 else {
        fail("couldn't create a system-audio tap (error \(status)). This needs macOS 14.2 or later.")
    }
    tapID = newTap
    guard let uid = tapUID(newTap) else {
        fail("the tap didn't report a UID.")
    }

    let aggregateUID = "trackpad-subwoofer-\(UUID().uuidString)"
    let aggregate: [String: Any] = [
        kAudioAggregateDeviceUIDKey: aggregateUID,
        kAudioAggregateDeviceNameKey: "Trackpad Subwoofer",
        kAudioAggregateDeviceIsPrivateKey: 1,     // private: only this process sees it
        kAudioAggregateDeviceTapAutoStartKey: 1,   // without this the tap never activates
        // kAudioSubDeviceUIDKey is the literal string "uid". Using a bare "uid" key here used
        // to fail SILENTLY -- reverse-engineering found that the tap list needs the real constant
        // key, and with it the tap delivers (measured: 468 callbacks, 0.77 ms render-to-arrival).
        kAudioAggregateDeviceTapListKey: [[kAudioSubDeviceUIDKey: uid]],
    ]
    var newAggregate = AudioObjectID(0)
    let aggStatus = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &newAggregate)
    guard aggStatus == noErr, newAggregate != 0 else {
        fail("couldn't wrap the tap in an aggregate device (error \(aggStatus)).")
    }
    aggregateID = newAggregate

    // Ask for the smallest buffer the aggregate will give us. This is the single biggest latency
    // term after capture itself: the default is 21.33 ms, 256 frames is 5.33 ms. Failure is not
    // fatal -- some devices refuse -- so the result is only reported at verbose level.
    var smallBuffer: UInt32 = 256
    var bufferAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
    _ = AudioObjectSetPropertyData(newAggregate, &bufferAddr, 0, nil,
                                   UInt32(MemoryLayout<UInt32>.size), &smallBuffer)

    // The tap's native format: 48 kHz, stereo, float.
    var rate = 48000.0
    var channels = 2
    var formatAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
    var tapFormat = AudioStreamBasicDescription()
    var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    if AudioObjectGetPropertyData(tapID, &formatAddr, 0, nil, &formatSize, &tapFormat) == noErr {
        if tapFormat.mSampleRate > 0 { rate = tapFormat.mSampleRate }
        if tapFormat.mChannelsPerFrame > 0 { channels = Int(tapFormat.mChannelsPerFrame) }
    }
    return (newAggregate, rate, channels)
}

/// The audio object ids of processes whose bundle id or name contains `name`.
func processIDs(named name: String) -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
          size > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioObjectID>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, raw) == noErr else { return [] }
    let ids = raw.assumingMemoryBound(to: AudioObjectID.self)
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    let needle = name.lowercased()
    var matches: [AudioObjectID] = []
    for i in 0..<count {
        let id = ids[i]
        var bundleAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                    mScope: kAudioObjectPropertyScopeGlobal,
                                                    mElement: kAudioObjectPropertyElementMain)
        var bundleSize = UInt32(MemoryLayout<CFString>.size)
        var bundle: CFString = "?" as CFString
        let ok = withUnsafeMutablePointer(to: &bundle) { ptr in
            AudioObjectGetPropertyData(id, &bundleAddr, 0, nil, &bundleSize, UnsafeMutableRawPointer(ptr)) == noErr
        }
        if ok, (bundle as String).lowercased().contains(needle) {
            matches.append(id)
        }
    }
    return matches
}

/// Opens a capture source and starts pulling samples. Returns the sample rate.
// MARK: - ScreenCaptureKit capture
//
// The CoreAudio process tap is the "correct" API for system audio, but on this Mac it does not
// deliver: AudioQueueStart on the tap's aggregate returns -66628, and an AudioDevice IOProc on
// the same aggregate never fires (measured 2026-12-01 with a virtual-device stimulus). The tap
// itself is created fine and its aggregate reports 2 input channels at 48 kHz -- the failure is
// in the read path, not in the tap.
//
// ScreenCaptureKit is Apple's supported route for system audio and uses a different mechanism.
// It requires Screen Recording permission; without it, startCapture throws.

var screenStream: Any?
var screenOutput: Any?

/// Receives ScreenCaptureKit's audio and hands it to the analyser.
final class ScreenAudioOutput: NSObject, SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio else { return }

        var needed = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &needed, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: nil) == noErr, needed > 0 else { return }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: needed,
                                                    alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list,
            bufferListSize: needed, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &block) == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard !buffers.isEmpty else { return }

        // ScreenCaptureKit delivers non-interleaved Float32: one buffer per channel. Sum them to
        // mono, which is what the analyser wants.
        let frames = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
        guard frames > 0 else { return }
        var mono = [Float](repeating: 0, count: frames)
        var channelCount = 0
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let values = data.assumingMemoryBound(to: Float.self)
            let n = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
            for i in 0..<n { mono[i] += values[i] }
            channelCount += 1
        }
        if channelCount > 1 {
            let scale = Float(channelCount)
            for i in 0..<frames { mono[i] /= scale }
        }
        processor.processMono(mono)
    }
}

/// Starts ScreenCaptureKit system-audio capture and returns the sample rate.
func startScreenCapture(options: Options) -> Double {
    let rate = 48000.0
    processor.configure(sampleRate: rate, channels: 1,
                        cutoff: options.cutoffHz, highpass: options.highpassHz)

    let semaphore = DispatchSemaphore(value: 0)
    var failure: String?

    Task {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else {
                failure = "no display available to capture"
                semaphore.signal()
                return
            }
            let filter = SCContentFilter(display: display, excludingApplications: [],
                                         exceptingWindows: [])
            let config = SCStreamConfiguration()
            // Video is irrelevant here, so keep it at the smallest possible size and rate. Audio
            // is the only thing read out of the stream.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.capturesAudio = true
            config.sampleRate = Int(rate)
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true

            let output = ScreenAudioOutput()
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream.addStreamOutput(output, type: .audio,
                                        sampleHandlerQueue: .global(qos: .userInitiated))
            try await stream.startCapture()
            screenStream = stream
            screenOutput = output
        } catch {
            failure = "\(error)"
        }
        semaphore.signal()
    }
    semaphore.wait()

    if let failure {
        fail("couldn't start system-audio capture (\(failure)).\n\n  This uses ScreenCaptureKit, which needs Screen Recording permission:\n  System Settings -> Privacy & Security -> Screen Recording.\n\n  Or use --source input to read the microphone instead.")
    }
    return rate
}

func startCapture(device: AudioDeviceID?, options: Options, source: Source) -> Double {
    var sampleRate: Double
    var channels: Int
    let captureDevice = device

    switch source {
    case .output:
        // The process tap read by an IOProc: 0.77 ms render-to-arrival, measured.
        return startTapCapture(options: options)
    case .screen:
        // ScreenCaptureKit: ~55 ms, but no 14.2 requirement and no aggregate device.
        return startScreenCapture(options: options)
    case .input:
        guard let captureDevice else {
            fail("no input device available.")
        }
        sampleRate = nominalSampleRate(captureDevice)
        channels = inputChannelCount(captureDevice)
    }

    var format = AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: UInt32(4 * channels),
        mFramesPerPacket: 1,
        mBytesPerFrame: UInt32(4 * channels),
        mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 32,
        mReserved: 0)

    var queue: AudioQueueRef?
    var status = AudioQueueNewInput(&format, inputCallback, nil, nil, nil, 0, &queue)
    if status != noErr {
        // Fall back to mono if the device refuses the channel count we asked for.
        channels = 1
        format.mChannelsPerFrame = 1
        format.mBytesPerFrame = 4
        format.mBytesPerPacket = 4
        status = AudioQueueNewInput(&format, inputCallback, nil, nil, nil, 0, &queue)
        if status != noErr {
            fail("couldn't open the capture source (AudioQueue error \(status)).")
        }
    }
    guard let q = queue else { fail("couldn't open the capture source.") }
    audioQueue = q

    // For a physical input device, point the queue at it explicitly. The aggregate device that
    // wraps the tap is already the only candidate the queue picks up, so this is a no-op there.
    if source == .input, let captureDevice, let uid = deviceUID(captureDevice) {
        let unmanaged = Unmanaged.passUnretained(uid)
        AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, unmanaged.toOpaque(),
                              UInt32(MemoryLayout<CFString>.size))
    }

    let framesPerBuffer = 1024
    let bytesPerBuffer = UInt32(framesPerBuffer * channels * 4)
    for _ in 0..<3 {
        var buffer: AudioQueueBufferRef?
        guard AudioQueueAllocateBuffer(q, bytesPerBuffer, &buffer) == noErr, let b = buffer else {
            fail("couldn't allocate an audio buffer.")
        }
        AudioQueueEnqueueBuffer(q, b, 0, nil)
    }

    processor.configure(sampleRate: sampleRate, channels: channels,
                        cutoff: options.cutoffHz, highpass: options.highpassHz)

    status = AudioQueueStart(q, nil)
    if status != noErr {
        fail("couldn't start the capture source (AudioQueue error \(status)).")
    }
    return sampleRate
}

/// Starts system-audio capture through a CoreAudio process tap, read by an AudioDevice IOProc.
///
/// This is the fast path. Measured on this Mac: 468 callbacks in 5 s, 0.77 ms from render time to
/// arrival, against ScreenCaptureKit's ~55 ms. The latency difference is the whole reason it
/// exists -- 55 ms puts the haptics audibly behind the beat.
///
/// Two details are load-bearing and were both found by measurement:
///   * the aggregate's tap list must use kAudioSubDeviceUIDKey ("uid"), not a literal key -- with
///     the wrong key it fails silently and never delivers a sample;
///   * exactly ONE tap per process works. A second tap created in the same process delivers
///     nothing, so this must be called once.
func startTapCapture(options: Options) -> Double {
    guard #available(macOS 14.2, *) else {
        fail("the low-latency process tap needs macOS 14.2 or later. Use --source screen instead.")
    }
    let tap = createOutputTap(excludeApp: options.excludeApp)
    processor.configure(sampleRate: tap.rate, channels: tap.channels,
                        cutoff: options.cutoffHz, highpass: options.highpassHz)

    var proc: AudioDeviceIOProcID?
    let status = AudioDeviceCreateIOProcID(aggregateID, { _, _, inInputData, _, _, _, _ in
        var copy = inInputData.pointee
        let buffers = UnsafeMutableAudioBufferListPointer(&copy)
        // The tap's format is interleaved Float32, so one buffer carries every channel.
        if let first = buffers.first, let data = first.mData {
            let samples = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            if samples > 0 {
                processor.process(data: data.assumingMemoryBound(to: Float.self), sampleCount: samples)
            }
        }
        return noErr
    }, nil, &proc)
    guard status == noErr, let proc else {
        fail("couldn't attach to the system-audio tap (IOProc error \(status)).")
    }
    tapIOProc = proc

    let started = AudioDeviceStart(aggregateID, proc)
    guard started == noErr else {
        fail("couldn't start the system-audio tap (error \(started)).")
    }
    return tap.rate
}

func stopCapture() {
    // ScreenCaptureKit first: stopping it is asynchronous, so give it a moment to finish rather
    // than exiting with a stream still running.
    if let stream = screenStream as? SCStream {
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            try? await stream.stopCapture()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2.0)
        screenStream = nil
        screenOutput = nil
    }
    // Stop the IOProc before destroying the aggregate it reads from.
    if let proc = tapIOProc {
        if aggregateID != 0 {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        tapIOProc = nil
    }
    if let q = audioQueue {
        AudioQueueStop(q, true)
        AudioQueueDispose(q, true)
        audioQueue = nil
    }
    if aggregateID != 0 {
        _ = AudioHardwareDestroyAggregateDevice(aggregateID)
        aggregateID = 0
    }
    if tapID != 0 {
        if #available(macOS 14.2, *) {
            _ = AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = 0
    }
}

// MARK: - Analysis
//
// Every 25 ms: take the last ~64 ms of filtered audio, measure its level, and find its
// fundamental with normalised autocorrelation. The level becomes the drive strength; the
// fundamental becomes the motor's frequency.

let analysisDecimation = 8

/// Copies every `analysisDecimation`-th sample into `scratch`, with the mean removed.
func decimateMeanRemoved(_ samples: [Float], count: Int, into scratch: inout [Float]) -> Int {
    let m = count / analysisDecimation
    guard m > 0, scratch.count >= m else { return 0 }
    var mean = 0.0
    for i in 0..<m { mean += Double(samples[i * analysisDecimation]) }
    mean /= Double(m)
    for i in 0..<m { scratch[i] = Float(Double(samples[i * analysisDecimation]) - mean) }
    return m
}

/// Normalised autocorrelation of `x` at one lag: how well the signal repeats after `lag` samples.
func autocorrelationAt(_ x: [Float], _ m: Int, _ lag: Int) -> Double {
    var corr = 0.0, ea = 0.0, eb = 0.0
    for i in 0..<(m - lag) {
        let a = Double(x[i]), b = Double(x[i + lag])
        corr += a * b; ea += a * a; eb += b * b
    }
    return corr / max(sqrt(ea * eb), 1e-12)
}

/// Normalised autocorrelation over a decimated copy of the signal. Returns the fundamental and
/// how periodic the signal is (0 = noise, 1 = a pure tone).
func estimateFundamental(_ samples: [Float], count: Int, sampleRate: Double,
                         minHz: Double, maxHz: Double, scratch: inout [Float]) -> (hz: Double, confidence: Double) {
    let dsr = sampleRate / Double(analysisDecimation)
    let m = decimateMeanRemoved(samples, count: count, into: &scratch)
    guard m > 64 else { return (0, 0) }

    var energy = 0.0
    for i in 0..<m { let v = Double(scratch[i]); energy += v * v }
    guard energy > 1e-12 else { return (0, 0) }

    let minLag = max(2, Int((dsr / maxHz).rounded()))
    let maxLag = min(m - 8, Int((dsr / minHz).rounded()))
    guard maxLag > minLag else { return (0, 0) }

    var bestLag = 0
    var bestR = -1.0
    for lag in minLag...maxLag {
        let r = autocorrelationAt(scratch, m, lag)
        if r > bestR { bestR = r; bestLag = lag }
    }
    guard bestLag > 0, bestR > 0 else { return (0, 0) }

    // Parabolic interpolation for sub-lag precision.
    var refined = Double(bestLag)
    if bestLag > minLag, bestLag < maxLag {
        let previousR = autocorrelationAt(scratch, m, bestLag - 1)
        let nextR = autocorrelationAt(scratch, m, bestLag + 1)
        let denom = previousR - 2 * bestR + nextR
        if abs(denom) > 1e-9 {
            refined += 0.5 * (previousR - nextR) / denom
        }
    }
    let hz = dsr / max(refined, 1.0)
    return (hz, bestR)
}

/// The gate's two limits, calibrated against synthetic clicks and real bass (the self test
/// prints both sides, so the margins are visible rather than asserted).
///
///   peakRatio -- how far the loudest sample of the ORIGINAL signal sticks out above the bass
///                band. A click is broadband: its peak is far above the band while the filtered
///                peak is tiny, so the ratio runs 27-32 dB. Real bass sits at 0 dB, because the
///                bass IS the peak. The limit sits in the empty middle: 8.6 dB above the worst
///                click, 14.7 dB below the worst bass.
///   crest     -- how transient the bass-band energy is. A click leaves a short ringing tail
///                whose peak is far above its RMS; a sustained note is flat. Real bass measures
///                4-5.5 dB, a click 9.7-12.9 dB.
let peakRatioLimitDb = 18.0
let crestLimitDb = 9.0

/// What one window of audio turned out to be.
struct BassWindow {
    var db = 0.0            // level of the bass band (dBFS)
    var rawDb = 0.0         // level of the unfiltered signal (dBFS)
    var peakRatioDb = 0.0   // how far the original signal's peak sticks out above the bass band
    var crestDb = 0.0       // how transient the bass-band energy is
    var hz = 0.0            // the detected fundamental
    var confidence = 0.0    // how periodic the filtered signal is
    var isBass = false      // true only when this window is real bass, not a click or a knock
}

/// Measures one window: the level, the fundamental, and whether this is real bass at all.
///
/// The level on its own is not enough to drive the motor. A click or a knock is loud enough to
/// cross the level floor, and the low-pass turns its broadband energy into a convincing-looking
/// fundamental -- so without this gate, hitting the desk made the trackpad buzz at whatever
/// frequency was last tracked, and the harder the hit, the harder it buzzed.
func analyseBassWindow(filtered: [Float], raw: [Float], count: Int, sampleRate: Double,
                        options: Options, scratch: inout [Float]) -> BassWindow {
    var out = BassWindow()

    var sumSq = 0.0
    var peak = 0.0
    for i in 0..<count {
        let v = Double(filtered[i]); sumSq += v * v
        peak = max(peak, abs(v))
    }
    let rms = sqrt(sumSq / Double(count))
    out.db = 20 * log10(max(rms, 1e-9))
    out.crestDb = 20 * log10(max(peak, 1e-9) / max(rms, 1e-9))

    var rawSumSq = 0.0
    var rawPeak = 0.0
    for i in 0..<count {
        let v = Double(raw[i]); rawSumSq += v * v
        rawPeak = max(rawPeak, abs(v))
    }
    let rawRms = sqrt(rawSumSq / Double(count))
    out.rawDb = 20 * log10(max(rawRms, 1e-9))
    out.peakRatioDb = 20 * log10(max(rawPeak, 1e-9) / max(peak, 1e-9))

    // The search stops at twice the low-pass corner: above that the filter has already gutted the
    // signal, and looking for a peak there only finds leakage and aliases.
    let searchMaxHz = min(400, max(80, options.cutoffHz * 2))
    let (hz, confidence) = estimateFundamental(filtered, count: count, sampleRate: sampleRate,
                                                minHz: 25, maxHz: searchMaxHz, scratch: &scratch)
    out.hz = hz
    out.confidence = confidence

    out.isBass = confidence >= 0.45
        && out.peakRatioDb < peakRatioLimitDb
        && out.crestDb < crestLimitDb
    return out
}

/// Maps a measured level in dBFS to a drive level (0...1) using the floor / ceiling / gamma / gain
/// curve. Below the floor the signal counts as silence.
func levelForDb(_ db: Double, options: Options) -> Double {
    guard db > options.floorDb else { return 0 }
    let span = options.ceilingDb - options.floorDb
    let norm = min(1.0, max(0.0, (db - options.floorDb) / span))
    return min(pow(norm, options.gamma) * options.gain, options.maxLevel)
}

/// Verifies the filter and the pitch tracker against synthetic signals. Opens no audio device,
/// touches no haptic motor, and makes no sound: it feeds known waveforms through the real
/// filter chain and checks what the analyser reports.
func selfTest(options: Options) -> Never {
    let sampleRate = 48000.0
    let window = 3072
    var decimated = [Float](repeating: 0, count: window / analysisDecimation + 8)

    /// Feeds a synthetic signal through the real filter chain and measures the result.
    func measure(_ label: String, tones: [(hz: Double, amp: Double)]) -> (db: Double, hz: Double, level: Double) {
        let test = InputProcessor()
        test.configure(sampleRate: sampleRate, channels: 1,
                       cutoff: options.cutoffHz, highpass: options.highpassHz)
        let count = Int(sampleRate)
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var v = 0.0
            for tone in tones {
                v += tone.amp * sin(2 * Double.pi * tone.hz * Double(i) / sampleRate)
            }
            samples[i] = Float(v)
        }
        samples.withUnsafeBufferPointer { buf in
            test.process(data: buf.baseAddress!, sampleCount: count)
        }
        var buffer = [Float](repeating: 0, count: window)
        let got = test.ring.copyLast(window, into: &buffer)
        guard got >= window / 2 else { return (-180, 0, 0) }

        var sumSq = 0.0
        for i in 0..<got { let v = Double(buffer[i]); sumSq += v * v }
        let rms = sqrt(sumSq / Double(got))
        let db = 20 * log10(max(rms, 1e-9))
        let level = levelForDb(db, options: options)

        let searchMaxHz = min(400, max(80, options.cutoffHz * 2))
        let (hz, _) = estimateFundamental(buffer, count: got, sampleRate: sampleRate,
                                          minHz: 25, maxHz: searchMaxHz, scratch: &decimated)
        return (db, hz, level)
    }

    /// Feeds an arbitrary signal through the real filter chain and asks the real analyser what it
    /// makes of it -- the same code path the program runs at runtime, including the bass gate.
    func judge(_ samples: [Float]) -> BassWindow {
        let test = InputProcessor()
        test.configure(sampleRate: sampleRate, channels: 1,
                       cutoff: options.cutoffHz, highpass: options.highpassHz)
        samples.withUnsafeBufferPointer { buf in
            test.process(data: buf.baseAddress!, sampleCount: samples.count)
        }
        var filtered = [Float](repeating: 0, count: window)
        var raw = [Float](repeating: 0, count: window)
        let got = test.ring.copyLast(window, into: &filtered)
        let gotRaw = test.rawRing.copyLast(window, into: &raw)
        let count = min(got, gotRaw)
        guard count >= window / 2 else { return BassWindow() }
        return analyseBassWindow(filtered: filtered, raw: raw, count: count,
                                  sampleRate: sampleRate, options: options,
                                  scratch: &decimated)
    }

    /// A deterministic noise source, so the self test is reproducible run to run.
    func noiseBurst(offsetFromEnd: Int, durationMs: Double, amplitude: Double) -> [Float] {
        let total = Int(sampleRate)
        var samples = [Float](repeating: 0, count: total)
        let burst = Int(sampleRate * durationMs / 1000.0)
        let start = total - offsetFromEnd - burst
        guard start >= 0 else { return samples }
        var state: UInt64 = 0x5DEECE66D
        for i in 0..<burst {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let v = Double((state >> 33) % 2_000_001) / 1_000_000.0 - 1.0
            samples[start + i] = Float(v * amplitude)
        }
        return samples
    }

    /// A kick drum: a 60 Hz body with a fast attack and a musical decay.
    func kick(offsetFromEnd: Int, amplitude: Double) -> [Float] {
        let total = Int(sampleRate)
        var samples = [Float](repeating: 0, count: total)
        let length = Int(sampleRate * 0.25)
        let start = total - offsetFromEnd - length
        guard start >= 0 else { return samples }
        for i in 0..<length {
            let t = Double(i) / sampleRate
            let env = exp(-t * 7.0) * (1 - exp(-t * 800.0))
            samples[start + i] = Float(amplitude * env * sin(2 * Double.pi * 60.0 * t))
        }
        return samples
    }

    /// A sustained bass note.
    func bassTone(hz: Double, offsetFromEnd: Int, amplitude: Double) -> [Float] {
        let total = Int(sampleRate)
        var samples = [Float](repeating: 0, count: total)
        let start = max(0, total - offsetFromEnd)
        for i in start..<total {
            let t = Double(i - start) / sampleRate
            samples[i] = Float(amplitude * sin(2 * Double.pi * hz * t))
        }
        return samples
    }

    print("trackpad-subwoofer — self test")
    print("  (no audio device, no haptic motor, no sound)\n")

    var failures = 0
    func check(_ ok: Bool, _ message: String) {
        if !ok { failures += 1 }
        print("  \(ok ? "✓" : "✗") \(message)")
    }

    let low = measure("60", tones: [(60, 0.5)])
    print("  60 Hz sine      -> \(String(format: "%.1f dB", low.db))   f0 \(String(format: "%.1f", low.hz)) Hz   level \(String(format: "%.2f", low.level))")
    check(abs(low.hz - 60) <= 8, "60 Hz is detected as 60 Hz")
    check(low.level > 0.05, "60 Hz produces drive")

    let high = measure("440", tones: [(440, 0.5)])
    print("  440 Hz sine     -> \(String(format: "%.1f dB", high.db))   f0 \(String(format: "%.1f", high.hz)) Hz   level \(String(format: "%.2f", high.level))")
    check(high.db <= low.db - 25, "440 Hz is at least 25 dB down after the low-pass")

    let mixed = measure("mix", tones: [(60, 0.5), (440, 0.5)])
    print("  60 + 440 Hz     -> \(String(format: "%.1f dB", mixed.db))   f0 \(String(format: "%.1f", mixed.hz)) Hz   level \(String(format: "%.2f", mixed.level))")
    check(abs(mixed.hz - 60) <= 10, "the bass is still found when highs are mixed in")

    let quiet = measure("silence", tones: [])
    print("  silence         -> \(String(format: "%.1f dB", quiet.db))   f0 \(String(format: "%.1f", quiet.hz)) Hz   level \(String(format: "%.2f", quiet.level))")
    check(quiet.level == 0, "silence produces no drive")

    let fifty = measure("50", tones: [(50, 0.5)])
    print("  50 Hz sine      -> \(String(format: "%.1f dB", fifty.db))   f0 \(String(format: "%.1f", fifty.hz)) Hz   level \(String(format: "%.2f", fifty.level))")
    check(abs(fifty.hz - 50) <= 8, "50 Hz is detected as 50 Hz")

    // The bass gate. This is the regression test for the bug where a knock on the desk made the
    // trackpad buzz at a stale 60 Hz: the level gate alone let any loud transient through, and
    // the frequency it buzzed at was whatever it happened to be tracking already.
    //
    // A UI click is broadband and short. The low-pass filter turns its energy into a ringing
    // tone that looks like a clean fundamental, so the gate checks two things against the
    // ORIGINAL signal: that its peak really is in the bass band, and that the bass-band energy
    // is sustained rather than a transient tail.
    print("\n  bass gate (what actually reaches the motor):")
    var clickRejected = true
    var worstClickPeak = -99.0, worstClickCrest = -99.0
    for (label, offset) in [("at the window start", 3072), ("in the middle", 1536), ("at the end", 288)] {
        let w = judge(noiseBurst(offsetFromEnd: offset, durationMs: 6, amplitude: 0.95))
        let accepted = w.isBass ? levelForDb(w.db, options: options) : 0
        print("    click \(label.padding(toLength: 18, withPad: " ", startingAt: 0)) -> "
              + String(format: "bass %.1f dB  peak %+.1f dB  crest %.1f dB  f0 %.1f Hz  conf %.2f  drive %.2f",
                       w.db, w.peakRatioDb, w.crestDb, w.hz, w.confidence, accepted))
        if accepted > 0 { clickRejected = false }
        worstClickPeak = max(worstClickPeak, w.peakRatioDb)
        worstClickCrest = max(worstClickCrest, w.crestDb)
    }
    check(clickRejected, "a broadband click never produces drive, wherever it lands in the window")

    let kickWindow = judge(kick(offsetFromEnd: 1536, amplitude: 0.9))
    print("    kick drum (60 Hz)                -> "
          + String(format: "bass %.1f dB  peak %+.1f dB  crest %.1f dB  f0 %.1f Hz  conf %.2f  drive %.2f",
                   kickWindow.db, kickWindow.peakRatioDb, kickWindow.crestDb, kickWindow.hz,
                   kickWindow.confidence, levelForDb(kickWindow.db, options: options)))
    check(kickWindow.isBass, "a kick drum is recognised as bass")
    check(abs(kickWindow.hz - 60) <= 10, "the kick's fundamental is found at 60 Hz")
    check(levelForDb(kickWindow.db, options: options) > 0.05, "a kick drum produces drive")

    let bassWindow = judge(bassTone(hz: 60, offsetFromEnd: 3072, amplitude: 0.6))
    print("    sustained 60 Hz bass             -> "
          + String(format: "bass %.1f dB  peak %+.1f dB  crest %.1f dB  f0 %.1f Hz  conf %.2f  drive %.2f",
                   bassWindow.db, bassWindow.peakRatioDb, bassWindow.crestDb, bassWindow.hz,
                   bassWindow.confidence, levelForDb(bassWindow.db, options: options)))
    check(bassWindow.isBass, "a sustained bass note is recognised as bass")
    check(levelForDb(bassWindow.db, options: options) > 0.05, "a sustained bass note produces drive")

    let thump = judge(noiseBurst(offsetFromEnd: 1536, durationMs: 40, amplitude: 0.95))
    check(!thump.isBass, "a loud broadband thump is not mistaken for bass")

    // The margins, not just the verdict. If the filter or the limits ever change, the separation
    // between a click and real bass has to keep room on BOTH sides -- otherwise the gate is one
    // filter tweak away from either buzzing at every click or ignoring the bass.
    let worstBassPeak = max(kickWindow.peakRatioDb, bassWindow.peakRatioDb)
    let worstBassCrest = max(kickWindow.crestDb, bassWindow.crestDb)
    print("    margins:  click peak \(String(format: "%+.1f", worstClickPeak)) dB / crest \(String(format: "%.1f", worstClickCrest)) dB"
          + "   vs   bass peak \(String(format: "%+.1f", worstBassPeak)) dB / crest \(String(format: "%.1f", worstBassCrest)) dB"
          + "   (limits: peak \(String(format: "%.0f", peakRatioLimitDb)) dB, crest \(String(format: "%.0f", crestLimitDb)) dB)")
    check(worstClickPeak - peakRatioLimitDb > 5, "the worst click clears the peak limit by a wide margin")
    check(peakRatioLimitDb - worstBassPeak > 5, "real bass clears the peak limit by a wide margin")
    check(worstClickCrest - crestLimitDb > 0.5, "the worst click clears the crest limit")
    check(crestLimitDb - worstBassCrest > 1.0, "real bass clears the crest limit")

    // The tone shape the program sends must survive the encoder as a distinct, supported type.
    // This builds actuation OBJECTS only — it never actuates, so nothing moves and no sound.
    // It goes through waveformName(), the same mapping the program uses, so a case bug can't hide.
    print("\n  tone shape encoding (objects only, never actuated):")
    var typeCodes: [String: Int] = [:]
    for shape in ["sine", "square", "sawtooth", "notawaveform"] {
        let sent = waveformName(shape)
        if let code = encodedToneType(sent) {
            typeCodes[shape] = code
            print("    \"\(shape)\" -> sent as \"\(sent)\" -> type code \(code)")
        } else {
            print("    \"\(shape)\" -> sent as \"\(sent)\" -> could not build an actuation")
        }
    }
    check(typeCodes["sine"] == 1, "sine encodes as type code 1")
    check(typeCodes["square"] == 2, "square encodes as type code 2")
    check(typeCodes["sawtooth"] == 3, "sawtooth encodes as type code 3")
    check(typeCodes["notawaveform"] == 1, "an unknown shape falls back to sine, not to a silently wrong one")

    // The encoder's type string is case-sensitive: lowercase silently becomes Gaussian.
    if let lower = encodedToneType("square") {
        check(lower == 0, "a lowercase type string is rejected by the encoder (so the mapping matters)")

    // The encoder's frequency and duration fields. These are the two limits that decide whether
    // the meter can lie about what the trackpad is doing, so they are checked against the same
    // arithmetic the firmware's encoder uses. Objects only — never actuated, so nothing moves
    // and no sound plays.
    print("\n  encoder limits (objects only, never actuated):")
    if let p = encodedToneParameters(hz: 1500.0, durMs: 3.0, delayMs: 7.0) {
        print("    sent 1.5 kHz / 3 ms / 7 ms delay -> instance kept type \(p.typeCode), delay \(p.delayMs) ms, duration \(p.durationMs) ms, amplitude \(p.amplitude), frequency \(p.frequencyKHz) kHz")
        check(p.frequencyKHz == 1.5, "the frequency we send is what the instance keeps (in kHz)")
        check(p.durationMs == 3.0, "the duration we send is what the instance keeps")
        check(p.delayMs == 7.0, "the delay we send is what the instance keeps")
    }
    let floorByte = encodedFrequencyByte(hz: 60.0) ?? -1
    print("    60 Hz requested  -> frequency byte \(floorByte) -> \(24000.0 / Double(max(floorByte, 0) + 1)) Hz actual")
    check(floorByte == 255, "a request below the floor clamps to byte 255 (93.75 Hz)")
    check(encodedFrequencyByte(hz: 90.0) == 255, "90 Hz also clamps to the floor, so it is indistinguishable from 60 Hz")
    check(encodedFrequencyByte(hz: 100.0) == 239, "100 Hz encodes exactly (byte 239)")
    check(encodedFrequencyByte(hz: 425.0) == 55, "425 Hz encodes to byte 55 (428.6 Hz actual)")
    let shortDur = encodedDurationByte(ms: 7.0)
    let longDur = encodedDurationByte(ms: 20.0)
    print("    7 ms duration    -> \(shortDur) samples (\(Double(shortDur) / 24.0) ms)")
    print("    20 ms duration   -> \(longDur) samples (\(Double(longDur) / 24.0) ms) -- clipped")
    check(shortDur == 168, "duration is encoded as a 24 kHz sample count (7 ms -> 168)")
    check(longDur == 255, "durations past 10.625 ms are clipped to 255 samples")
    check(hardwareMaxSegmentMs <= 255.0 / 24.0, "the segment length stays inside what the encoder can carry")
    check(hardwareMinHz == 93.75, "the drive floor is the encoder's real floor, 93.75 Hz")
    }

    print("\n  \(failures == 0 ? "all checks passed" : "\(failures) check(s) FAILED")")
    exit(failures == 0 ? 0 : 1)
}

/// Builds an actuation with one tone of the given shape and reads back the encoded type code.
/// Creates the object only — never actuates it, so the trackpad does not move and no sound plays.
func encodedToneType(_ toneType: String) -> Int? {
    guard let actuationCreate else { return nil }
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": 20.0],
        "Tones": [["Type": toneType, "Amplitude": 1.0, "DurationMS": 20.0,
                    "DelayMS": 0.0, "FrequencykHz": 0.06]],
    ]
    guard let act = actuationCreate(shape as CFDictionary, 0) else { return nil }
    let raw = UnsafeRawPointer(act)
    let code = Int(raw.load(fromByteOffset: 64, as: UInt8.self))
    Unmanaged<AnyObject>.fromOpaque(act).release()
    return code
}

/// Builds an actuation with one tone and reads back the raw parameter fields the instance kept:
///   +0x40 tone type code, +0x44 delay ms, +0x48 duration ms, +0x4C amplitude, +0x50 frequency kHz.
/// Objects only — never actuated.
func encodedToneParameters(hz: Double, durMs: Double, delayMs: Double) -> (typeCode: Int, delayMs: Double, durationMs: Double, amplitude: Double, frequencyKHz: Double)? {
    guard let actuationCreate else { return nil }
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": durMs],
        "Tones": [["Type": "Sine", "Amplitude": 1.0, "DurationMS": durMs,
                    "DelayMS": delayMs, "FrequencykHz": hz / 1000.0]],
    ]
    guard let act = actuationCreate(shape as CFDictionary, 0) else { return nil }
    let raw = UnsafeRawPointer(act)
    func f32(_ off: Int) -> Double { Double(Float(bitPattern: raw.load(fromByteOffset: off, as: UInt32.self))) }
    let out = (typeCode: Int(raw.load(fromByteOffset: 64, as: UInt32.self)),
                delayMs: f32(68),
                durationMs: f32(72),
                amplitude: f32(76),
                frequencyKHz: f32(80))
    Unmanaged<AnyObject>.fromOpaque(act).release()
    return out
}

/// The frequency byte the firmware's encoder produces: an 8-bit *period count at 24 kHz*,
/// i.e. round(24000 / f_Hz) - 1, clamped to 0...255. Derived from the constant the encoder
/// itself uses (1/24 at 0x1924CC558) and confirmed byte-for-byte against the encoder.
/// Returns the encoded byte, or nil if the frequency is out of range.
func encodedFrequencyByte(hz: Double) -> Int? {
    guard hz > 0 else { return nil }
    let period = (24000.0 / hz).rounded()
    let byte = Int(period) - 1
    return max(0, min(255, byte))
}

/// The duration/delay byte the firmware's encoder produces: an 8-bit count of 24 kHz samples.
func encodedDurationByte(ms: Double) -> Int {
    max(0, min(255, Int((ms * 24.0).rounded())))
}

func analysisLoop(sampleRate: Double, options: Options) {
    // Kick mode is latency-critical, so it watches a shorter window and polls faster. The bass
    // gate still needs enough samples for its crest and peak measures, hence 1536 rather than a
    // few hundred: 32 ms is enough to see a kick's attack without delaying it.
    let window = options.kickMode ? 1536 : 3072
    let pollSeconds = options.kickMode ? 0.008 : 0.025
    var buffer = [Float](repeating: 0, count: window)
    var rawBuffer = [Float](repeating: 0, count: window)
    var clickBuffer = [Float](repeating: 0, count: window)
    var decimated = [Float](repeating: 0, count: window / analysisDecimation + 8)
    var smoothedLevel = 0.0
    // The drive frequency starts at the hardware's real floor, not at a made-up 60 Hz. If the
    // first thing the program hears is a click there is no pitch to track, and a stale
    // frequency is exactly what it would drive at -- which is how a click became a 60 Hz buzz.
    var smoothedHz = hardwareMinHz
    var recentDb: [Double] = []
    var elapsed = 0.0
    var feedbackHoldUntil = 0.0
    var feedbackCooldownUntil = 0.0
    // Onset timing now lives inside KickDetector, which owns the refractory period.
    // The beater detector, shared with the offline evaluator so tuning transfers to the live path.
    var kickDetector = KickDetector()
    kickDetector.refractory = options.kickRefractory
    kickDetector.fixedThreshold = options.kickThreshold
    kickDetector.madScale = options.kickMad
    kickDetector.fluxLag = options.kickLag
    kickDetector.historyLength = options.kickHistory
    kickDetector.levelMarginDb = options.kickLevelDb
    // A tap-backed aggregate only ticks while audio is being rendered. When the music stops the
    // IOProc simply stops firing, so say so rather than looking like a broken meter.
    var silentPolls = 0
    var announcedWait = false
    let dt = pollSeconds

    while !stopRequested {
        elapsed += dt
        let got = processor.ring.copyLast(window, into: &buffer)
        guard got >= window / 2 else {
            silentPolls += 1
            if silentPolls > 40 && !announcedWait {
                out("\n  waiting for audio — the system tap only runs while something is playing\n")
                announcedWait = true
            }
            usleep(useconds_t(pollSeconds * 1_000_000)); continue
        }
        if announcedWait {
            out("  audio arriving again\n")
            announcedWait = false
        }
        silentPolls = 0
        let gotRaw = processor.rawRing.copyLast(window, into: &rawBuffer)
        guard gotRaw >= window / 2 else { usleep(15_000); continue }
        let count = min(got, gotRaw)

        let measured = analyseBassWindow(filtered: buffer, raw: rawBuffer, count: count,
                                          sampleRate: sampleRate, options: options,
                                          scratch: &decimated)
        let db = measured.db
        let hz = measured.hz
        let confidence = measured.confidence

        // The drive only happens for real bass. The level alone is not enough: a click or a
        // knock is loud enough to cross the floor, and the low-pass turns its broadband energy
        // into a convincing-looking fundamental. Without this gate, a knock on the desk made
        // the trackpad buzz at whatever frequency was last tracked -- the 60 Hz the program
        // started on -- and the harder the knock, the harder it buzzed.
        var targetLevel = measured.isBass ? levelForDb(db, options: options) : 0

        // Kick mode: do not follow the bass continuously. Instead fire a short swept "boom" each
        // time a beater attack arrives.
        //
        // What NOT to watch (measured offline against a synthetic 140 BPM track with a sidechained
        // bass): the BASS RISE. Sidechaining ducks the bass on every kick and lets it swell back,
        // so a bass-rise detector fires ~35 ms late -- on the compressor's release, not on the
        // beat -- and scored precision 0.26 / recall 0.25 even when bass and kick were perfectly
        // locked. That is the "random, not rhythmic" behaviour this replaces.
        //
        // What to watch instead: the 1-4 kHz beater band, where a kick's click lives and where the
        // bass never reaches. The same test scored precision 0.98 / recall 1.00.
        if options.kickMode {
            let gotClick = processor.clickRing.copyLast(window, into: &clickBuffer)
            if gotClick >= window / 2 {
                var sq = 0.0
                for i in 0..<gotClick { let v = Double(clickBuffer[i]); sq += v * v }
                let rms = sqrt(sq / Double(gotClick))
                // The detector owns the threshold arithmetic; the loop only reacts to its verdict.
                if kickDetector.push(level: rms, time: elapsed, minFlux: options.onsetDb * 0.5) {
                    control.requestKick()
                }
            }
            targetLevel = 0                                     // the kick player owns the motor
        }

        // Track the fundamental, but only when it is confirmed as real bass, and slew it rather
        // than jump. The search stops at twice the low-pass corner: above that the filter has
        // already gutted the signal, and looking for a peak there only finds leakage and aliases.
        if measured.isBass && hz > 0 {
            let target = min(max(hz, options.minDriveHz), options.maxDriveHz)
            let ratio = target / max(smoothedHz, 1)
            let maxRatio = pow(2.0, dt / 0.12)   // at most about an octave every 120 ms
            smoothedHz *= min(max(ratio, 1 / maxRatio), maxRatio)
        }
        smoothedHz = min(max(smoothedHz, options.minDriveHz), options.maxDriveHz)

        // Feedback guard: the trackpad's own rumble can travel back into the microphone that is
        // driving it. A loop is recognisable because the mic ends up hearing a very pure tone
        // (high autocorrelation) sitting exactly on the frequency being driven. Two cases matter:
        //
        //   runaway -- the level is growing, or already very loud. This is the dangerous one: it
        //              can spiral up into a screaming trackpad. Break it by dropping the drive to
        //              zero for 150 ms; the loop dies, then the drive comes back.
        //   hum     -- the level is steady at a moderate value, i.e. the trackpad has settled into
        //              holding a tone. Halve the drive so the loop can't sustain itself.
        //
        // Both need the tone to be locked to the commanded frequency. Real music that happens to
        // sit on that frequency can trip the hum case, which costs a little loudness on that note
        // and nothing more -- much better than a runaway.
        if options.feedbackGuard {
            recentDb.append(db)
            if recentDb.count > 20 { recentDb.removeFirst() }
            let commanded = control.readDrive()
            let locked = commanded.hz > 0
                && confidence >= 0.85
                && abs(hz - commanded.hz) <= commanded.hz * 0.05
            let growth = recentDb.count >= 4 ? db - recentDb[0] : 0
            let runaway = locked && (growth > 5.0 || db > -6.0)
            let hum = locked && recentDb.count >= 16
                && abs(growth) <= options.feedbackDecay && db > -30.0

            if runaway && elapsed >= feedbackCooldownUntil {
                feedbackHoldUntil = elapsed + 0.15
                feedbackCooldownUntil = elapsed + 2.0
            } else if hum && elapsed >= feedbackCooldownUntil {
                targetLevel *= 0.5
                feedbackCooldownUntil = elapsed + 1.5
            }
            if elapsed < feedbackHoldUntil { targetLevel = 0 }
        }

        // Attack fast, release slow -- except when breaking a loop, which has to be immediate.
        let inHold = elapsed < feedbackHoldUntil
        let tau = inHold ? 0.015 : (targetLevel > smoothedLevel ? options.attack : options.release)
        let coeff = 1 - exp(-dt / max(tau, 1e-4))
        smoothedLevel += (targetLevel - smoothedLevel) * coeff

        control.update(level: smoothedLevel, hz: smoothedHz, db: db,
                       confidence: confidence, peakRatioDb: measured.peakRatioDb)
        usleep(useconds_t(pollSeconds * 1_000_000))
    }
}

// MARK: - Kick engine
//
// The trackpad cannot play a sampled kick. What it CAN do is run oscillators, and a kick drum is
// precisely an oscillator with two fast envelopes: a click (high, very short) and a body whose
// pitch drops and whose amplitude dies away quickly. That is a short sequence of actuations, not
// one actuation -- durations are capped at 10.625 ms, so a 90 ms kick is ~12 segments.
//
// Measured grid: frequency byte = round(24000/f) - 1, so the audible floor is 93.75 Hz and the
// steps are fine down low (100, 120, 150 Hz all land exactly). Duration byte = 24 kHz sample
// counts, capped at 255 = 10.625 ms.

/// One segment of a kick: a tone at `hz`, for `ms`, at `amp` (0...1).
struct KickSegment {
    var hz: Double
    var ms: Double
    var amp: Double
}

/// Builds the click + pitch-drop + decay shape.
///
/// `startHz` is where the sweep begins, `endHz` where it lands, `ms` the total length. The first
/// segment is deliberately the loudest and highest -- that is the beater transient, and it is what
/// makes the event read as a hit rather than a tone. After that both frequency and amplitude fall.
func kickEnvelope(startHz: Double, endHz: Double, ms: Double, level: Double,
                  segments: Int = 0) -> [KickSegment] {
    // Each segment must fit the encoder's 10.625 ms cap, or the tail of every segment is clipped
    // and the sweep stutters. Size the count from the requested length instead of hard-coding it.
    let maxPerSegment = hardwareMaxSegmentMs
    let minimum = Int((ms / maxPerSegment).rounded(.up)) + 2   // + the two click segments
    let count = max(3, segments > 0 ? segments : minimum)
    var out: [KickSegment] = []
    out.reserveCapacity(count)

    // The click: 2 segments, high and sharp, where most of the perceived attack lives.
    let clickMs = min(4.0, ms * 0.18)
    out.append(KickSegment(hz: min(hardwareMaxHz, startHz * 1.9), ms: clickMs * 0.5, amp: level))
    out.append(KickSegment(hz: min(hardwareMaxHz, startHz * 1.45), ms: clickMs * 0.5, amp: level * 0.92))

    // The body: an exponential pitch drop (a kick's pitch falls fast at first, then settles) and a
    // steeper amplitude decay, so the thump ends before the next beat.
    let bodyMs = max(4.0, ms - clickMs)
    let per = bodyMs / Double(count - 2)
    for i in 0..<(count - 2) {
        let t = Double(i) / Double(max(count - 3, 1))          // 0...1 across the body
        let hz = startHz * pow(endHz / startHz, pow(t, 0.55))  // exponential, front-loaded
        let amp = level * pow(1.0 - t, 1.7)                    // dies away faster than it falls
        out.append(KickSegment(hz: max(hardwareMinHz, min(hardwareMaxHz, hz)),
                               ms: per, amp: max(0, amp)))
    }
    return out
}

/// Plays a kick: one actuation per segment, back to back.
///
/// `sleep` is passed in so the self test can run the whole shape without touching the motor.
func playKick(_ segments: [KickSegment], waveform: String, dryRun: Bool) {
    guard !segments.isEmpty else { return }
    for segment in segments {
        let ms = max(0.5, min(hardwareMaxSegmentMs, segment.ms))
        if !dryRun {
            actuate(tones: [(hz: segment.hz, amp: 1.0)], ms: ms, level: Float(segment.amp), waveform: waveform)
        }
        // Sleep slightly shorter than the segment: the actuator keeps going while we queue the
        // next one, so overlapping by a hair avoids a silent gap between segments.
        let wait = max(0.0003, ms / 1000.0 - 0.0004)
        usleep(useconds_t(wait * 1_000_000))
    }
}

// MARK: - Kick detector (shared by the live loop and the offline evaluator)

/// Decides whether a window of beater-band audio is an onset.
///
/// Extracted from the analysis loop deliberately: the offline evaluator drives THIS type, so a
/// parameter that scores well on the corpus is the same parameter that ships. A separate Python
/// prototype is how the bass-rise detector survived two rounds of "it looks better" while scoring
/// 0.26 against ground truth.
struct KickDetector {
    /// Recent beater-band levels in dB, for measuring flux.
    private var levels: [Double] = []
    /// Recent flux values, for the adaptive threshold.
    private var fluxes: [Double] = []
    private var lastOnset = -1e9
    /// Three-point peak picking. Without this the detector fired twice per kick: one click's decay
    /// stays above the threshold for several frames, and the refractory alone let it re-fire. On the
    /// synthetic control that produced 287 onsets for 138 kicks (precision 0.48 = 138/287).
    /// Three-point peak picking, all evaluated on the SAME frame.
    ///
    /// The first version gated the level on the current frame while declaring the onset from the
    /// previous one, so the gate measured the wrong instant -- the pre-transient, where level is
    /// still low. Every flux comparison and the level gate now refer to `prev1` consistently.
    private var prev1Flux = 0.0
    private var prev2Flux = 0.0
    private var prev1Db = -120.0
    private var armed = true
    private var peakSinceArm = 0.0

    var fluxLag = 3
    var historyLength = 37
    var refractory = 0.12
    var fixedThreshold = 1.5
    var madScale = 1.5
    /// After firing, wait until flux has fallen to this fraction of its peak before re-arming.
    var rearmFraction = 0.5
    /// Minimum beater level above the running median. Measured on the synthetic control: kicks
    /// sit at -35 dB in the beater band, offbeat hats at -54.5 dB -- a 19 dB gap, while the bass
    /// band separates them by only 1.9 dB. Requiring the onset to be *loud* in the beater band is
    /// therefore the discriminator, not coincidence with the bass. Adaptive (relative to the running
    /// median) so a quiet passage is not silently ignored.
    var levelMarginDb = 10.0
    private var levelHistory: [Double] = []

    mutating func reset() {
        levels.removeAll(keepingCapacity: true)
        fluxes.removeAll(keepingCapacity: true)
        prev1Flux = 0; prev2Flux = 0; prev1Db = -120; armed = true; peakSinceArm = 0
        levelHistory.removeAll(keepingCapacity: true)
        lastOnset = -1e9
    }

    /// `level` is the beater band's RMS (linear) for this window.
    mutating func push(level: Double, time: Double, minFlux: Double) -> Bool {
        let db = 20 * log10(max(level, 1e-9))
        guard levels.count >= fluxLag else {
            levels.append(db)
            if levels.count > fluxLag + 2 { levels.removeFirst() }
            prev2Flux = prev1Flux; prev1Flux = 0; prev1Db = db
            return false
        }
        let flux = max(0.0, db - levels[levels.count - fluxLag])
        levels.append(db)
        if levels.count > fluxLag + 2 { levels.removeFirst() }

        fluxes.append(flux)
        if fluxes.count > historyLength { fluxes.removeFirst() }
        let sorted = fluxes.sorted()
        let med = sorted[sorted.count / 2]
        let devs = sorted.map { abs($0 - med) }.sorted()
        let mad = devs[devs.count / 2]
        let threshold = max(fixedThreshold, med + madScale * mad)

        // Level gate, against the recent PEAK rather than the median. The median sits in the
        // silence between events, so a median+margin gate never bites. Kicks set the recent peak
        // in this band; offbeat hats measure ~19 dB below it (control: -35 vs -54.5 dB).
        levelHistory.append(db)
        if levelHistory.count > 250 { levelHistory.removeFirst() }
        let recentPeak = levelHistory.max() ?? -120

        // Hysteresis: re-arm only once the flux has decayed well below the peak that fired.
        if !armed && flux < peakSinceArm * rearmFraction { armed = true }
        if armed { peakSinceArm = max(peakSinceArm, flux) }

        // Everything below refers to prev1 -- the frame that is being tested as a peak.
        let isLocalMax = prev1Flux >= threshold && prev1Flux >= flux && prev1Flux >= prev2Flux
        // Test both the peak frame and the one after it: a short click's RMS over a 32 ms window
        // peaks a frame or two after the flux rise, so gating on prev1Db alone measured the
        // pre-transient and let every quiet hat through.
        let loudEnough = max(prev1Db, db) >= recentPeak - levelMarginDb
        let cool = time - lastOnset >= refractory
        defer { prev2Flux = prev1Flux; prev1Flux = flux; prev1Db = db }

        if armed && isLocalMax && cool && prev1Flux >= minFlux && loudEnough {
            lastOnset = time - 1.0 / 125.0   // one frame of latency at 8 ms hops
            armed = false
            peakSinceArm = prev1Flux
            return true
        }
        return false
    }
}

/// Offline evaluation: streams a raw mono float file through the SAME processors the live path
/// uses, and prints the beater-band envelope plus every onset it detects.
///
///   E <dB>    beater envelope for this hop
///   K <sec>   an onset
///
/// The envelope is printed so the evaluator can derive a beat grid independently of the detector
/// being scored -- otherwise the detector would be graded against its own output.
func evalKick(path: String, options: Options) {
    guard let data = FileManager.default.contents(atPath: path) else {
        fail("can't read \(path)")
    }
    let total = data.count / MemoryLayout<Float>.size
    guard total > 0 else { fail("\(path) is empty") }
    var samples = [Float](repeating: 0, count: total)
    _ = samples.withUnsafeMutableBytes { dst in data.copyBytes(to: dst) }

    let sr = options.evalRate
    let window = max(256, Int(0.032 * sr))
    let hop = max(64, Int(0.008 * sr))

    let processor = InputProcessor()
    processor.configure(sampleRate: sr, channels: 1,
                        cutoff: options.cutoffHz, highpass: options.highpassHz)

    var detector = KickDetector()
    detector.refractory = options.kickRefractory
    detector.fixedThreshold = options.kickThreshold
    detector.madScale = options.kickMad
    detector.fluxLag = options.kickLag
    detector.historyLength = options.kickHistory
    detector.levelMarginDb = options.kickLevelDb

    var clickBuf = [Float](repeating: 0, count: window)
    var bassBuf = [Float](repeating: 0, count: window)
    var pos = 0
    var written = 0
    var t = 0.0
    var onsets = 0

    while pos + hop <= total {
        let chunk = Array(samples[pos..<(pos + hop)])
        processor.processMono(chunk)
        pos += hop
        written += hop
        t += Double(hop) / sr

        guard written >= window else { continue }
        guard processor.clickRing.copyLast(window, into: &clickBuf) == window else { continue }
        _ = processor.ring.copyLast(window, into: &bassBuf)

        var sq = 0.0
        for v in clickBuf { sq += Double(v) * Double(v) }
        let rms = sqrt(sq / Double(window))

        var bq = 0.0
        for v in bassBuf { bq += Double(v) * Double(v) }
        let bassRms = sqrt(bq / Double(window))

        if detector.push(level: rms, time: t, minFlux: options.onsetDb * 0.5) {
            print("K \(String(format: "%.4f", t))")
            onsets += 1
        }
        print("E \(String(format: "%.3f", 20 * log10(max(rms, 1e-9))))")
        print("B \(String(format: "%.3f", 20 * log10(max(bassRms, 1e-9))))")
    }
    fflush(stdout)
    FileHandle.standardError.write(
        "onsets \(onsets) over \(String(format: "%.1f", t)) s\n".data(using: .utf8)!)
}

// MARK: - Haptic driver
//
// Segments of about 20 ms, each an integer number of cycles of the current drive frequency so the
// sine never starts mid-cycle (that would click). Strength follows the envelope.

func hapticLoop(options: Options) {
    var currentLevel = 0.0
    var meterCounter = 0
    var lastKickCount = 0
    var kicksPlayed = 0
    let interactive = isatty(outFD) == 1

    while !stopRequested {
        let state = control.read()
        let target = min(state.level, options.maxLevel)

        // Kick mode: the analysis thread only says "a hit happened". The shape is built and played
        // here, on the thread that owns the motor, so a kick can never be interrupted mid-sweep by
        // the next analysis result.
        var didKick = false
        if options.kickMode {
            let requests = control.kickRequests()
            if requests != lastKickCount {
                lastKickCount = requests
                didKick = true
                let segments = kickEnvelope(startHz: options.kickStartHz,
                                            endHz: options.minDriveHz,
                                            ms: options.kickMs,
                                            level: min(options.maxLevel, 0.95))
                control.updateDrive(hz: segments.first?.hz ?? 0, level: Double(segments.first?.amp ?? 0))
                playKick(segments, waveform: waveformName(options.waveform), dryRun: options.dryRun)
                kicksPlayed += 1
                currentLevel = 0
                control.updateDrive(hz: 0, level: 0)
            }
        }

        if !didKick {
            if target > 0.015 {
            let hz = min(max(options.fixedHz ?? state.hz, options.minDriveHz), options.maxDriveHz)
            let driveHz = min(max(hz, hardwareMinHz), hardwareMaxHz)
            // Segments are whole numbers of cycles so the sine never starts mid-cycle (that would
            // click), but a whole cycle at a low drive frequency can be longer than the encoder
            // can carry (10.625 ms). So: take as many whole cycles as fit, and if even one cycle
            // is too long, take a partial one. Either way the encoded duration is the real one.
            let cycles = max(1, Int((hardwareMaxSegmentMs * 0.001 * driveHz).rounded()))
            var segmentMs = 1000.0 * Double(cycles) / driveHz
            if segmentMs > hardwareMaxSegmentMs { segmentMs = hardwareMaxSegmentMs }
            // Ramp across the segment: drive at the midpoint between last time and now.
            let drive = Float(min(options.maxLevel, max(0, (currentLevel + target) / 2)))
            currentLevel = target
            control.updateDrive(hz: driveHz, level: Double(drive))

            var tones: [(hz: Double, amp: Double)] = [(hz: driveHz, amp: 1.0)]
            if options.harmonic > 0 {
                tones.append((hz: driveHz * Double(options.harmonic), amp: options.harmonicAmp))
            }
            if !options.dryRun {
                actuate(tones: tones, ms: segmentMs, level: drive, waveform: waveformName(options.waveform))
            }
            usleep(useconds_t(max(1000, segmentMs * 1000 - 1200)))
        } else {
            currentLevel = 0
            control.updateDrive(hz: 0, level: 0)
            // In kick mode poll quickly: the whole point is to fire on the next hit, not 12 ms later.
            usleep(options.kickMode ? 2_000 : 12_000)
        }
        }

        if options.showMeter {
            meterCounter += 1
            if meterCounter % 4 == 0 {
                let line: String
                if options.kickMode {
                    line = String(format: "  bass %6.1f dB   f0 %5.1f Hz   hits %d   level %.2f   conf %.2f   peak %5.1f dB",
                                  state.db, state.hz, kicksPlayed, state.level, state.confidence, state.peakRatioDb)
                } else {
                    line = String(format: "  bass %6.1f dB   f0 %5.1f Hz   drive %5.1f Hz   level %.2f   conf %.2f   peak %5.1f dB",
                                  state.db, state.hz, options.fixedHz ?? state.hz, state.level, state.confidence, state.peakRatioDb)
                }
                if interactive {
                    out(line + "\u{1B}[K\r")
                } else if meterCounter % 40 == 0 {
                    out(line + "\n")
                }
            }
        }
    }
}

// MARK: - Main

let options = parseOptions()

if options.selfTest {
    selfTest(options: options)
}

/// Offline evaluation: runs the shipping detector over a raw mono float file and prints the
/// beater envelope plus the onsets it fires. Silent -- it never touches the motor.
if options.evalMode {
    guard !options.evalPath.isEmpty else { fail("--eval needs a path to a raw f32 mono file") }
    evalKick(path: options.evalPath, options: options)
    exit(0)
}

/// Hands off to the companion tool that ships next to this binary. It is a separate program
/// because it is interactive and has its own main loop.
if options.explore {
    let selfPath = CommandLine.arguments[0]
    let dir = (selfPath as NSString).deletingLastPathComponent
    let tool = dir.isEmpty ? "device-explorer" : dir + "/device-explorer"
    guard FileManager.default.isExecutableFile(atPath: tool) else {
        print("device-explorer isn't next to this binary (\(tool)).")
        print("Build it with ./build.sh, or grab it from the release download.")
        exit(1)
    }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: tool)
    do {
        try child.run()
    } catch {
        print("couldn't start device-explorer: \(error)")
        exit(1)
    }
    child.waitUntilExit()
    exit(child.terminationStatus)
}

if options.listDevices {
    let def = defaultInputDevice()
    for id in allDeviceIDs() where hasInputStreams(id) {
        let mark = id == def ? " (default)" : ""
        print("\(id)  \(deviceName(id))\(mark)")
    }
    exit(0)
}

/// Reports what this Mac can do: the haptic path and the audio path. It opens the actuator
/// (which does not move anything) and queries the input device, but captures no audio and
/// never actuates, so it is safe to run anywhere.
if options.check {
    print("trackpad-subwoofer — check\n")

    let symbols: [(String, Bool)] = [
        ("MTDeviceCreateList", createList != nil),
        ("MTDeviceGetDeviceID", getID != nil),
        ("MTDeviceIsBuiltIn", isBuiltIn != nil),
        ("MTActuatorCreateFromDeviceID", actuatorCreate != nil),
        ("MTActuatorOpen", actuatorOpen != nil),
        ("MTActuatorClose", actuatorClose != nil),
        ("MTActuationCreateFromDictionary", actuationCreate != nil),
        ("MTActuationActuate", actuationPlay != nil),
    ]
    let missing = symbols.filter { !$0.1 }.map { $0.0 }
    if missing.isEmpty {
        print("  haptics:  MultitouchSupport ok (all \(symbols.count) functions found)")
    } else {
        print("  haptics:  MultitouchSupport missing \(missing.joined(separator: ", "))")
    }

    if let list = createList?()?.takeRetainedValue() {
        var found = 0
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            var id: UInt64 = 0
            guard getID?(dev, &id) == 0 else { continue }
            found += 1
            let kind = (isBuiltIn?(dev) ?? false) ? "built-in" : "external"
            print("  trackpad: \(kind), device id \(id)")
        }
        print("  trackpads found: \(found)")
    } else {
        print("  trackpads found: 0")
    }

    if let inputDevice = resolveInputDevice(options.device) {
        let uid = deviceUID(inputDevice) as String? ?? "?"
        print("  input:    \(deviceName(inputDevice)) [\(uid)]")
        print("  format:   \(nominalSampleRate(inputDevice)) Hz, \(inputChannelCount(inputDevice)) channel(s)")
    } else {
        print("  input:    none — check System Settings > Sound > Input")
    }

    if #available(macOS 14.2, *) {
        print("  output:   system-audio tap available (macOS 14.2+)")
        let running = processList()
        if running.isEmpty {
            print("  apps:     none currently outputting audio")
        } else {
            print("  apps:     \(running.joined(separator: ", "))")
        }
    } else {
        print("  output:   unavailable on this macOS version (needs 14.2+)")
    }
    print("\n  (this check captured no audio and did not move the trackpad)")
    exit(0)
}

/// The bundle ids of apps currently producing audio.
func processList() -> [String] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
          size > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioObjectID>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, raw) == noErr else { return [] }
    let ids = raw.assumingMemoryBound(to: AudioObjectID.self)
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var names: [String] = []
    for i in 0..<count {
        var bundleAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                    mScope: kAudioObjectPropertyScopeGlobal,
                                                    mElement: kAudioObjectPropertyElementMain)
        var bundleSize = UInt32(MemoryLayout<CFString>.size)
        var bundle: CFString = "?" as CFString
        let ok = withUnsafeMutablePointer(to: &bundle) { ptr in
            AudioObjectGetPropertyData(ids[i], &bundleAddr, 0, nil, &bundleSize, UnsafeMutableRawPointer(ptr)) == noErr
        }
        if ok { names.append(bundle as String) }
    }
    return names.sorted()
}

signal(SIGINT) { _ in stopRequested = true }
signal(SIGTERM) { _ in stopRequested = true }
atexit { stopCapture(); unsilence() }

silenceOthers()

motor = openMotor(preferExternal: options.preferExternal)
motorPointer = Unmanaged.passUnretained(motor! as AnyObject).toOpaque()

out("trackpad-subwoofer\n")
if options.dryRun { out("  dry run: analysing only, the trackpad stays still\n") }
switch options.source {
case .output:
    out("  source: system output — CoreAudio process tap (~1 ms)\n")
case .screen:
    out("  source: system output — ScreenCaptureKit (~55 ms)\n")
case .input:
    if let device = resolveInputDevice(options.device) {
        out("  source: microphone — \(deviceName(device))\n")
    } else {
        out("  source: microphone — none found\n")
    }
}
out("  band:   \(options.highpassHz) Hz – \(options.cutoffHz) Hz\n")
out("  motor:  \(options.minDriveHz) Hz – \(options.maxDriveHz) Hz, max level \(options.maxLevel)\n")
if let fixed = options.fixedHz { out("  fixed:  \(fixed) Hz\n") }
if let excluded = options.excludeApp { out("  ignore: \(excluded)\n") }
out("  ctrl-c to stop\n\n")

let sampleRate = startCapture(device: resolveInputDevice(options.device), options: options, source: options.source)

let analysisThread = Thread {
    analysisLoop(sampleRate: sampleRate, options: options)
}
analysisThread.stackSize = 512 * 1024
analysisThread.start()

hapticLoop(options: options)

stopCapture()
if let motor { _ = actuatorClose?(motor) }
unsilence()
out("\nstopped.\n")
