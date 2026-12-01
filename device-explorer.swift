// device-explorer — work out what this Mac is actually playing, and what it can hear.
//
// The subwoofer listens to the system mix. This tool shows you, device by device, what is there:
//
//   * SYSTEM AUDIO — everything apps play, captured with ScreenCaptureKit. This is exactly what
//     the subwoofer listens to in its default mode.
//   * each INPUT device (microphone), read directly. Useful for seeing the difference between
//     "the music" and "the room".
//
// Output devices are listed for information (which one is the default tells you where the sound
// is going), but they are not captured individually: ScreenCaptureKit taps the system mix that
// is rendered to the default output.
//
// READ ONLY. It never plays a sound, never changes the default device, never unmutes anything,
// and never touches the haptic motor. System audio needs Screen Recording permission; without
// it, that source reports an error instead of audio.

import CoreAudio
import AudioToolbox
import ScreenCaptureKit
import CoreMedia
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
func out(_ s: String) { print(s); fflush(stdout) }

// MARK: - Level measurement

final class Meter {
    private let lock = NSLock()
    private var sumSq = 0.0
    private var peak = 0.0
    private var count = 0
    private var bassSq = 0.0
    private var lp1 = LowPass(), lp2 = LowPass()
    private var phase = 0.0

    func reset() {
        lock.lock()
        sumSq = 0; peak = 0; count = 0; bassSq = 0
        lp1.reset(); lp2.reset()
        lock.unlock()
    }

    func add(_ values: UnsafePointer<Float>, count n: Int) {
        lock.lock()
        for i in 0..<n {
            let v = Double(values[i])
            sumSq += v * v
            peak = max(peak, abs(v))
            let b = lp2.process(lp1.process(v))
            bassSq += b * b
        }
        count += n
        lock.unlock()
    }

    struct Reading {
        var rmsDb = -180.0
        var peakDb = -180.0
        var bassRatio = 0.0
        var samples = 0
    }

    func read() -> Reading {
        lock.lock(); defer { lock.unlock() }
        var r = Reading()
        guard count > 0 else { return r }
        r.samples = count
        r.rmsDb = 20 * log10(max(sqrt(sumSq / Double(count)), 1e-12))
        r.peakDb = 20 * log10(max(peak, 1e-12))
        r.bassRatio = sumSq > 1e-18 ? bassSq / sumSq : 0
        return r
    }
}

/// Simple biquad low-pass, used only to estimate how much energy sits in the bass.
final class LowPass {
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    init(hz: Double = 120, rate: Double = 48000) {
        let w0 = 2 * Double.pi * hz / rate
        let alpha = sin(w0) / (2 * 0.7071067811865476)
        let cw = cos(w0)
        let a0 = 1 + alpha
        b0 = ((1 - cw) / 2) / a0; b1 = (1 - cw) / a0; b2 = ((1 - cw) / 2) / a0
        a1 = (-2 * cw) / a0; a2 = (1 - alpha) / a0
    }
    func reset() { x1 = 0; x2 = 0; y1 = 0; y2 = 0 }
    func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

func verdict(_ r: Meter.Reading) -> String {
    if r.samples == 0 { return "nothing captured" }
    if r.peakDb < -100 { return "DIGITAL SILENCE" }
    if r.rmsDb < -65 { return "almost nothing" }
    if r.bassRatio > 0.45 && r.rmsDb > -45 { return "MUSIC (bass-heavy)" }
    if r.rmsDb > -45 { return "sound, but not bass-heavy" }
    return "quiet signal"
}

func bar(_ db: Double, width: Int = 28) -> String {
    // -70 dB .. 0 dB
    let norm = max(0, min(1, (db + 70) / 70))
    let filled = Int((norm * Double(width)).rounded())
    return String(repeating: "█", count: filled) + String(repeating: "·", count: width - filled)
}

// MARK: - Device listing

func deviceName(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(0)
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return "?" }
    var name: CFString = "" as CFString
    let ok = withUnsafeMutablePointer(to: &name) { ptr in
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr)) == noErr
    }
    return ok ? (name as String) : "?"
}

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

func streams(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> [(id: AudioObjectID, channels: Int)] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                          mScope: scope,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioObjectID>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return [] }
    let ids = raw.assumingMemoryBound(to: AudioObjectID.self)
    var result: [(AudioObjectID, Int)] = []
    for i in 0..<(Int(size) / MemoryLayout<AudioObjectID>.size) {
        let stream = ids[i]
        var cAddr = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat,
                                               mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var cSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioObjectGetPropertyData(stream, &cAddr, 0, nil, &cSize, &asbd) == noErr, asbd.mChannelsPerFrame > 0 {
            result.append((stream, Int(asbd.mChannelsPerFrame)))
        }
    }
    return result
}

func defaultDevice(_ selector: UInt32) -> AudioDeviceID? {
    var id = AudioDeviceID(0)
    var addr = AudioObjectPropertyAddress(mSelector: selector,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
    return id == 0 ? nil : id
}

func nominalSampleRate(_ id: AudioDeviceID) -> Double {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var rate = 48000.0
    var size = UInt32(MemoryLayout<Double>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr else { return 48000 }
    return rate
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
    return Array(UnsafeBufferPointer(start: ids, count: Int(size) / MemoryLayout<AudioDeviceID>.size))
}

// MARK: - System audio (ScreenCaptureKit)

final class SystemAudio: NSObject, SCStreamOutput {
    let meter = Meter()
    var error: String?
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
        guard let first = buffers.first, let data = first.mData else { return }
        // Non-interleaved: measure each channel, they are all the same signal split up.
        meter.add(data.assumingMemoryBound(to: Float.self),
                  count: Int(first.mDataByteSize) / MemoryLayout<Float>.size)
    }
}

/// Starts a ScreenCaptureKit audio stream. Returns nil (and sets `error`) if it can't.
func startSystemAudio(_ output: SystemAudio) -> SCStream? {
    let semaphore = DispatchSemaphore(value: 0)
    var stream: SCStream?
    var failure: String?
    Task {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else {
                failure = "no display available"; semaphore.signal(); return
            }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.capturesAudio = true
            config.sampleRate = 48000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
            let s = SCStream(filter: filter, configuration: config, delegate: nil)
            try s.addStreamOutput(output, type: .audio, sampleHandlerQueue: .global(qos: .userInitiated))
            try await s.startCapture()
            stream = s
        } catch {
            failure = "\(error)"
        }
        semaphore.signal()
    }
    semaphore.wait()
    if let failure { output.error = failure; return nil }
    return stream
}

// MARK: - Input device capture

final class InputCapture {
    let meter = Meter()
    var queue: AudioQueueRef?
    var rate = 48000.0

    func start(device: AudioDeviceID) -> Bool {
        rate = nominalSampleRate(device)
        let channels = max(1, min(2, streams(device, scope: kAudioObjectPropertyScopeInput).first?.channels ?? 1))
        var format = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0)

        let cb: AudioQueueInputCallback = { _, queue, buffer, _, _, userData in
            guard let userData else { return }
            let capture = Unmanaged<InputCapture>.fromOpaque(userData).takeUnretainedValue()
            let n = Int(buffer.pointee.mAudioDataByteSize) / MemoryLayout<Float>.size
            if n > 0 {
                let data = UnsafeRawPointer(buffer.pointee.mAudioData).assumingMemoryBound(to: Float.self)
                capture.meter.add(data, count: n)
            }
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }

        var q: AudioQueueRef?
        guard AudioQueueNewInput(&format, cb, Unmanaged.passUnretained(self).toOpaque(),
                                 nil, nil, 0, &q) == noErr, let queue = q else { return false }
        if let uid = deviceUID(device) {
            var cfUID: CFString = uid
            _ = withUnsafeMutablePointer(to: &cfUID) { ptr in
                AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice,
                                      UnsafeMutableRawPointer(mutating: ptr),
                                      UInt32(MemoryLayout<CFString>.size))
            }
        }
        for _ in 0..<4 {
            var buffer: AudioQueueBufferRef?
            guard AudioQueueAllocateBuffer(queue, UInt32(1024 * channels * 4), &buffer) == noErr,
                  let b = buffer else { continue }
            AudioQueueEnqueueBuffer(queue, b, 0, nil)
        }
        guard AudioQueueStart(queue, nil) == noErr else {
            AudioQueueDispose(queue, true)
            return false
        }
        self.queue = queue
        return true
    }

    func stop() {
        if let queue {
            AudioQueueStop(queue, true)
            AudioQueueDispose(queue, true)
        }
        queue = nil
    }
}

// MARK: - Interactive loop

let defaultOut = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
let defaultIn = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)

let outputDevices = allDeviceIDs().filter { !streams($0, scope: kAudioObjectPropertyScopeOutput).isEmpty }
let inputDevices = allDeviceIDs().filter { !streams($0, scope: kAudioObjectPropertyScopeInput).isEmpty }

out("")
out("  device-explorer — what is this Mac playing, and what can it hear?")
out("")
out("  OUTPUT devices (where the sound goes — the default is where your music comes out)")
for id in outputDevices {
    let ch = streams(id, scope: kAudioObjectPropertyScopeOutput).first?.channels ?? 0
    let mark = id == defaultOut ? "   <-- default (music goes here)" : ""
    out(String(format: "      %@  (%d ch, %.0f Hz)%@",
               deviceName(id) as NSString, ch, nominalSampleRate(id), mark as NSString))
}
out("")
out("  SOURCES you can listen to")
out("    [1] SYSTEM AUDIO — everything apps play   <-- this is what the subwoofer uses")
var index = 2
for id in inputDevices {
    let mark = id == defaultIn ? "  <-- default mic" : ""
    out(String(format: "    [%d] %@ (microphone)%@", index, deviceName(id) as NSString, mark as NSString))
    index += 1
}
out("")
out("  Type a number, then watch the meter for 5 seconds while music plays.")
out("  L = live meter on system audio until you press Enter.   q = quit.")
out("")

func snapshot(source: Int) {
    let meter = Meter()
    var cleanup = {}
    var label = ""

    if source == 1 {
        label = "SYSTEM AUDIO"
        let audio = SystemAudio()
        guard let stream = startSystemAudio(audio) else {
            out("  ERROR: \(audio.error ?? "unknown")")
            out("  System audio needs Screen Recording permission:")
            out("    System Settings -> Privacy & Security -> Screen Recording")
            return
        }
        cleanup = {
            let semaphore = DispatchSemaphore(value: 0)
            Task { try? await stream.stopCapture(); semaphore.signal() }
            _ = semaphore.wait(timeout: .now() + 2)
        }
        Thread.sleep(forTimeInterval: 5.0)
        let r = audio.meter.read()
        cleanup()
        out(String(format: "  %@: RMS %6.1f dB   bass %3.0f%%   -> %@",
                   label as NSString, r.rmsDb, r.bassRatio * 100, verdict(r) as NSString))
        out("  \(bar(r.rmsDb))")
        return
    }

    let deviceID = inputDevices[source - 2]
    label = deviceName(deviceID)
    let capture = InputCapture()
    guard capture.start(device: deviceID) else {
        out("  could not open \(label) — no permission, or the device refused.")
        return
    }
    Thread.sleep(forTimeInterval: 5.0)
    capture.stop()
    let r = capture.meter.read()
    out(String(format: "  %@: RMS %6.1f dB   bass %3.0f%%   -> %@",
               label as NSString, r.rmsDb, r.bassRatio * 100, verdict(r) as NSString))
    out("  \(bar(r.rmsDb))")
    _ = meter
}

func live() {
    let audio = SystemAudio()
    guard let stream = startSystemAudio(audio) else {
        out("  ERROR: \(audio.error ?? "unknown")")
        return
    }
    out("  live — play music. press Enter to stop.")
    var running = true
    let watch = Thread {
        _ = readLine()
        running = false
    }
    watch.start()
    while running {
        let r = audio.meter.read()
        out(String(format: "\r  %@  %6.1f dB  bass %3.0f%%  ", bar(r.rmsDb), r.rmsDb, r.bassRatio * 100))
        Thread.sleep(forTimeInterval: 0.2)
    }
    let semaphore = DispatchSemaphore(value: 0)
    Task { try? await stream.stopCapture(); semaphore.signal() }
    _ = semaphore.wait(timeout: .now() + 2)
    out("")
}

while true {
    out("  > ")
    guard let line = readLine(strippingNewline: true)?.trimmingCharacters(in: .whitespaces) else { break }
    if line.isEmpty { continue }
    let lowered = line.lowercased()
    if lowered == "q" || lowered == "quit" { break }
    if lowered == "l" || lowered == "live" { live(); continue }
    guard let n = Int(line), n >= 1, n <= inputDevices.count + 1 else {
        out("  pick 1...\(inputDevices.count + 1), L, or q.")
        continue
    }
    snapshot(source: n)
}

out("")
exit(0)
