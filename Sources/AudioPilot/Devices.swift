import CoreAudio

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32
    let isInput: Bool

    var isMonitor: Bool { transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI }
    /// Kopfhörer = privat (Schutz pausiert nur, kein Stumm/Deckel). Nur wenn sicher (Wunsch 2026-12-06): AirPods/Beats per
    /// Bluetooth oder Name sagt klar „Kopfhörer/Headset/Buds“. Sonst (z. B. Bluetooth-Lautsprecher) = Lautsprecher → stumm + 30 %.
    var isHeadphones: Bool {
        guard !isInput else { return false }
        let n = name.lowercased()
        let bt = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        if n.contains("airpods") || n.contains("beats") { return bt }
        guard bt || transport == kAudioDeviceTransportTypeBuiltIn || transport == kAudioDeviceTransportTypeUSB else { return false }
        return Self.headphoneWords.contains { n.contains($0) }
    }
    /// AirPods/Beats per Bluetooth: macOS verteilt sie selbst zwischen iPhone und Mac (automatisches Umschalten).
    /// Sie automatisch als Ausgabe zu wählen, holt sie vom iPhone weg – das soll nur auf Klick passieren.
    var isAppleBluetooth: Bool {
        let n = name.lowercased()
        let bt = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        return !isInput && bt && (n.contains("airpods") || n.contains("beats"))
    }
    private static let headphoneWords = ["kopfhörer", "headphone", "headset", "earbuds", "buds", "wh-1000", "wf-1000", "quietcomfort"]

    /// Alle Symbole, die `symbol` liefern kann (Whitelist für gespeicherte Geräte).
    static let symbols: Set<String> = ["airpodsmax", "airpodspro", "airpods", "laptopcomputer", "mic.fill", "headphones",
                                       "display", "airplayaudio", "cable.connector", "waveform", "speaker.wave.2.fill"]

    var symbol: String {
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpodspro" }
        if n.contains("airpods") { return "airpods" }
        if isInput {
            return transport == kAudioDeviceTransportTypeBuiltIn ? "laptopcomputer" : "mic.fill"
        }
        if isHeadphones { return "headphones" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "speaker.wave.2.fill"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI: return "display"
        case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
        case kAudioDeviceTransportTypeUSB: return "cable.connector"
        case kAudioDeviceTransportTypeVirtual: return "waveform"
        default: return "speaker.wave.2.fill"
        }
    }
}

enum Devices {
    private static func list(scope: AudioObjectPropertyScope) -> [AudioDevice] {
        CA.array(CA.system, kAudioHardwarePropertyDevices, initial: AudioDeviceID(0)).compactMap { id in
            guard !CA.array(id, kAudioDevicePropertyStreams, scope, initial: AudioStreamID(0)).isEmpty,
                  let uid = CA.string(id, kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix(AppTap.uidPrefix) else { return nil }   // eigene private Aggregates ausblenden
            let name = CA.string(id, kAudioObjectPropertyName) ?? uid
            let transport = CA.get(id, kAudioDevicePropertyTransportType, initial: UInt32(0)) ?? 0
            return AudioDevice(id: id, uid: uid, name: name, transport: transport, isInput: scope == CA.input)
        }
    }

    static func outputs() -> [AudioDevice] { list(scope: CA.output) }
    static func inputs() -> [AudioDevice] { list(scope: CA.input) }

    static var defaultOutput: AudioDeviceID {
        CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(0)) ?? 0
    }

    static var defaultInput: AudioDeviceID {
        CA.get(CA.system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioDeviceID(0)) ?? 0
    }

    /// Setzt Ausgabe + Systemtöne auf das Gerät (offizielle HAL-Properties).
    static func setDefaultOutput(_ id: AudioDeviceID) {
        CA.set(CA.system, kAudioHardwarePropertyDefaultOutputDevice, CA.global, CA.main, id)
        CA.set(CA.system, kAudioHardwarePropertyDefaultSystemOutputDevice, CA.global, CA.main, id)
    }

    static func setDefaultInput(_ id: AudioDeviceID) {
        CA.set(CA.system, kAudioHardwarePropertyDefaultInputDevice, CA.global, CA.main, id)
    }

    static func isAlive(_ id: AudioDeviceID) -> Bool {
        (CA.get(id, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) ?? 0) != 0
    }

    /// Elemente, über die das Gerät Hardware-Lautstärke anbietet (Master oder Kanal 1/2). Leer = keine.
    private static func volumeElements(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> [AudioObjectPropertyElement] {
        if CA.settable(id, kAudioDevicePropertyVolumeScalar, scope, CA.main) { return [CA.main] }
        return [1, 2].filter { CA.settable(id, kAudioDevicePropertyVolumeScalar, scope, $0) }
    }

    static func volume(_ id: AudioDeviceID, input: Bool = false) -> Float? {
        let scope = input ? CA.input : CA.output
        let els = volumeElements(id, scope)
        guard !els.isEmpty else { return nil }
        // Treiberwerte nicht blind glauben: NaN/Inf würde später beim Anzeigen (Int(...)) abstürzen.
        let vals = els.compactMap { CA.get(id, kAudioDevicePropertyVolumeScalar, scope, $0, initial: Float32(0)) }
            .filter(\.isFinite).map { min(max($0, 0), 1) }
        return vals.isEmpty ? nil : vals.reduce(0, +) / Float(vals.count)
    }

    /// `syncMute: false` = nur Lautstärke (30-%-Deckel darf einen Schutz-Stumm nicht aufheben, Security-Audit 2026-12).
    static func setVolume(_ id: AudioDeviceID, _ v: Float, input: Bool = false, syncMute: Bool = true) {
        let scope = input ? CA.input : CA.output
        let v = min(max(v, 0), 1)
        for el in volumeElements(id, scope) { CA.set(id, kAudioDevicePropertyVolumeScalar, scope, el, Float32(v)) }
        if syncMute, CA.settable(id, kAudioDevicePropertyMute, scope) {
            CA.set(id, kAudioDevicePropertyMute, scope, CA.main, UInt32(v == 0 ? 1 : 0))
        }
    }

    static func canMute(_ id: AudioDeviceID) -> Bool { CA.settable(id, kAudioDevicePropertyMute, CA.output) }

    static func setMute(_ id: AudioDeviceID, _ on: Bool) {
        CA.set(id, kAudioDevicePropertyMute, CA.output, CA.main, UInt32(on ? 1 : 0))
    }

    static func isMuted(_ id: AudioDeviceID) -> Bool {
        (CA.get(id, kAudioDevicePropertyMute, CA.output, initial: UInt32(0)) ?? 0) != 0
    }

    static func nominalRate(_ id: AudioDeviceID) -> Double {
        // Treiberwert prüfen: NaN/Inf/Unsinn → 48 kHz (sonst Filter/Limiter mit kaputter Abtastrate).
        let r = CA.get(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(48000)) ?? 48000
        return r.isFinite && (8000...768_000).contains(r) ? r : 48000
    }
}

/// Ein Prozess, den CoreAudio kennt (macOS 14.2+ Process-Objekte).
struct AudioProc {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let isOutput: Bool
    let isInput: Bool

    static func all() -> [AudioProc] {
        CA.array(CA.system, kAudioHardwarePropertyProcessObjectList, initial: AudioObjectID(0)).compactMap { obj in
            guard let pid = CA.get(obj, kAudioProcessPropertyPID, initial: pid_t(0)), pid > 0 else { return nil }
            return AudioProc(
                objectID: obj, pid: pid,
                bundleID: CA.string(obj, kAudioProcessPropertyBundleID) ?? "",
                isOutput: (CA.get(obj, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) ?? 0) != 0,
                isInput: (CA.get(obj, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) ?? 0) != 0)
        }
    }
}
