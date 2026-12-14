// dictate-around-duck — turn other apps' audio down until SIGINT/SIGTERM, the way macOS Dictation
// does. It works on any output device, including ones with no volume control, because it doesn't
// change the device volume: it asks Core Audio to lower
// everything else that's playing. It records nothing.
//
//   dictate-around-duck [--level min|mid|max]     default mid
//
// Exits on its own if the process that started it goes away. Built by
// install.sh with swiftc; macOS 14 or later.

import CoreAudio
import Foundation

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

var level: Float32 = 0.18
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "--level":
        switch args.popFirst() {
        case "min": level = 0.5
        case "mid": level = 0.18
        case "max": level = 0.06
        default: fail("--level takes min, mid or max")
        }
    default: fail("usage: dictate-around-duck [--level min|mid|max]")
    }
}

// Resolve at runtime because AudioDeviceDuck is an undocumented Core Audio API.
// Opening a voice-processing input here can suspend a running headset mic.
typealias Duck = @convention(c) (AudioDeviceID, Float32, UnsafePointer<AudioTimeStamp>?, Float32) -> OSStatus
guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AudioDeviceDuck") else {
    fail("Core Audio ducking unavailable")
}
let setDuck = unsafeBitCast(symbol, to: Duck.self)
var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                         mScope: kAudioObjectPropertyScopeGlobal,
                                         mElement: kAudioObjectPropertyElementMain)
var device = AudioDeviceID(kAudioObjectUnknown)
var size = UInt32(MemoryLayout<AudioDeviceID>.size)
guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                 &size, &device) == noErr, device != kAudioObjectUnknown else {
    fail("No default output device")
}

func finish() -> Never {
    guard setDuck(device, 1, nil, 0.2) == noErr else { fail("Could not release ducking") }
    exit(0)
}
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
var sources: [DispatchSourceSignal] = []
for s in [SIGINT, SIGTERM] {
    let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
    src.setEventHandler { finish() }
    src.resume()
    sources.append(src)
}
// Never outlive the caller: if Hammerspoon quits or crashes, stop ducking.
let parent = getppid()
Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    if getppid() != parent { finish() }
}
guard setDuck(device, level, nil, 0.12) == noErr else { fail("Could not lower output") }
RunLoop.main.run()
