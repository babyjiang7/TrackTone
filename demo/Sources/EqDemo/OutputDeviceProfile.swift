import CoreAudio
import Foundation

/// Which kind of output device is playing → decides the baseline EQ.
///
/// - `builtinSpeaker`: MacBook built-in speakers → neutral. Apple already tunes these speakers,
///   and stacking another baseline with preset plus song correction sounded too aggressive.
/// - `headphone`: 3.5 mm jack (data source `hdpn`) or Bluetooth → VLC headphone baseline.
/// - `other`: everything else (USB, HDMI, virtual devices) → neutral.
enum OutputDeviceProfile: String {
    case builtinSpeaker
    case headphone
    case other

    var label: String {
        switch self {
        case .builtinSpeaker: return "内置扬声器"
        case .headphone: return "耳机"
        case .other: return "其它设备"
        }
    }

    var baseline: [Float] {
        switch self {
        case .builtinSpeaker:
            // Was: Apple「小型扬声器」= [3, 3, 2.95, 1.95, 0.7, -0.55, -1.8, -3, -3, -3].
            // Dropped (2026-12-23): stacked on top of the preset + per-song corr it got extreme
            // (classical track: bass +8.5 dB, 1–4 kHz −6 dB → muffled, lost detail; pausing EQ
            // sounded clearly better). MacBook speakers are already tuned by Apple.
            return [Float](repeating: 0, count: EQPreset.bandFrequencies.count)
        case .headphone:
            // VLC「headphones」10 段预设 (60,170,310,600,1k,3k,6k,12k,14k,16k = 4.8,11.2,5.6,-3.2,-2.4,1.6,4.8,9.6,12.8,14.4)
            // → log-f interpolated to our ISO bands → subtract mean → clamp ±3 dB.
            return [0.0, 0.3, 3.0, 2.8, -3.0, -3.0, -3.0, -1.9, 2.0, 3.0]
        case .other:
            return [Float](repeating: 0, count: EQPreset.bandFrequencies.count)
        }
    }

    // MARK: Detection

    static func detect(deviceID: AudioObjectID, uid: String, name: String) -> OutputDeviceProfile {
        if uid == "BuiltInSpeakerDevice" {
            // Apple Silicon: speaker and 3.5 mm jack share one device id —
            // kAudioDevicePropertyDataSource tells them apart ('ispk' vs 'hdpn').
            let source = dataSource(deviceID)
            if source != 0 {
                switch fourCC(source) {
                case "hdpn": return .headphone
                case "ispk": return .builtinSpeaker
                default: break
                }
            }
            return name.contains("扬声器") || name.lowercased().contains("speaker") ? .builtinSpeaker : .other
        }
        if transportType(deviceID) == kAudioDeviceTransportTypeBluetooth { return .headphone }
        return .other
    }

    private static func dataSource(_ deviceID: AudioObjectID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        return status == noErr ? value : 0
    }

    private static func transportType(_ deviceID: AudioObjectID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        return status == noErr ? value : 0
    }

    /// FourCC UInt32 → 4-char string (e.g. 0x6973706B → "ispk").
    static func fourCC(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff), UInt8(value & 0xff),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }
}
