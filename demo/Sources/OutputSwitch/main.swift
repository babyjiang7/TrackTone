import CoreAudio
import Foundation

// Small helper to exercise the "default output device changed" path of EqDemo.
//
//   OutputSwitch list
//   OutputSwitch aggregate-on     create "EqDemo Test Output" (aggregate over the current
//                                 default output) and make it the default output
//   OutputSwitch aggregate-off    restore the previous default output and destroy the aggregate
//
// State (previous UID) is kept in /tmp/eqdemo-output-switch-state.txt

let stateFile = "/tmp/eqdemo-output-switch-state.txt"
let testAggregateUID = "eqdemo.test.output"
let testAggregateName = "EqDemo Test Output"

func caCheck(_ status: OSStatus, _ what: String) {
    if status != noErr { fputs("\(what) failed (OSStatus \(status))\n", stderr) }
}

func allDevices() -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids)
    return ids
}

func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var value: Unmanaged<CFString>? = nil
    let status = withUnsafeMutablePointer(to: &value) { pointer in
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
    }
    guard status == noErr, let string = value?.takeRetainedValue() else { return "?" }
    return string as String
}

func hasOutput(_ id: AudioObjectID) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return false }
    return size > 0
}

func defaultOutputDevice() -> AudioObjectID {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
    return deviceID
}

@discardableResult
func setDefaultOutput(_ id: AudioObjectID) -> OSStatus {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var mutable = id
    return AudioObjectSetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address,
        0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &mutable
    )
}

func deviceID(withUID uid: String) -> AudioObjectID? {
    for id in allDevices() where stringProperty(id, kAudioDevicePropertyDeviceUID) == uid {
        return id
    }
    return nil
}

func deviceID(named name: String) -> AudioObjectID? {
    for id in allDevices() where hasOutput(id) && stringProperty(id, kAudioDevicePropertyDeviceNameCFString) == name {
        return id
    }
    return nil
}

func makeTestAggregate(over subDeviceUID: String) -> AudioObjectID? {
    let description: [String: Any] = [
        kAudioAggregateDeviceNameKey: testAggregateName,
        kAudioAggregateDeviceUIDKey: testAggregateUID,
        kAudioAggregateDeviceMainSubDeviceKey: subDeviceUID,
        kAudioAggregateDeviceIsPrivateKey: false,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: subDeviceUID]],
    ]
    var aggregateID = AudioObjectID(kAudioObjectUnknown)
    let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
    caCheck(status, "AudioHardwareCreateAggregateDevice")
    return status == noErr ? aggregateID : nil
}

func commandList() {
    let current = defaultOutputDevice()
    for id in allDevices() where hasOutput(id) {
        let marker = id == current ? "*" : " "
        let name = stringProperty(id, kAudioDevicePropertyDeviceNameCFString)
        let uid = stringProperty(id, kAudioDevicePropertyDeviceUID)
        print("\(marker) \(id)\t\(name)\t\(uid)")
    }
}

func aggregateOn() {
    if FileManager.default.fileExists(atPath: stateFile) {
        fputs("state file exists — run aggregate-off first\n", stderr)
        exit(1)
    }
    let previous = defaultOutputDevice()
    let previousUID = stringProperty(previous, kAudioDevicePropertyDeviceUID)
    let previousName = stringProperty(previous, kAudioDevicePropertyDeviceNameCFString)

    // Clean up a leftover test aggregate from an interrupted run
    if let stale = deviceID(withUID: testAggregateUID) {
        AudioHardwareDestroyAggregateDevice(stale)
        usleep(200_000)
    }

    guard let aggregateID = makeTestAggregate(over: previousUID) else { exit(1) }
    // wait until alive (up to 3 s)
    var aliveAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    for _ in 0..<30 {
        var alive: UInt32 = 0
        var aliveSize = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(aggregateID, &aliveAddress, 0, nil, &aliveSize, &alive)
        if alive != 0 { break }
        usleep(100_000)
    }

    let status = setDefaultOutput(aggregateID)
    caCheck(status, "set default output → aggregate")
    try? previousUID.write(toFile: stateFile, atomically: true, encoding: .utf8)
    print("aggregate on: default output was \"\(previousName)\" (uid \(previousUID)) → \"\(testAggregateName)\" (id \(aggregateID))")
}

func aggregateOff() {
    guard let previousUID = try? String(contentsOfFile: stateFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines), !previousUID.isEmpty else {
        fputs("no state file — nothing to restore\n", stderr)
        exit(1)
    }
    if let previous = deviceID(withUID: previousUID) {
        let status = setDefaultOutput(previous)
        caCheck(status, "set default output → previous")
        print("aggregate off: default output restored to \"\(stringProperty(previous, kAudioDevicePropertyDeviceNameCFString))\" (id \(previous))")
    } else {
        fputs("previous device UID \(previousUID) not found\n", stderr)
        exit(1)
    }
    usleep(200_000)
    if let aggregate = deviceID(withUID: testAggregateUID) {
        let status = AudioHardwareDestroyAggregateDevice(aggregate)
        caCheck(status, "destroy test aggregate")
        print("aggregate destroyed (id \(aggregate))")
    }
    try? FileManager.default.removeItem(atPath: stateFile)
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first ?? "list" {
case "list":
    commandList()
case "aggregate-on":
    aggregateOn()
case "aggregate-off":
    aggregateOff()
case "clean":
    if let aggregate = deviceID(withUID: testAggregateUID) {
        let status = AudioHardwareDestroyAggregateDevice(aggregate)
        caCheck(status, "destroy test aggregate")
        print("test aggregate destroyed (id \(aggregate))")
    } else {
        print("no test aggregate present")
    }
case "set":
    guard args.count > 1 else {
        fputs("usage: OutputSwitch set <uid-or-exact-name>\n", stderr)
        exit(1)
    }
    if let id = deviceID(withUID: args[1]) ?? deviceID(named: args[1]) {
        let status = setDefaultOutput(id)
        caCheck(status, "set default output")
        print("default output → \(stringProperty(id, kAudioDevicePropertyDeviceNameCFString)) (id \(id))")
    } else {
        fputs("no such output device: \(args[1])\n", stderr)
        exit(1)
    }
default:
    print("""
    usage: OutputSwitch <command>
      list              list output devices (* = default)
      aggregate-on      wrap the current default output in a test aggregate and switch to it
      aggregate-off     restore the previous default output and destroy the test aggregate
      set <uid|name>    set default output device
    """)
}
