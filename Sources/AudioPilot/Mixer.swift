import AppKit
import AVFoundation
import CoreBluetooth
import CoreAudio
import os

private let log = Logger(subsystem: "com.gabrielsuntinger.SoundController", category: "mixer")

struct AudioApp: Identifiable {
    let id: String          // Bundle-ID der (Eltern-)App
    let name: String
    let icon: NSImage?
    let processIDs: [AudioObjectID]
    let isPlaying: Bool
    let usesMic: Bool
}

/// Schutz nach automatischem Ausgabewechsel: Ton aus bzw. pausiert, bis man „Ton an“ drückt.
enum SwitchGuard: Equatable {
    case muted(AudioDeviceID)      // Hardware-Stumm am neuen Gerät
    case soft(paused: [String])    // alle Apps per Umleitung auf 0, Spotify/Musik zusätzlich pausiert

    var paused: [String] { if case .soft(let p) = self { return p }; return [] }
}

/// Pegelanzeigen getrennt vom Rest, damit 12×/s nur die Meter neu zeichnen.
@MainActor
final class Meters: ObservableObject {
    @Published var levels: [String: Float] = [:]
    @Published var reductions: [String: Float] = [:]   // Kompressor-Absenkung in dB
}

@MainActor
final class Mixer: ObservableObject {
    @Published private(set) var outputs: [AudioDevice] = []
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var defaultOutput: AudioDeviceID = 0
    @Published private(set) var defaultInput: AudioDeviceID = 0
    @Published private(set) var volumes: [AudioDeviceID: Float] = [:]       // nur Geräte mit Hardware-Regler
    @Published private(set) var inputVolumes: [AudioDeviceID: Float] = [:]
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var callActive = false
    @Published private(set) var lastError: String?
    @Published private(set) var conflictApp: String?
    @Published private(set) var healing = false
    @Published private(set) var switchGuard: SwitchGuard?
    @Published private(set) var outputMuted = false      // Standard-Ausgabe stumm oder auf 0 (Menüleisten-Symbol, Issue #4)
    @Published private(set) var bluetooth: [BTDevice] = []
    @Published private(set) var connecting: String?
    @Published private(set) var customIcon: NSImage?
    @Published private(set) var micMode = AVCaptureDevice.activeMicrophoneMode   // nur lesen, Apple verwaltet ihn
    @Published var settings = Settings.load() {
        didSet {
            guard settings != oldValue else { return }
            // Kleinerer Max-Boost gilt sofort auch für schon gespeicherte App-Lautstärken.
            if settings.maxBoost < oldValue.maxBoost {
                let mb = settings.maxBoost
                settings.apps = settings.apps.mapValues { var a = $0; a.volume = min(a.volume, mb); return a }
            }
            settings.save()
            if settings.iconTemplate != oldValue.iconTemplate { reloadIcon() }
            apply()
        }
    }
    let meters = Meters()
    var compressorWindows = 0                    // offene Kompressor-Fenster (dann laufen die Meter weiter)
    var menuVisible = false {
        didSet {
            guard menuVisible != oldValue else { return }
            if menuVisible { refreshBluetooth(); updateMeterTaps() } else { stopMeterTaps() }
        }
    }
    /// Spielende Apps, lauteste zuerst (für „Top 3“ im Menü). Nur bei offenem Menü aktualisiert.
    @Published private(set) var ranking: [String] = []
    private var meterTaps: [String: AppTap] = [:]       // nur messen, Original bleibt hörbar
    private var meterPending: Set<String> = []
    private var meterFailed: Set<String> = []
    private var loudness: [String: Float] = [:]         // langsam geglätteter Pegel

    private var taps: [String: AppTap] = [:]
    private var failed: [String: Date] = [:]             // nicht im Sekundentakt erneut versuchen
    private var stalls: [String: (count: Int, seen: Int)] = [:]
    private var restarts: [String: Int] = [:]            // Watchdog-Neustarts in Folge → immer längere Pause
    private var seen: Set<String> = []
    private var knownDevices: Set<AudioDeviceID> = []
    private var handledOutput: AudioDeviceID = 0         // zuletzt behandelte Standard-Ausgabe (refreshDevices allein reicht nicht)
    private var handledWasHeadphones = false
    private var knownUIDs: Set<String> = []              // anwesende Ausgaben (per UID – IDs ändern sich z. B. bei AirPods)
    private var goneAt: [String: Date] = [:]             // wann eine Ausgabe verschwunden ist (kurzes Flackern ≠ neues Gerät)
    private var listened: Set<AudioDeviceID> = []        // Geräte mit Stumm-/Lautstärke-Listener
    private var quietUntil = Date().addingTimeInterval(3)  // kein Pausieren/Popup direkt nach Start
    private var manualUntil = Date.distantPast              // Wechsel per Klick im Menü → kein Schutz nötig
    private var guardQuietUntil = Date.distantPast           // Lautstärke-Events bis dahin ignorieren (eigene/macOS-Änderungen)
    private var guardBaseVolume: Float?                      // Lautstärke beim Schutz-Start; nur eine echte Änderung hebt ihn auf
    private var guardToken = 0
    private var guardMuted: AudioDeviceID?                   // weicher Schutz: zusätzlich Hardware-Stumm an diesem Gerät                               // Popup-Knopf gehört zu genau einem Schutz (alter Knopf = wirkungslos)
    private var lastPlayed: [String: Date] = [:]           // Spotify/Musik: zuletzt spielend gesehen (nur diese 2 IDs)
    private var settleUntil = Date.distantPast             // Kopfhörer starten gerade → noch keine Taps bauen (Issue #2)
    private var wantBluetooth: String?                      // gerade verbundene Kopfhörer → sofort dorthin wechseln
    private var timer: Timer?
    private var meterTimer: Timer?

    private static let conflicting = ["com.finetuneapp.FineTune": "FineTune", "com.rogueamoeba.soundsource": "SoundSource",
                                      "com.bitgapp.eqMac": "eqMac", "com.kazakov.BackgroundMusic": "Background Music"]

    init() {
        customIcon = IconStore.load(template: settings.iconTemplate)
        refreshDevices()
        knownDevices = Set(outputs.map(\.id))
        handledOutput = defaultOutput
        handledWasHeadphones = currentOutput?.isHeadphones ?? false
        knownUIDs = Set(outputs.map(\.uid))
        CA.listen(CA.system, kAudioHardwarePropertyDevices) { [weak self] in self?.devicesChanged() }
        CA.listen(CA.system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.defaultChanged() }
        CA.listen(CA.system, kAudioHardwarePropertyDefaultInputDevice) { [weak self] in self?.refreshDevices() }
        // coreaudiod neu gestartet (z. B. nach `killall coreaudiod`) → alle Umleitungen sind tot.
        CA.listen(CA.system, kAudioHardwarePropertyServiceRestarted) { [weak self] in
            log.info("coreaudiod neu gestartet → neu aufbauen")
            self?.refreshDevices()
            self?.rebuildAll(after: 1.5)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.quietUntil = Date().addingTimeInterval(4)
                self?.refreshDevices()
                self?.rebuildAll(after: 2)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeters() }
        }
        tick()
    }

    var currentOutput: AudioDevice? { outputs.first { $0.id == defaultOutput } }
    var currentVolume: Float { volumes[defaultOutput] ?? settings.softMaster }

    // MARK: Geräte

    func selectOutput(_ id: AudioDeviceID) {
        manualUntil = Date().addingTimeInterval(2)
        // Erst unsere Umleitungen (auch Mess-Taps bei offenem Menü) am alten Gerät abbauen, dann wechseln.
        // Sonst meldet ihr Stopp macOS „App will die AirPods“ (audioaccessoryd: Routing request Hijack) und
        // macOS schaltet sofort zurück auf die AirPods – Klick auf „Mac“ musste man 3× machen (Log 2026-11-19 19:58).
        settleUntil = Date().addingTimeInterval(0.6)   // in der Lücke nichts neu bauen
        teardownAll()
        tapQueue.async {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { Devices.setDefaultOutput(id) }
        }
    }

    /// Ausgaben in der Reihenfolge der Prioritätsliste (Unbekannte hinten).
    var sortedOutputs: [AudioDevice] {
        let rank = Dictionary(settings.priority.enumerated().map { ($1.uid, $0) }, uniquingKeysWith: { a, _ in a })
        return outputs.enumerated().sorted { (rank[$0.element.uid] ?? 1000 + $0.offset) < (rank[$1.element.uid] ?? 1000 + $1.offset) }.map(\.element)
    }

    /// Wichtigstes Gerät für den automatischen Wechsel. AirPods/Beats nie automatisch wählen (Wunsch 2026-12-24):
    /// das holte sie vom iPhone weg, sobald sie am Mac auftauchten. macOS schaltet sie selbst um, wenn am Mac etwas
    /// spielt, sonst per Klick (Menü/Kontrollzentrum).
    private func bestOutput() -> AudioDevice? {
        for k in settings.priority {
            if let d = outputs.first(where: { $0.uid == k.uid }), !d.isAppleBluetooth { return d }
        }
        return nil
    }

    /// Neue Geräte merken: Kopfhörer vorne (wie macOS), alles andere hinten.
    private func learnDevices() {
        var p = settings.priority
        for d in outputs where !p.contains(where: { $0.uid == d.uid }) {
            let k = KnownDevice(uid: d.uid, name: String(d.name.prefix(120)), symbol: d.symbol)
            if d.isHeadphones { p.insert(k, at: 0) } else { p.append(k) }
        }
        if p.count > 40 { p = Array(p.prefix(40)) }
        if p != settings.priority { settings.priority = p }
    }

    func movePriority(_ uid: String, by delta: Int) {
        guard let i = settings.priority.firstIndex(where: { $0.uid == uid }) else { return }
        let j = min(max(i + delta, 0), settings.priority.count - 1)
        guard i != j else { return }
        settings.priority.swapAt(i, j)
    }

    func forgetDevice(_ uid: String) { settings.priority.removeAll { $0.uid == uid } }

    // MARK: Bluetooth

    /// Bluetooth erst abfragen, wenn erlaubt – sonst würde schon das Öffnen des Menüs die Berechtigungs-Abfrage auslösen.
    var needsBluetoothPermission: Bool { settings.showBluetooth && CBManager.authorization == .notDetermined }

    /// Nur auf Klick: löst einmalig die macOS-Abfrage „Bluetooth“ aus.
    func enableBluetooth() {
        _ = Bluetooth.shared.pairedAudio()
        objectWillChange.send()
        refreshBluetooth()
    }

    func refreshBluetooth() {
        guard settings.showBluetooth, CBManager.authorization == .allowedAlways else { bluetooth = []; return }
        // Nicht nach „verbunden“ filtern: AirPods am iPhone gelten für den Mac oft weiter als verbunden
        // (Verbindung für den automatischen Wechsel bleibt) – entscheidend ist, ob es hier eine Ausgabe gibt (Issue #2).
        let list = Bluetooth.shared.pairedAudio().filter { bt in
            !outputs.contains { $0.uid.uppercased().hasPrefix(bt.id.uppercased()) }
        }
        if list != bluetooth { bluetooth = list }
    }

    func connectBluetooth(_ dev: BTDevice) {
        guard connecting == nil else { return }
        connecting = dev.id
        wantBluetooth = dev.id
        log.notice("Bluetooth verbinden (schon verbunden: \(dev.connected ? "ja" : "nein", privacy: .public))")
        Bluetooth.shared.connect(dev.id) { [weak self] ok in
            guard let self else { return }
            self.connecting = nil
            if !ok { self.wantBluetooth = nil; self.lastError = "„\(dev.name)“ konnte nicht verbunden werden. Ist das Case offen?" }
            self.refreshBluetooth()
            // Verbunden, aber keine Ausgabe am Mac → spielt weiter am iPhone. Nicht still scheitern.
            guard ok else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.wantBluetooth == dev.id else { return }
                self.wantBluetooth = nil
                log.notice("Bluetooth verbunden, aber keine Ausgabe am Mac")
                self.lastError = "„\(dev.name)“ ist verbunden, spielt aber noch woanders. Im Kontrollzentrum → Ton auswählen."
            }
        }
    }

    // MARK: Menüleisten-Symbol

    @discardableResult
    func setCustomIcon(_ url: URL) -> Bool {
        guard IconStore.importIcon(from: url) else { return false }
        reloadIcon()
        if customIcon != nil { settings.menuIcon = Settings.customIcon }
        return customIcon != nil
    }

    func removeCustomIcon() {
        IconStore.remove()
        customIcon = nil
        if settings.menuIcon == Settings.customIcon { settings.menuIcon = Settings.icons[0] }
    }

    private func reloadIcon() { customIcon = IconStore.load(template: settings.iconTemplate) }
    func selectInput(_ id: AudioDeviceID) { Devices.setDefaultInput(id) }

    func setVolume(device id: AudioDeviceID, _ v: Float, syncMute: Bool = true) {
        if volumes[id] != nil {
            Devices.setVolume(id, v, syncMute: syncMute)
            volumes[id] = v
        } else if id == defaultOutput {
            settings.softMaster = v
        }
    }

    /// Kopfhörer → Lautsprecher: macOS stellt die alte (oft hohe) Lautsprecher-Lautstärke wieder her – auf max. 30 % deckeln.
    /// Nach 0,5 s noch einmal, falls macOS den Wert erst nach dem Wechsel setzt.
    private func capVolume(_ id: AudioDeviceID, again: Bool = true) {
        let limit: Float = 0.3
        guardQuietUntil = max(guardQuietUntil, Date().addingTimeInterval(1))   // eigene Änderung ≠ Lautstärke-Taste
        if let v = Devices.volume(id), v > limit { setVolume(device: id, limit, syncMute: false) }
        else if Devices.volume(id) == nil, settings.softMaster > limit { settings.softMaster = limit }
        guard again else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.defaultOutput == id else { return }
            self.capVolume(id, again: false)
        }
    }

    func setInputVolume(_ id: AudioDeviceID, _ v: Float) {
        Devices.setVolume(id, v, input: true)
        inputVolumes[id] = v
    }

    private func refreshDevices() {
        outputs = Devices.outputs()
        inputs = Devices.inputs()
        defaultOutput = Devices.defaultOutput
        defaultInput = Devices.defaultInput
        if defaultOutput != 0, listened.insert(defaultOutput).inserted {
            // Stumm/Lautstärke per Tastatur oder Kontrollzentrum sofort im Symbol zeigen (nicht erst beim nächsten Tick).
            let id = defaultOutput
            CA.listen(id, kAudioDevicePropertyMute, CA.output) { [weak self] in self?.refreshVolumes() }
            CA.listen(id, kAudioDevicePropertyVolumeScalar, CA.output) { [weak self] in self?.outputVolumeChanged(id) }
        }
        refreshVolumes()
        learnDevices()
    }

    /// Lautstärke-Tasten (oder Regler) während „Pausiert/Ton aus“ = man will hören → Schutz aufheben und weiterspielen.
    /// Offizieller Weg ohne Bedienungshilfen-Recht: nur die Lautstärke-Änderung am Gerät beobachten.
    /// Eigene Änderungen (30-%-Deckel) und das Wiederherstellen der Geräte-Lautstärke durch macOS direkt nach dem Wechsel zählen nicht.
    private func outputVolumeChanged(_ id: AudioDeviceID) {
        refreshVolumes()
        guard id == defaultOutput, switchGuard != nil else { return }
        let v = Devices.volume(id)
        // Eigene Änderungen (Deckel) und das Wiederherstellen durch macOS gleich nach dem Wechsel = neuer Ausgangswert.
        if Date() <= guardQuietUntil || guardBaseVolume == nil { guardBaseVolume = v; return }
        // Nur eine echte Änderung zählt – manche Treiber melden „geändert“ ohne neuen Wert (Security-Audit 2026-12).
        guard let v, let base = guardBaseVolume, abs(v - base) > 0.004 else { return }
        log.notice("Lautstärke geändert → Schutz aufgehoben")
        releaseGuard()
    }

    private func refreshVolumes() {
        var v: [AudioDeviceID: Float] = [:]
        for d in outputs { v[d.id] = Devices.volume(d.id) }
        if v != volumes { volumes = v }
        var iv: [AudioDeviceID: Float] = [:]
        for d in inputs { iv[d.id] = Devices.volume(d.id, input: true) }
        if iv != inputVolumes { inputVolumes = iv }
        let m = Devices.isMuted(defaultOutput) || currentVolume <= 0.001
        if m != outputMuted { outputMuted = m }
    }

    private func devicesChanged() {
        let before = knownDevices
        let oldDefaultUID = currentOutput?.uid
        refreshDevices()
        knownDevices = Set(outputs.map(\.id))
        let beforeUIDs = knownUIDs
        knownUIDs = Set(outputs.map(\.uid))
        for u in beforeUIDs.subtracting(knownUIDs) { goneAt[u] = Date() }
        goneAt = goneAt.filter { Date().timeIntervalSince($0.value) < 60 }   // nur die letzten 15 s zählen – nicht ewig sammeln
        // Wirklich neu = vorher nicht da und nicht nur kurz weg gewesen (AirPods wechseln beim Umschalten oft die ID).
        let fresh = outputs.filter { !beforeUIDs.contains($0.uid) && Date().timeIntervalSince(goneAt[$0.uid] ?? .distantPast) > 15 }
        let defaultGone = oldDefaultUID.map { !knownUIDs.contains($0) } ?? false
        // Das Geräte-Event kommt oft vor dem Standard-Ausgabe-Event – Wechsel trotzdem behandeln.
        if defaultOutput != handledOutput { defaultChanged() }
        // Unsere eigenen Aggregates lösen das Event auch aus – nur echte Änderungen zählen (sonst Endlosschleife).
        guard knownDevices != before else { return }
        // Frische Aggregate-Devices bauen: alte zeigen nach Ab-/Anstecken (Hub, Monitor) oft ins Leere.
        rebuildAll(after: 0.5)
        if menuVisible { refreshBluetooth() }

        guard Date() > quietUntil else { return }
        let added = fresh
        // macOS wechselt bei AirPods oft selbst – kurz warten, dann passend reagieren.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            // Gerade per Klick verbundene Kopfhörer → dorthin.
            if let want = self.wantBluetooth?.uppercased(),
               let d = self.outputs.first(where: { $0.uid.uppercased().hasPrefix(want) }) {
                self.wantBluetooth = nil
                self.selectOutput(d.id)
            } else if self.settings.autoSwitch, let best = self.bestOutput(), best.id != Devices.defaultOutput,
                      defaultGone || added.contains(where: { $0.uid == best.uid }) {
                // Nur wenn das gewählte Gerät weg ist oder das wichtigste neu dazukommt – sonst bleibt die eigene Wahl
                // (vorher: jedes Geräte-Flackern → zurück zu den AirPods, Issue #2).
                Devices.setDefaultOutput(best.id)   // automatisch → Schutz greift in defaultChanged
                // Sofort behandeln: ein gleich folgendes „Anstoßen“ (Monitor) setzt quietUntil und würde den Schutz sonst
                // überspringen (Security-Audit 2026-12).
                self.defaultChanged()
            }
            for dev in added where self.outputs.contains(where: { $0.uid == dev.uid }) {
                let active = Devices.defaultOutput == dev.id
                // Monitor über Hub/DisplayPort: oft „ausgewählt, aber stumm“ → einmal anstoßen.
                // Nicht während eines Schutzes: das Anstoßen spielt sonst kurz ungeschützt auf einem anderen Gerät (Security-Audit 2026-12).
                if active && dev.isMonitor && self.settings.autoHeal && self.switchGuard == nil { self.nudge() }
                guard self.settings.notchPopup, self.switchGuard == nil else { continue }
                if active {
                    NotchPopup.shared.show(symbol: dev.symbol, title: dev.name, subtitle: "Verbunden")
                } else {
                    NotchPopup.shared.show(symbol: dev.symbol, title: dev.name, subtitle: "Verbunden",
                                           action: ("Hier abspielen", { [weak self] in self?.selectOutput(dev.id) }))
                }
            }
        }
    }

    private func defaultChanged() {
        refreshDevices()
        guard defaultOutput != handledOutput else { return }
        handledOutput = defaultOutput
        // Wechsel zwischen Kopfhörern und Lautsprechern schützt immer, auch per Klick (Issue #2):
        // Richtung Lautsprecher würde es laut losgehen, Richtung AirPods soll die Musik anhalten.
        let isHead = currentOutput?.isHeadphones ?? false
        let crossing = handledWasHeadphones != isHead
        let toSpeakers = handledWasHeadphones && !isHead
        handledWasHeadphones = isHead
        let manual = Date() <= manualUntil
        let automatic = Date() > quietUntil && (!manual || crossing)
        log.notice("Ausgabe → \(self.currentOutput?.name ?? "?", privacy: .private) [\(isHead ? "Kopfhörer" : "Lautsprecher", privacy: .public)] (\(manual ? "Klick" : "von selbst", privacy: .public)\(crossing ? ", Kopfhörer-Wechsel" : "", privacy: .public)) → Schutz: \(automatic ? "ja" : "nein", privacy: .public)")
        // Beim „Anstoßen“ (kurz weg und zurück) bleibt der Schutz stehen; sonst Stumm aufheben und Popup weg (Security-Audit 2026-12).
        if !healing, case .muted(let id) = switchGuard, id != defaultOutput { Devices.setMute(id, false); switchGuard = nil; NotchPopup.shared.hide() }
        if !healing, let m = guardMuted, m != defaultOutput { Devices.setMute(m, false); guardMuted = nil }   // altes Gerät nicht stumm lassen
        // Taps direkt beim Start der AirPods lassen Spotifys Ton-Start dort ~14 s hängen (Log: StartIOThread 0x3C) →
        // erst bauen, wenn das Gerät läuft. Solange spielen andere Apps unbearbeitet (Kopfhörer, also privat).
        if isHead { settleUntil = Date().addingTimeInterval(2) }
        if automatic { protectAfterSwitch() }
        if toSpeakers { capVolume(defaultOutput) }
        rebuildAll(after: 0.3)
    }

    /// Ausgabe hat von selbst gewechselt (Kopfhörer weg, Gerät neu …): damit in der Öffentlichkeit
    /// nichts laut losgeht, Ton aus bzw. Musik pausieren – mit Popup „Ton an“ / „Weiterspielen“.
    private func protectAfterSwitch() {
        guard settings.switchAction != .nothing, let dev = currentOutput,
              !dev.isHeadphones || settings.pauseOnHeadphones else { return }
        // Schon pausierte Player nicht vergessen (Weiterspielen) – auch die, die macOS selbst angehalten hat, als die
        // Kopfhörer kurz davor weggingen (AirPods → iPhone → zurück: sonst kein „Weiterspielen“, Issue #2).
        let playing = Set(apps.filter(\.isPlaying).map(\.id))
        let recent = lastPlayed.filter { Date().timeIntervalSince($0.value) < 8 && !playing.contains($0.key) }.keys
        var carried = switchGuard?.paused ?? []
        for id in recent.sorted() where !carried.contains(id) { carried.append(id) }
        guard !carried.isEmpty || apps.contains(where: \.isPlaying) else { log.notice("Schutz: nichts spielt"); return }
        releaseGuard(resume: false)
        log.notice("Ausgabewechsel → Schutz aktiv")
        // macOS stellt die Geräte-Lautstärke wieder her; AirPods gleichen sie beim Verbinden oft noch 1–2 s lang ab.
        guardQuietUntil = max(guardQuietUntil, Date().addingTimeInterval(dev.isHeadphones ? 3 : 1.5))
        guardBaseVolume = Devices.volume(dev.id)
        guardToken &+= 1
        if carried.isEmpty && settings.switchAction == .mute && !dev.isHeadphones && Devices.canMute(dev.id) {
            Devices.setMute(dev.id, true)
            switchGuard = .muted(dev.id)
            apply()
            showGuardPopup(dev)
            return
        }
        // Kopfhörer, Gerät ohne Stumm-Schalter oder „Musik pausieren“: alles per Umleitung stumm (sofort) und
        // Player anhalten. AppleScript im Hintergrund – hängt Spotify, friert sonst die Menüleiste ein (Security-Audit).
        switchGuard = .soft(paused: carried)
        // Zusätzlich Hardware-Stumm, wo möglich (Wunsch 2026-12-06): still, auch wenn Umleitungen fehlen
        // (z. B. „Systemaudio-Aufnahme“ nach Neubau noch nicht bestätigt) oder gerade neu gebaut werden.
        if !dev.isHeadphones, Devices.canMute(dev.id), !Devices.isMuted(dev.id) {
            Devices.setMute(dev.id, true)
            // Nur merken, wenn es wirklich stumm ist – sonst hielte der Sekunden-Tick es für „selbst entstummt“.
            if Devices.isMuted(dev.id) { guardMuted = dev.id }
        }
        apply()
        let token = guardToken
        MediaControl.pauseAll { [weak self] ids in
            guard let self else { return }
            switch self.switchGuard {
            case .soft(let p):
                var all = p
                for id in ids where !all.contains(id) { all.append(id) }
                self.switchGuard = .soft(paused: all)
                if self.guardToken == token { self.showGuardPopup(dev) }   // später Rückruf eines älteren Schutzes: nur merken
            case nil:
                MediaControl.resume(ids)   // schon „Weiterspielen“ geklickt, während pausiert wurde
            case .muted:
                break
            }
        }
    }

    private func showGuardPopup(_ dev: AudioDevice) {
        let paused = !(switchGuard?.paused.isEmpty ?? true)
        let (title, button) = paused ? ("Pausiert", "Weiterspielen") : ("Ton aus", "Ton an")
        NotchPopup.shared.show(symbol: dev.isHeadphones ? dev.symbol : "speaker.slash.fill", title: title, subtitle: "Ausgabe gewechselt zu \(dev.name)",
                               action: (button, { [weak self, token = guardToken] in
                                   guard let self, self.guardToken == token else { return }   // Knopf eines alten Schutzes
                                   self.releaseGuard()
                               }), duration: .infinity)
    }

    /// „Ton an“: Stumm aufheben und ggf. pausierte Player weiterspielen lassen.
    func releaseGuard(resume: Bool = true) {
        guard let g = switchGuard else { return }
        log.notice("Schutz aufgehoben (\(resume ? "Weiterspielen/Ton an" : "neuer Schutz", privacy: .public))")
        switchGuard = nil
        guardBaseVolume = nil
        NotchPopup.shared.hide()
        if case .muted(let id) = g { Devices.setMute(id, false) }
        if let m = guardMuted { Devices.setMute(m, false); guardMuted = nil }
        apply()   // Schutz-Taps abbauen (läuft auf tapQueue)
        // Erst weiterspielen, wenn die Taps wirklich weg sind: Startet Spotify, während coreaudiod unser Aggregate
        // am selben Gerät abbaut, hängt der Start bei AirPods bis ~5 s (Issue #2, Log: StartIOThread Error 0x3C).
        if resume, case .soft(let p) = g, !p.isEmpty {
            tapQueue.async { MediaControl.resume(p) }
        }
    }

    /// Ausgabe kurz auf ein anderes Gerät und zurück – derselbe Effekt wie „Monitor neu einstecken“.
    private func nudge() {
        let current = Devices.defaultOutput
        guard let other = outputs.first(where: { $0.id != current && !$0.isMonitor }) ?? outputs.first(where: { $0.id != current }) else { return }
        log.info("Ausgabe anstoßen")
        quietUntil = Date().addingTimeInterval(3)
        healing = true
        Devices.setDefaultOutput(other.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            Devices.setDefaultOutput(current)
            self?.refreshDevices()
            self?.rebuildAll(after: 0.3)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.healing = false }
        }
    }

    /// Manuell: alles neu (Umleitungen + Ausgabe anstoßen).
    func repair() {
        teardownAll()
        failed.removeAll()
        restarts.removeAll()
        lastError = nil
        refreshDevices()
        if outputs.count > 1 && switchGuard == nil { nudge() } else { rebuildAll(after: 0.3) }
    }

    // MARK: Apps

    private func tick() {
        refreshVolumes()
        let mode = AVCaptureDevice.activeMicrophoneMode
        if mode != micMode { micMode = mode }
        // Selbst entstummt (Tastatur, Kontrollzentrum) → Schutz ist erledigt.
        if case .muted(let id) = switchGuard, !Devices.isMuted(id) { switchGuard = nil; NotchPopup.shared.hide() }
        // Weicher Schutz: selbst entstummt (Stumm-Taste, Regler) = man will hören → wie „Weiterspielen“.
        if let m = guardMuted, !Devices.isMuted(m) {
            guardMuted = nil
            if switchGuard != nil { log.notice("Selbst entstummt → Schutz aufgehoben"); releaseGuard() }
        }
        let running = NSWorkspace.shared.runningApplications
        conflictApp = running.compactMap { $0.bundleIdentifier.flatMap { Self.conflicting[$0] } }.first

        let regular = running.filter { $0.activationPolicy == .regular }
        var groups: [String: (name: String, icon: NSImage?, ids: [AudioObjectID], playing: Bool, mic: Bool)] = [:]
        var anyMic = false
        // Nur per PID ausschließen: eine fremde App mit unserer Bundle-ID darf sich nicht vor dem Schutz verstecken.
        for p in AudioProc.all() where p.pid != getpid() {
            guard let app = resolve(p, regular: regular) else { continue }
            // Nur echte Apps (oder der FaceTime-Dienst) zählen als Anruf – nicht Siri-Erkennung o. Ä.
            if p.isInput && (app.isRegular || Self.callServices.contains(p.bundleID)) { anyMic = true }
            var g = groups[app.key] ?? (app.name, app.icon, [], false, false)
            g.ids.append(p.objectID)
            g.playing = g.playing || p.isOutput
            g.mic = g.mic || p.isInput
            groups[app.key] = g
        }
        for (k, g) in groups where g.playing { seen.insert(k) }
        seen.formIntersection(groups.keys)
        // Beendete Apps vergessen (sonst wachsen die Tabellen über Tage).
        loudness = loudness.filter { groups[$0.key] != nil }
        restarts = restarts.filter { groups[$0.key] != nil }

        apps = groups.filter { seen.contains($0.key) }
            .map { AudioApp(id: $0.key, name: $0.value.name, icon: $0.value.icon,
                            processIDs: $0.value.ids.sorted(), isPlaying: $0.value.playing, usesMic: $0.value.mic) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        callActive = anyMic
        for app in apps where app.isPlaying && MediaControl.handles(app.id) { lastPlayed[app.id] = Date() }
        apply()
        watchdog()
        updateMeterTaps()
        updateRanking()
    }

    private static let webKitSuffixes = [" Graphics and Media", " Web Content", " Networking", " Grafik und Medien", " Webinhalte", " Netzwerk"]
    private static let callServices: Set<String> = ["com.apple.avconferenced", "com.apple.FaceTime", "com.apple.TelephonyUtilities"]

    private func resolve(_ p: AudioProc, regular: [NSRunningApplication]) -> (key: String, name: String, icon: NSImage?, isRegular: Bool)? {
        if let a = NSRunningApplication(processIdentifier: p.pid), a.activationPolicy == .regular, let b = a.bundleIdentifier {
            return (b, a.localizedName ?? b, a.icon, true)
        }
        // Helfer-Prozesse (z. B. com.google.Chrome.helper) der Eltern-App zuordnen.
        if !p.bundleID.isEmpty, let a = regular.first(where: { $0.bundleIdentifier.map { p.bundleID.hasPrefix($0 + ".") } ?? false }),
           let b = a.bundleIdentifier {
            return (b, a.localizedName ?? b, a.icon, true)
        }
        // WebKit-Prozesse heißen „<App> Graphics and Media“ / „<App> Web Content“ → zur App mit diesem Namen.
        if p.bundleID.hasPrefix("com.apple.WebKit") {
            let name = NSRunningApplication(processIdentifier: p.pid)?.localizedName ?? ""
            let owner = Self.webKitSuffixes.compactMap { name.hasSuffix($0) ? String(name.dropLast($0.count)) : nil }.first
            if let owner, !owner.isEmpty, let a = regular.first(where: { $0.localizedName == owner }), let b = a.bundleIdentifier {
                return (b, a.localizedName ?? b, a.icon, true)
            }
            if let a = regular.first(where: { $0.bundleIdentifier == "com.apple.Safari" }) {
                return ("com.apple.Safari", a.localizedName ?? "Safari", a.icon, true)
            }
        }
        let a = NSRunningApplication(processIdentifier: p.pid)
        let key = p.bundleID.isEmpty ? "pid.\(p.pid)" : p.bundleID
        return (key, a?.localizedName ?? (p.bundleID.isEmpty ? "PID \(p.pid)" : p.bundleID), a?.icon, false)
    }

    func setting(_ app: AudioApp) -> AppSetting { setting(app.id) }
    func setting(_ id: String) -> AppSetting { settings.apps[id] ?? AppSetting() }

    func update(_ app: AudioApp, _ change: (inout AppSetting) -> Void) { update(app.id, change) }

    func update(_ id: String, _ change: (inout AppSetting) -> Void) {
        guard !id.isEmpty, id.count <= 512 else { return }
        var s = setting(id)
        change(&s)
        // Gleiche Grenzen wie `Settings.clamp` beim Laden (auch NaN, EQ, Ausgabe-UID, max. 500 Apps).
        s.volume = !s.volume.isFinite ? 1 : abs(s.volume - 1) < 0.01 ? 1 : min(max(s.volume, 0), settings.maxBoost)
        s.comp.clamp()
        s.eq.bands = (0..<10).map { i in i < s.eq.bands.count && s.eq.bands[i].isFinite ? min(max(s.eq.bands[i], -12), 12) : 0 }
        if let u = s.deviceUID, u.isEmpty || u.count > 512 { s.deviceUID = nil }
        if settings.apps[id] == nil, settings.apps.count >= 500, !s.isDefault { return }
        settings.apps[id] = s.isDefault ? nil : s
    }

    /// Name/Symbol für das Kompressor-Fenster, auch wenn die App gerade keinen Ton spielt.
    func appInfo(_ id: String) -> (name: String, icon: NSImage?) {
        if let a = apps.first(where: { $0.id == id }) { return (a.name, a.icon) }
        if let r = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { return (r.localizedName ?? id, r.icon) }
        return (id, nil)
    }

    func isRouted(_ app: AudioApp) -> Bool { targetDevice(app)?.id != defaultOutput }

    func targetDevice(_ app: AudioApp) -> AudioDevice? {
        if let uid = setting(app).deviceUID, let d = outputs.first(where: { $0.uid == uid }) { return d }
        return currentOutput
    }

    func effectiveGain(_ app: AudioApp) -> Float {
        let s = setting(app)
        if s.muted { return 0 }
        if case .soft = switchGuard, !isRouted(app) { return 0 }
        var g = s.volume
        if volumes[defaultOutput] == nil && !isRouted(app) { g *= settings.softMaster }
        if callActive && settings.callBoostOn && !app.usesMic { g *= settings.callBoost }
        return g
    }

    // MARK: Taps verwalten

    /// Taps werden auf einer eigenen Queue gebaut/abgebaut: Hängt coreaudiod (z. B. nach Hub-Ab-/Anstecken)
    /// oder wartet macOS auf die Berechtigung, friert das Menü nicht ein.
    private let tapQueue = DispatchQueue(label: "AudioPilot.taps", qos: .userInitiated)
    private var pending: [String: Int] = [:]   // App → Generation des laufenden Aufbaus
    private var generation = 0                 // steigt bei teardownAll → veraltete Ergebnisse verwerfen

    private func apply() {
        var wanted = Set<String>()
        for app in apps {
            guard let out = targetDevice(app) else { continue }
            let s = setting(app)
            let gain = effectiveGain(app)
            let needed = gain != 1 || (s.eq.on && !s.eq.isNeutral) || s.comp.on || out.id != defaultOutput
            guard needed else { continue }
            wanted.insert(app.id)
            if let t = taps[app.id], t.outputUID == out.uid, t.processIDs == app.processIDs {
                t.params.update(gain: gain, setting: s)
                continue
            }
            guard pending[app.id] == nil else { continue }
            if let old = taps.removeValue(forKey: app.id) { tapQueue.async { old.stop() } }
            if let f = failed[app.id], Date().timeIntervalSince(f) < 5 { continue }
            if Date() < settleUntil { continue }   // der Sekunden-Tick baut danach
            build(app, output: out, gain: gain, setting: s)
        }
        for (k, t) in taps where !wanted.contains(k) {
            taps[k] = nil
            stalls[k] = nil
            tapQueue.async { t.stop() }
        }
    }

    private func build(_ app: AudioApp, output out: AudioDevice, gain: Float, setting: AppSetting) {
        let gen = generation, id = app.id, name = app.name, pids = app.processIDs, q = tapQueue
        pending[id] = gen
        q.async {
            let result = Result { try AppTap(processIDs: pids, outputUID: out.uid, gain: gain, setting: setting) }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else {
                        if case .success(let t) = result { q.async { t.stop() } }
                        return
                    }
                    self.pending[id] = nil
                    switch result {
                    case .success(let t):
                        self.taps[id] = t
                        self.failed[id] = nil
                        self.lastError = nil
                        log.info("Tap an: \(id, privacy: .public) → \(out.name, privacy: .private)")
                        self.apply()   // inzwischen geänderte Werte übernehmen / Überflüssiges abbauen
                    case .failure(let error):
                        self.failed[id] = Date()
                        log.error("Tap-Fehler \(id, privacy: .public): \(String(describing: error), privacy: .public)")
                        self.lastError = "\(name): \(error). Ggf. „Systemaudio-Aufnahme“ in den Datenschutz-Einstellungen erlauben."
                    }
                }
            }
        }
    }

    /// Selbstheilung: Läuft der Audio-Callback einer Umleitung 3 s nicht mehr, wird sie neu gebaut.
    /// Hängt eine Umleitung (3 s kein Audio-Callback), neu bauen – aber mit wachsender Pause (5 s, 10 s … 5 min).
    /// Sonst entsteht eine Schleife: Neubau alle paar Sekunden schaltet die App jedes Mal kurz stumm → Knacksen (Issue #1).
    private func watchdog() {
        guard settings.autoHeal else { return }
        let playing = Set(apps.filter(\.isPlaying).map(\.id))
        for (id, t) in taps {
            // Spielt die App gerade nichts, läuft der Callback oft gar nicht an – das ist kein Fehler
            // (sonst Neubau-Schleife für ruhige Apps wie PowerChime, Issue #1/#2).
            guard playing.contains(id) else { stalls[id] = nil; continue }
            let c = t.params.callbacks.load(ordering: .relaxed)
            guard let prev = stalls[id], prev.seen == c else {
                if stalls[id] != nil { restarts[id] = nil }   // läuft wieder → Pause zurücksetzen
                stalls[id] = (0, c)
                continue
            }
            let n = prev.count + 1
            stalls[id] = (n, c)
            guard n >= 3 else { continue }
            let r = (restarts[id] ?? 0) + 1
            restarts[id] = r
            let wait = min(5 * pow(2, Double(r - 1)), 300)
            log.error("Tap hängt (\(c == 0 ? "nie gestartet" : "stehen geblieben", privacy: .public)): \(id, privacy: .public) → neu in \(Int(wait)) s")
            taps[id] = nil
            stalls[id] = nil
            failed[id] = Date().addingTimeInterval(wait - 5)   // apply() wartet 5 s nach `failed`
            tapQueue.async { t.stop() }
            if r >= 3 {
                let name = apps.first { $0.id == id }?.name ?? id
                lastError = "Umleitung für \(name) startet nicht. Ggf. „Systemaudio-Aufnahme“ in den Datenschutz-Einstellungen erlauben."
            }
        }
    }

    private func updateMeters() {
        guard menuVisible || compressorWindows > 0 else { return }
        var l: [String: Float] = [:], gr: [String: Float] = [:]
        let all = taps.merging(meterTaps) { full, _ in full }
        for (id, t) in all {
            let old = meters.levels[id] ?? 0
            let v = max(t.params.peak, old * 0.82)
            l[id] = v < 0.001 ? 0 : v
            let r = t.params.reduction
            gr[id] = r.isFinite && r > 0.05 ? min(r, 60) : 0
        }
        for (id, v) in l { loudness[id] = (loudness[id] ?? 0) * 0.95 + v * 0.05 }   // ≈ 2 s Mittel
        if l != meters.levels { meters.levels = l }
        if gr != meters.reductions { meters.reductions = gr }
    }

    // MARK: Was spielt gerade? (Mess-Taps)

    /// Bei offenem Menü bekommt jede spielende App ohne Umleitung einen Mess-Tap (Original bleibt hörbar),
    /// damit man sieht, woher Ton kommt, und die lautesten oben stehen.
    private func updateMeterTaps() {
        guard menuVisible, Date() >= settleUntil, let out = currentOutput else { return }
        let want = Dictionary(apps.filter { $0.isPlaying && taps[$0.id] == nil && !meterFailed.contains($0.id) }
                                .map { ($0.id, $0.processIDs) }, uniquingKeysWith: { a, _ in a })
        for (id, t) in meterTaps where want[id] != t.processIDs || t.outputUID != out.uid {
            meterTaps[id] = nil
            tapQueue.async { t.stop() }
        }
        let gen = generation, q = tapQueue
        for (id, pids) in want where meterTaps[id] == nil && !meterPending.contains(id) {
            meterPending.insert(id)
            q.async {
                let r = Result { try AppTap(processIDs: pids, outputUID: out.uid, gain: 1, setting: AppSetting(), meterOnly: true) }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { if case .success(let t) = r { q.async { t.stop() } }; return }
                        self.meterPending.remove(id)
                        switch r {
                        case .success(let t) where self.generation == gen && self.menuVisible && self.meterTaps[id] == nil:
                            self.meterTaps[id] = t
                        case .success(let t):
                            q.async { t.stop() }
                        case .failure:
                            self.meterFailed.insert(id)   // nicht im Sekundentakt neu versuchen; beim nächsten Öffnen wieder
                        }
                    }
                }
            }
        }
    }

    private func stopMeterTaps() {
        let all = Array(meterTaps.values)
        meterTaps.removeAll()
        meterFailed.removeAll()
        tapQueue.async { all.forEach { $0.stop() } }
    }

    /// Lauteste zuerst, in 6-dB-Stufen – innerhalb einer Stufe bleibt die alte Reihenfolge (kein Hin- und Herspringen).
    private func updateRanking() {
        guard menuVisible else { return }
        let old = Dictionary(ranking.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        func step(_ id: String) -> Int { Int((20 * log10f(max(loudness[id] ?? 0, 1e-5)) / 6).rounded(.down)) }
        let order = apps.filter(\.isPlaying).sorted {
            let a = step($0.id), b = step($1.id)
            return a != b ? a > b : (old[$0.id] ?? .max, $0.name) < (old[$1.id] ?? .max, $1.name)
        }.map(\.id)
        if order != ranking { ranking = order }
    }

    private func teardownAll() {
        generation += 1
        stopMeterTaps()
        pending.removeAll()
        stalls.removeAll()
        let all = Array(taps.values)
        taps.removeAll()
        tapQueue.async { all.forEach { $0.stop() } }
    }

    private func rebuildAll(after delay: Double) {
        teardownAll()
        failed.removeAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.apply() }
    }

    func resetAllApps() { settings.apps.removeAll() }

    func shutdown() {
        teardownAll()
        tapQueue.sync {}   // warten, bis alles abgebaut ist
    }
}
