// churn — WebRTC's AVAudioEngine module playing and recording while the Mac's default output and
// input move between the built-in devices and a Bluetooth headset, as when AirPods connect during
// a call. Reproduces the AVAudioIOUnit property-listener crash of Desktop 0.3.33 (vault todo 371)
// and checks `CallAudioRouter`'s answer to it, which is compiled in from the app (`build.sh`).
//
//   churn devices                        the candidates, by transport (never by name)
//   churn run SECONDS [keep|keepfree|router]
//                                        switch the defaults every 1.5 s. Without a mode WebRTC
//                                        frees each engine it replaces (the crash: 4 runs of 4);
//                                        `keep` holds them, `keepfree` frees them 10 s after the
//                                        switching stops, `router` observes with the app's router
//   churn hold SECONDS [router]          switch nothing: a person connects the headset by hand
//   churn cycles N                       start and stop N times without touching the devices: is a
//                                        release on quiet hardware safe?
//   churn restore INPUT_ID OUTPUT_ID     put the defaults back (`trials.sh` does after each run)
//
// CHURN_PERIOD (seconds between switches, default 1.5) and CHURN_SPLIT (the input follows the
// output this much later, default 0) set the pace. It needs a built-in and a Bluetooth input and
// output, and stops with exit 3 when the headset goes. It changes the Mac's sound: ask first.
//
// Prints only ids, transports, sample rates and counters: device names can carry a person's name.

import AVFAudio
import CoreAudio
import Foundation
import WebRTC

func prop<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ zero: T) -> T? {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var v = zero
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func setDefault(_ sel: AudioObjectPropertySelector, _ id: AudioDeviceID) -> OSStatus {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v = id
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &v)
}

func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioDeviceID {
    prop(AudioObjectID(kAudioObjectSystemObject), sel, kAudioObjectPropertyScopeGlobal, AudioDeviceID(0)) ?? 0
}

func hasStreams(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Bool {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr && size > 0
}

struct Dev { let id: AudioDeviceID; let transport: UInt32; let input: Bool; let output: Bool; let rate: Double }

func devices() -> [Dev] {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
    return ids.map { id in
        Dev(id: id, transport: prop(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0,
            input: hasStreams(id, kAudioObjectPropertyScopeInput), output: hasStreams(id, kAudioObjectPropertyScopeOutput),
            rate: prop(id, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)) ?? 0)
    }
}

func transportName(_ t: UInt32) -> String {
    switch t {
    case kAudioDeviceTransportTypeBuiltIn: return "built-in"
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
    case kAudioDeviceTransportTypeUSB: return "usb"
    case kAudioDeviceTransportTypeAggregate: return "aggregate"
    case kAudioDeviceTransportTypeVirtual: return "virtual"
    default: return "other"
    }
}

func pick(_ bt: Bool, input: Bool) -> AudioDeviceID? {
    devices().first { d in
        (input ? d.input : d.output) &&
            (bt ? (d.transport == kAudioDeviceTransportTypeBluetooth || d.transport == kAudioDeviceTransportTypeBluetoothLE)
                : d.transport == kAudioDeviceTransportTypeBuiltIn)
    }?.id
}

final class Observer: NSObject, RTCAudioDeviceModuleDelegate, @unchecked Sendable {
    let keep: Bool
    private let lock = NSLock()
    private var kept: [AVAudioEngine] = []
    private(set) var created = 0, released = 0
    init(keep: Bool) { self.keep = keep }

    var keptCount: Int { lock.lock(); defer { lock.unlock() }; return kept.count }
    func freeKept() { lock.lock(); let k = kept; kept = []; lock.unlock(); _ = k.count }

    func audioDeviceModule(_ m: RTCAudioDeviceModule, didReceiveSpeechActivityEvent e: RTCSpeechActivityEvent) {}
    func audioDeviceModule(_ m: RTCAudioDeviceModule, didCreateEngine engine: AVAudioEngine) -> Int {
        lock.lock(); created += 1; lock.unlock(); return 0
    }
    func audioDeviceModule(_ m: RTCAudioDeviceModule, willEnableEngine engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool, isVoiceProcessingEnabled: Bool) -> Int { 0 }
    func audioDeviceModule(_ m: RTCAudioDeviceModule, willStartEngine engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int { 0 }
    func audioDeviceModule(_ m: RTCAudioDeviceModule, didStopEngine engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int { 0 }
    func audioDeviceModule(_ m: RTCAudioDeviceModule, didDisableEngine engine: AVAudioEngine, isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int { 0 }
    func audioDeviceModule(_ m: RTCAudioDeviceModule, willReleaseEngine engine: AVAudioEngine) -> Int {
        lock.lock(); released += 1; if keep { kept.append(engine) }; lock.unlock(); return 0
    }
    func audioDeviceModule(_ m: RTCAudioDeviceModule, engine: AVAudioEngine, configureInputFromSource source: AVAudioNode?, toDestination destination: AVAudioNode, format: AVAudioFormat, context: [AnyHashable: Any]) -> Int { 0 }
    func audioDeviceModule(_ m: RTCAudioDeviceModule, engine: AVAudioEngine, configureOutputFromSource source: AVAudioNode, toDestination destination: AVAudioNode?, format: AVAudioFormat, context: [AnyHashable: Any]) -> Int { 0 }
    func audioDeviceModuleDidUpdateDevices(_ m: RTCAudioDeviceModule) {}
}

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
switch args.dropFirst().first {
case "devices":
    let di = defaultDevice(kAudioHardwarePropertyDefaultInputDevice), dout = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
    for d in devices() where d.input || d.output {
        print("\(d.id) \(transportName(d.transport)) \(d.input ? "in" : "")\(d.output ? "out" : "") \(Int(d.rate))Hz\(d.id == di ? " default-in" : "")\(d.id == dout ? " default-out" : "")")
    }
    print("defaults \(di) \(dout)")
case "restore":
    let i = AudioDeviceID(args[2])!, o = AudioDeviceID(args[3])!
    print("restore in=\(setDefault(kAudioHardwarePropertyDefaultInputDevice, i)) out=\(setDefault(kAudioHardwarePropertyDefaultOutputDevice, o))")
case "run":
    let seconds = Double(args[2])!
    let mode = args.count > 3 ? args[3] : ""
    let keep = mode == "keep" || mode == "keepfree"
    guard let inA = pick(false, input: true), let outA = pick(false, input: false),
          let inB = pick(true, input: true), let outB = pick(true, input: false)
    else { print("need built-in and bluetooth input and output"); exit(2) }
    let observer = Observer(keep: keep)
    let factory = RTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine, bypassVoiceProcessing: false,
                                           encoderFactory: nil, decoderFactory: nil, audioProcessingModule: nil)
    let adm = factory.audioDeviceModule
    adm.setPlatformVoiceProcessingAllowed(false)
    adm.observer = mode == "router" ? (CallAudioRouter.shared as RTCAudioDeviceModuleDelegate) : observer
    print("start playout=\(adm.initPlayout())/\(adm.startPlayout()) recording=\(adm.initRecording())/\(adm.startRecording()) keep=\(keep)")
    var flips = 0
    let t0 = Date()
    // CHURN_PERIOD: seconds between switches (1.5 = stress; 20 = a headset connecting now and then).
    // CHURN_SPLIT: the input follows the output this much later, as when AirPods connect.
    let env = ProcessInfo.processInfo.environment
    let period = Double(env["CHURN_PERIOD"] ?? "") ?? 1.5, split = Double(env["CHURN_SPLIT"] ?? "") ?? 0
    print("period=\(period) split=\(split)")
    let timer = Timer(timeInterval: period, repeats: true) { _ in
        flips += 1
        let bt = flips % 2 == 1
        let so = setDefault(kAudioHardwarePropertyDefaultOutputDevice, bt ? outB : outA)
        if split > 0 { Thread.sleep(forTimeInterval: split) }
        let si = setDefault(kAudioHardwarePropertyDefaultInputDevice, bt ? inB : inA)
        if !devices().contains(where: { $0.id == inB }) || !devices().contains(where: { $0.id == outB }) {
            print("headset gone at flip \(flips) created=\(observer.created) released=\(observer.released)"); exit(3)
        }
        if period > 5 || flips % 4 == 0 || si != noErr || so != noErr {
            print(String(format: "t=%.0fs flips=%d created=%d released=%d kept=%d playing=%d recording=%d st=%d/%d",
                         Date().timeIntervalSince(t0), flips, observer.created, observer.released, observer.keptCount,
                         adm.playing ? 1 : 0, adm.recording ? 1 : 0, si, so))
        }
    }
    RunLoop.main.add(timer, forMode: .default)
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    timer.invalidate()
    print("stop recording=\(adm.stopRecording()) playout=\(adm.stopPlayout())")
    RunLoop.main.run(until: Date().addingTimeInterval(3))
    if mode == "router" { RunLoop.main.run(until: Date().addingTimeInterval(15)) }
    if mode == "keepfree" {
        RunLoop.main.run(until: Date().addingTimeInterval(10))
        let n = observer.keptCount
        DispatchQueue.global().async { observer.freeKept() }
        RunLoop.main.run(until: Date().addingTimeInterval(3))
        print("freed \(n)")
    }
    let busy = prop(inB, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 9
    print("done flips=\(flips) created=\(observer.created) released=\(observer.released) kept=\(observer.keptCount) bt-in-busy=\(busy)")
case "hold":
    // A call that stays up while a person connects and disconnects the headset by hand.
    let seconds = Double(args[2])!
    let router = args.count > 3 && args[3] == "router"
    let observer = Observer(keep: false)
    let factory = RTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine, bypassVoiceProcessing: false,
                                           encoderFactory: nil, decoderFactory: nil, audioProcessingModule: nil)
    let adm = factory.audioDeviceModule
    adm.setPlatformVoiceProcessingAllowed(false)
    adm.observer = router ? (CallAudioRouter.shared as RTCAudioDeviceModuleDelegate) : observer
    print("hold router=\(router) playout=\(adm.initPlayout())/\(adm.startPlayout()) recording=\(adm.initRecording())/\(adm.startRecording())")
    let t0 = Date()
    var last = ""
    let timer = Timer(timeInterval: 1, repeats: true) { _ in
        let ds = devices()
        let tr = { (id: AudioDeviceID) in ds.first { $0.id == id }.map { transportName($0.transport) } ?? "none" }
        let now = "in=\(tr(defaultDevice(kAudioHardwarePropertyDefaultInputDevice))) out=\(tr(defaultDevice(kAudioHardwarePropertyDefaultOutputDevice))) bt=\(ds.filter { $0.transport == kAudioDeviceTransportTypeBluetooth }.count)"
        if now != last {
            print(String(format: "t=%.0fs %@ created=%d released=%d", Date().timeIntervalSince(t0), now, observer.created, observer.released))
            last = now
        }
    }
    RunLoop.main.add(timer, forMode: .default)
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    print("stop recording=\(adm.stopRecording()) playout=\(adm.stopPlayout())")
    RunLoop.main.run(until: Date().addingTimeInterval(router ? 15 : 3))
    print("done created=\(observer.created) released=\(observer.released)")
case "cycles":
    let n = Int(args[2])!
    let observer = Observer(keep: false)
    let factory = RTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine, bypassVoiceProcessing: false,
                                           encoderFactory: nil, decoderFactory: nil, audioProcessingModule: nil)
    let adm = factory.audioDeviceModule
    adm.setPlatformVoiceProcessingAllowed(false)
    adm.observer = observer
    for i in 1...n {
        _ = adm.initPlayout(); _ = adm.startPlayout(); _ = adm.initRecording(); _ = adm.startRecording()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        _ = adm.stopRecording(); _ = adm.stopPlayout()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        if i % 10 == 0 { print("cycle \(i) created=\(observer.created) released=\(observer.released)") }
    }
    print("done cycles=\(n) created=\(observer.created) released=\(observer.released)")
default:
    print("usage: churn devices | run SECONDS [keep] | restore IN OUT")
    exit(2)
}
