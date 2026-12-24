// studio-output — the guest's Studio playout (`StudioPlayoutOutput`, compiled in from the app) fed
// silence in real time while the Mac's output changes under it. Reproduces the program that went
// quiet for the rest of the studio when AirPods were connected (vault todo 457): AVAudioEngine
// follows a new default output of the same format by itself, and stops when the format changes.
//
//   studio-output rate          the default output's sample rate goes 48 → 44.1 → 48 kHz, and back to
//                               what it was. It changes the Mac's sound for ten seconds: ask first
//   studio-output hold SECONDS  changes nothing: a person connects and removes a headset
//
//   studio-output host          `rate` for the host's side: a private aggregate on the default output,
//                               as the capture's (`StudioProcessTap`), with no tap in it. Prints how
//                               many frames a second it hands over. Changes the Mac's sound too
//
// One line a second: is the output asking for samples, how much is waiting, and the output's rate.
// The verdict is the last line: PASS when the output runs at the end at its target depth.
// Prints rates and counters, never a device's name.

import AVFAudio
import CoreAudio
import Foundation

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}

func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ zero: T) -> T {
    var a = address(selector), value = zero, size = UInt32(MemoryLayout<T>.size)
    AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value)
    return value
}

func defaultOutput() -> AudioDeviceID {
    read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
}

func rate(of device: AudioDeviceID) -> Float64 { read(device, kAudioDevicePropertyNominalSampleRate, Float64(0)) }

func set(rate: Float64, on device: AudioDeviceID) {
    var a = address(kAudioDevicePropertyNominalSampleRate), value = rate
    let status = AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
    print("— output set to \(Int(rate)) Hz: \(status)")
}

/// The host's side. `StudioProcessTap` reads the program through an aggregate whose clock is the
/// output device of the moment it started.
func host() throws -> Never {
    let device = defaultOutput(), before = rate(of: device)
    let uid = read(device, kAudioDevicePropertyDeviceUID, nil as Unmanaged<CFString>?)!.takeRetainedValue() as String
    var aggregate = AudioDeviceID(0)
    let description: [String: Any] = [
        kAudioAggregateDeviceNameKey: "Konstruct Studio stand", kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceMainSubDeviceKey: uid,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
    ]
    print("aggregate:", AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate))
    nonisolated(unsafe) var frames = 0
    var proc: AudioDeviceIOProcID?
    AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, DispatchQueue(label: "io")) { _, _, _, out, _ in
        let list = UnsafeMutableAudioBufferListPointer(out)
        if let first = list.first { frames += Int(first.mDataByteSize) / 4 / max(1, Int(first.mNumberChannels)) }
        for buffer in list { memset(buffer.mData, 0, Int(buffer.mDataByteSize)) }
    }
    print("start:", AudioDeviceStart(aggregate, proc))
    func watch(_ seconds: Int) {
        for _ in 0..<seconds {
            let was = frames
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            print("\(frames - was) frames in a second, aggregate at \(Int(rate(of: aggregate))) Hz, output at \(Int(rate(of: device))) Hz")
        }
    }
    watch(2)
    set(rate: 44_100, on: device)
    watch(4)
    set(rate: before, on: device)
    watch(3)
    if let proc { AudioDeviceStop(aggregate, proc) }
    AudioHardwareDestroyAggregateDevice(aggregate)
    print("restored: \(rate(of: device) == before)")
    exit(0)
}

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
let mode = arguments.count > 1 ? arguments[1] : ""
if mode == "host" { try host() }
let target = 0.4
let playout = StudioPlayout(channels: 2, sampleRate: 48_000, targetSeconds: target)

// The host: a packet of silence as often as its frames last.
let packet = 1_152
let feed = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "feed", qos: .userInteractive))
let began = Date()
nonisolated(unsafe) var sent: UInt64 = 0
feed.schedule(deadline: .now(), repeating: .milliseconds(10))
feed.setEventHandler {
    let due = UInt64(Date().timeIntervalSince(began) * 48_000)
    while sent + UInt64(packet) <= due {
        playout.write([Int32](repeating: 0, count: packet * 2), firstFrame: sent)
        sent += UInt64(packet)
    }
}
feed.resume()

let output = try StudioPlayoutOutput(playout: playout)
var last = 0
var asking = false
func watch(_ seconds: Int) {
    for _ in 0..<seconds {
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        asking = playout.renders != last
        print("\(asking ? "plays " : "STANDS") fill \(Int(playout.fillSeconds * 1_000)) ms, dropped \(playout.droppedSamples), output \(Int(rate(of: defaultOutput()))) Hz")
        last = playout.renders
    }
}

switch mode {
case "rate":
    let device = defaultOutput(), before = rate(of: device)
    watch(2)
    set(rate: before == 44_100 ? 48_000 : 44_100, on: device)
    watch(5)
    set(rate: before, on: device)
    watch(4)
    if rate(of: device) != before { print("NOT RESTORED: the output runs at \(Int(rate(of: device))) Hz, was \(Int(before))") }
case "hold":
    watch(arguments.count > 2 ? Int(arguments[2]) ?? 60 : 60)
default:
    print("usage: studio-output rate | hold SECONDS | host")
    exit(2)
}
output.stop()
let depth = playout.fillSeconds
print(asking && abs(depth - target) < 0.15 ? "PASS" : "FAIL: asking for samples \(asking), depth \(Int(depth * 1_000)) ms")
exit(asking && abs(depth - target) < 0.15 ? 0 : 1)
