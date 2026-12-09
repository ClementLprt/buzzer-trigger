import AppKit
import CoreAudio
import AVFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Valeurs qui bougent en continu (vu-mètres, positions) : séparées du show pour que
/// seules les petites vues qui les affichent se redessinent, pas toute la fenêtre.
final class Meters: ObservableObject {
    @Published var positions: [UUID: Double] = [:]    // son → position (s)
    @Published var levels: [UUID: Double] = [:]       // zone → crête (dBFS)
    @Published var buzzerLevel: Double = -120
}

/// Cœur de l'appli : le show (cues, sorties MIDI, zones, sons), l'exécution des cues et la diffusion.
final class ShowController: ObservableObject {
    @Published var show: Show { didSet { changed(from: oldValue) } }
    @Published var devices: [AudioDevice] = []
    @Published var midiDestinations: [MIDIDestination] = []
    @Published var running = false
    @Published var playing: Set<UUID> = []             // sons en cours
    @Published var peaks: [UUID: [Float]] = [:]       // son → forme d'onde
    @Published var ducking = false
    @Published var lastCue: (id: UUID, date: Date)?
    @Published var log: [String] = []

    let sound = SoundEngine()
    let meters = Meters()
    weak var buzzer: BuzzerInput?
    private var uiTimer: Timer?
    private var cache: [UUID: TrackBuffer] = [:]
    private var preloading: Set<UUID> = []
    private let decodeQueue = DispatchQueue(label: "fr.ohmylord.cuestation.decode", qos: .userInitiated)
    private var wantRunning = false            // la diffusion doit tourner (reprise auto si la carte revient)
    private var resumeLoops: [UUID] = []       // boucles à relancer après une reprise
    private var lastCycles: UInt64 = 0
    private var lastCycleChange = Date()
    private var lastRestart = Date.distantPast
    private var lastOverloads = 0
    private var activity: NSObjectProtocol?
    private var saveWork: DispatchWorkItem?
    private var computing: Set<UUID> = []
    private var pending: [DispatchWorkItem] = []

    private static func supportDir(_ name: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent(name, isDirectory: true)
    }

    private static var autoSaveURL: URL {
        let dir = supportDir("Cue Station")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("show.json")
    }

    init() {
        let legacy = ShowController.supportDir("Buzzer Trigger").appendingPathComponent("show.json")
        let data = (try? Data(contentsOf: ShowController.autoSaveURL)) ?? (try? Data(contentsOf: legacy))
        var s = data.flatMap { try? JSONDecoder().decode(Show.self, from: $0) } ?? .starter
        if s.outputs.isEmpty && s.cues.isEmpty {
            let st = Show.starter
            s.outputs = st.outputs
            s.cues = st.cues
            s.buzzerCueID = st.buzzerCueID
            s.panicCueID = st.panicCueID
        }
        if s.zones.isEmpty { s.zones = Show.starter.zones }
        show = s
        refreshDevices()
        sound.update(zones: show.zones)
        sound.onMarker = { [weak self] _, m in
            DispatchQueue.main.async { self?.go(m.cueID, from: "repère « \(m.label) »") }
        }
        sound.onDeviceProblem = { [weak self] msg in self?.deviceProblem(msg) }
        watchDeviceList()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        uiTimer = t
    }

    // MARK: journal
    func addLog(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.insert("\(f.string(from: Date()))  \(text)", at: 0)
        if log.count > 400 { log.removeLast(log.count - 400) }
    }

    // MARK: sauvegarde
    private func changed(from old: Show) {
        sound.update(zones: show.zones)
        for v in sound.voices {
            guard let t = track(v.trackID) else { continue }
            v.gain = Float(dbToLin(t.gainDb))
            if let ot = old.tracks.first(where: { $0.id == t.id }), ot.markers != t.markers {
                sound.setMarkers(markersRT(t), for: v)
            }
        }
        if old.tracks.map({ $0.path }) != show.tracks.map({ $0.path }) {
            let ids = Set(show.tracks.map { $0.id })
            for (id, b) in cache where !ids.contains(id) || track(id)?.path != b.path { cache[id] = nil }
            if sound.running { preloadAll() }
        }
        saveWork?.cancel()
        let snapshot = show
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: ShowController.autoSaveURL, options: .atomic)
        }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Enregistre le show (avec les réglages du buzzer) dans un fichier .json.
    func saveAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Show Cue Station.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try encoded(showForExport()).write(to: url, options: .atomic)
            addLog("Show enregistré : \(url.lastPathComponent)")
        } catch {
            addLog("Erreur d'enregistrement : \(error.localizedDescription)")
        }
    }

    /// Exporte un dossier complet (show + réglages buzzer + copie des sons) à copier sur un autre Mac.
    func exportPack() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Exporter ici"
        panel.message = "Choisis où créer le dossier d'export (clé USB, Bureau...)"
        guard panel.runModal() == .OK, let base = panel.url else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH'h'mm"
        let dir = base.appendingPathComponent("Cue Station - \(f.string(from: Date()))", isDirectory: true)
        let sons = dir.appendingPathComponent("Sons", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: sons, withIntermediateDirectories: true)
            var s = showForExport()
            var used: Set<String> = []
            var missing: [String] = []
            for i in s.tracks.indices {
                let src = URL(fileURLWithPath: s.tracks[i].path)
                var name = src.lastPathComponent
                var n = 2
                while used.contains(name.lowercased()) {
                    name = "\(src.deletingPathExtension().lastPathComponent) \(n).\(src.pathExtension)"
                    n += 1
                }
                guard fm.fileExists(atPath: src.path) else { missing.append(s.tracks[i].name); continue }
                try fm.copyItem(at: src, to: sons.appendingPathComponent(name))
                used.insert(name.lowercased())
                s.tracks[i].path = "Sons/" + name
            }
            try encoded(s).write(to: dir.appendingPathComponent("show.json"), options: .atomic)
            addLog("Export terminé : \(dir.path) (\(used.count) sons)")
            if !missing.isEmpty { addLog("ATTENTION : sons introuvables, non copiés : " + missing.joined(separator: ", ")) }
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        } catch {
            addLog("Export impossible : \(error.localizedDescription)")
        }
    }

    private func showForExport() -> Show {
        var s = show
        s.buzzerSettings = buzzer?.settings
        return s
    }

    private func encoded(_ s: Show) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(s)
    }

    /// Ouvre un show (.json simple, show.json d'un export, ou show.json copié d'un autre Mac).
    /// Les sons absents sont cherchés à côté du fichier, puis dans un dossier à choisir.
    func openShow() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choisis le show (show.json du dossier d'export, ou un .json enregistré)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            var s = try JSONDecoder().decode(Show.self, from: Data(contentsOf: url))
            let dir = url.deletingLastPathComponent()
            let fm = FileManager.default
            for i in s.tracks.indices {
                let p = s.tracks[i].path
                let name = (p as NSString).lastPathComponent
                let candidates = [p.hasPrefix("/") ? p : dir.appendingPathComponent(p).path,
                                  dir.appendingPathComponent("Sons").appendingPathComponent(name).path,
                                  dir.appendingPathComponent(name).path]
                if let found = candidates.first(where: { fm.fileExists(atPath: $0) }) { s.tracks[i].path = found }
            }
            stopAll(fade: 0.3)
            if let b = s.buzzerSettings { buzzer?.apply(b) }
            s.buzzerSettings = nil
            if device(for: s) == nil { s.deviceUID = "" }
            show = s
            refreshDevices()
            cache = [:]
            addLog("Show ouvert : \(url.lastPathComponent)")
            if !missingTracks.isEmpty { relinkMissing() } else if sound.running { preloadAll() }
        } catch {
            addLog("Show illisible : \(error.localizedDescription)")
        }
    }

    var missingTracks: [Track] { show.tracks.filter { !FileManager.default.fileExists(atPath: $0.path) } }

    /// Demande un dossier et y cherche (sous-dossiers compris) les sons introuvables, par nom de fichier.
    func relinkMissing() {
        let missing = missingTracks
        guard !missing.isEmpty else { addLog("Tous les sons sont trouvés"); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Chercher ici"
        panel.message = "\(missing.count) son(s) introuvable(s) : choisis le dossier où ils sont (\(missing.prefix(3).map { $0.name }.joined(separator: ", "))...)"
        guard panel.runModal() == .OK, let root = panel.url else {
            addLog("ATTENTION : sons introuvables : " + missing.map { $0.name }.joined(separator: ", "))
            return
        }
        var byName: [String: String] = [:]
        if let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let u as URL in en where byName[u.lastPathComponent.lowercased()] == nil {
                byName[u.lastPathComponent.lowercased()] = u.path
            }
        }
        var found = 0
        for t in missing {
            let name = (t.path as NSString).lastPathComponent.lowercased()
            if let p = byName[name], let i = show.tracks.firstIndex(where: { $0.id == t.id }) {
                show.tracks[i].path = p
                found += 1
            }
        }
        let still = missingTracks
        addLog("Sons retrouvés : \(found)" + (still.isEmpty ? "" : ", toujours introuvables : " + still.map { $0.name }.joined(separator: ", ")))
    }

    // MARK: accès et bindings
    func track(_ id: UUID?) -> Track? { show.tracks.first { $0.id == id } }
    func zone(_ id: UUID?) -> Zone? { show.zones.first { $0.id == id } }
    func cue(_ id: UUID?) -> Cue? { show.cues.first { $0.id == id } }
    func output(_ id: UUID?) -> MIDIOutput? { show.outputs.first { $0.id == id } }

    func binding(_ id: UUID) -> Binding<Track> {
        Binding(
            get: { self.track(id) ?? .empty },
            set: { nv in if let i = self.show.tracks.firstIndex(where: { $0.id == id }) { self.show.tracks[i] = nv } })
    }

    func zoneBinding(_ id: UUID) -> Binding<Zone> {
        Binding(
            get: { self.zone(id) ?? Zone(name: "") },
            set: { nv in if let i = self.show.zones.firstIndex(where: { $0.id == id }) { self.show.zones[i] = nv } })
    }

    func cueBinding(_ id: UUID) -> Binding<Cue> {
        Binding(
            get: { self.cue(id) ?? Cue(name: "") },
            set: { nv in if let i = self.show.cues.firstIndex(where: { $0.id == id }) { self.show.cues[i] = nv } })
    }

    func outputBinding(_ id: UUID) -> Binding<MIDIOutput> {
        Binding(
            get: { self.output(id) ?? MIDIOutput(name: "") },
            set: { nv in if let i = self.show.outputs.firstIndex(where: { $0.id == id }) { self.show.outputs[i] = nv } })
    }

    func markerBinding(_ trackID: UUID, _ markerID: UUID) -> Binding<Marker> {
        Binding(
            get: { self.track(trackID)?.markers.first { $0.id == markerID } ?? Marker(time: 0) },
            set: { nv in
                guard let ti = self.show.tracks.firstIndex(where: { $0.id == trackID }),
                      let mi = self.show.tracks[ti].markers.firstIndex(where: { $0.id == markerID }) else { return }
                var m = nv
                m.time = max(0, min(self.show.tracks[ti].duration, m.time))
                self.show.tracks[ti].markers[mi] = m
            })
    }

    // MARK: cues
    func updateCue(_ id: UUID, _ change: (inout Cue) -> Void) {
        guard let i = show.cues.firstIndex(where: { $0.id == id }) else { return }
        change(&show.cues[i])
    }

    @discardableResult
    func addCue() -> UUID {
        var c = Cue(name: "Cue \(show.cues.count + 1)", color: Cue.colors[show.cues.count % Cue.colors.count])
        var a = CueAction(kind: .note)
        a.outputID = show.outputs.first?.id
        a.number = 60 + show.cues.count
        c.actions = [a]
        show.cues.append(c)
        return c.id
    }

    @discardableResult
    func duplicateCue(_ id: UUID) -> UUID? {
        guard var c = cue(id) else { return nil }
        c.id = UUID()
        c.name += " (copie)"
        c.actions = c.actions.map { var a = $0; a.id = UUID(); return a }
        if let i = show.cues.firstIndex(where: { $0.id == id }) { show.cues.insert(c, at: i + 1) } else { show.cues.append(c) }
        return c.id
    }

    func deleteCue(_ id: UUID) {
        show.cues.removeAll { $0.id == id }
        if show.buzzerCueID == id { show.buzzerCueID = nil }
        if show.panicCueID == id { show.panicCueID = nil }
        for ti in show.tracks.indices {
            for mi in show.tracks[ti].markers.indices where show.tracks[ti].markers[mi].cueID == id {
                show.tracks[ti].markers[mi].cueID = nil
            }
        }
    }

    func moveCue(_ id: UUID, by delta: Int) {
        guard let i = show.cues.firstIndex(where: { $0.id == id }) else { return }
        let j = max(0, min(show.cues.count - 1, i + delta))
        guard i != j else { return }
        let c = show.cues.remove(at: i)
        show.cues.insert(c, at: j)
    }

    /// Lance un cue : chaque action part après son délai.
    func go(_ id: UUID?, from origin: String) {
        guard let c = cue(id) else {
            if id != nil { addLog("Cue introuvable (\(origin))") }
            return
        }
        lastCue = (c.id, Date())
        var parts: [String] = []
        for a in c.actions {
            if a.delay <= 0 {
                parts.append(perform(a))
            } else {
                parts.append(String(format: "%@ à +%.1f s", describe(a), a.delay))
                let work = DispatchWorkItem { [weak self] in _ = self?.perform(a) }
                pending.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + a.delay, execute: work)
            }
        }
        pending.removeAll { $0.isCancelled }
        addLog("GO « \(c.name) » (\(origin)) : " + (parts.isEmpty ? "aucune action" : parts.joined(separator: ", ")))
    }

    /// Exécute une action et renvoie un texte pour le journal.
    @discardableResult
    func perform(_ a: CueAction) -> String {
        let ch = UInt8(max(1, min(16, a.channel)) - 1)
        switch a.kind {
        case .note, .cc, .program:
            guard let o = output(a.outputID) else { return "\(a.kind.label) : sortie MIDI non choisie" }
            var ok = false
            switch a.kind {
            case .note:
                let n = UInt8(max(0, min(127, a.number))), v = UInt8(max(1, min(127, a.value)))
                ok = MIDIOut.shared.send([0x90 | ch, n, v], destination: o.destination)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    _ = MIDIOut.shared.send([0x80 | ch, n, 0], destination: o.destination)
                }
            case .cc:
                ok = MIDIOut.shared.send([0xB0 | ch, UInt8(max(0, min(127, a.number))), UInt8(max(0, min(127, a.value)))], destination: o.destination)
            default:
                ok = MIDIOut.shared.send([0xC0 | ch, UInt8(max(0, min(127, a.value)))], destination: o.destination)
            }
            return describe(a) + (ok ? "" : " ÉCHEC (sortie absente ?)")
        case .playSound:
            guard let t = track(a.trackID) else { return "son non choisi" }
            return play(t.id, ducks: a.duck) ? describe(a) : "« \(t.name) » ÉCHEC"
        case .stopSound:
            if let id = a.trackID { stop(id, fade: a.fade) }
            return describe(a)
        case .stopZone:
            if let id = a.zoneID { stopZone(id, fade: a.fade) }
            return describe(a)
        case .stopAll:
            stopAll(fade: a.fade)
            return describe(a)
        }
    }

    func describe(_ a: CueAction) -> String {
        switch a.kind {
        case .note: return "\(output(a.outputID)?.name ?? "?") can.\(a.channel) note \(a.number)"
        case .cc: return "\(output(a.outputID)?.name ?? "?") can.\(a.channel) CC\(a.number)=\(a.value)"
        case .program: return "\(output(a.outputID)?.name ?? "?") can.\(a.channel) PC \(a.value)"
        case .playSound: return "son « \(track(a.trackID)?.name ?? "?") »" + (a.duck ? " (baisse les zones)" : "")
        case .stopSound: return "stop « \(track(a.trackID)?.name ?? "?") »"
        case .stopZone: return "coupe la zone « \(zone(a.zoneID)?.name ?? "?") »"
        case .stopAll: return "tout couper"
        }
    }

    /// PANIC : annule les actions en attente, coupe les sons lancés par des cues (hors boucles),
    /// envoie All Notes Off sur chaque sortie et lance le cue PANIC choisi.
    func panic() {
        for w in pending { w.cancel() }
        pending = []
        for v in sound.voices where !v.loop {
            v.rampSeconds = 0.05
            v.fadeTarget = 0
        }
        applyDuck(false)
        for o in show.outputs {
            for c in 0..<16 { _ = MIDIOut.shared.send([0xB0 | UInt8(c), 123, 0], destination: o.destination) }
        }
        if let id = show.panicCueID { go(id, from: "PANIC") } else { addLog("PANIC : sons coupés, All Notes Off envoyé") }
    }

    // MARK: sorties MIDI
    func refreshMIDI() { midiDestinations = MIDIOut.destinations() }

    func destinationName(_ id: Int32) -> String {
        id == 0 ? "Port virtuel « \(MIDIOut.virtualName) »" : (midiDestinations.first { $0.id == id }?.name ?? "absente")
    }

    func testOutput(_ o: MIDIOutput) {
        let ok = MIDIOut.shared.send([0x90, 60, 127], destination: o.destination)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { _ = MIDIOut.shared.send([0x80, 60, 0], destination: o.destination) }
        addLog("Test « \(o.name) » : can.1 note 60" + (ok ? "" : " ÉCHEC"))
    }

    // MARK: sons
    func importTracks(done: @escaping ([UUID]) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio]
        panel.message = "Choisis un ou plusieurs sons (wav, aiff, mp3, m4a...)"
        guard panel.runModal() == .OK else { return }
        var ids: [UUID] = []
        for url in panel.urls {
            do {
                let f = try AVAudioFile(forReading: url)
                let dur = Double(f.length) / f.fileFormat.sampleRate
                let t = Track(name: url.deletingPathExtension().lastPathComponent, path: url.path,
                              zoneID: show.zones.first?.id, loop: true, duration: dur)
                show.tracks.append(t)
                ids.append(t.id)
                addLog(String(format: "Son ajouté : %@ (%.1f s)", t.name, dur))
            } catch {
                addLog("Son illisible : \(url.lastPathComponent) (\(error.localizedDescription))")
            }
        }
        done(ids)
    }

    func removeTrack(_ id: UUID) {
        stop(id, fade: 0.1)
        show.tracks.removeAll { $0.id == id }
        peaks[id] = nil
        cache[id] = nil
    }

    func addMarker(_ trackID: UUID, at time: Double) {
        guard let i = show.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        var m = Marker(time: max(0, min(show.tracks[i].duration, time)))
        m.label = "Repère \(show.tracks[i].markers.count + 1)"
        m.cueID = show.tracks[i].markers.last?.cueID
        show.tracks[i].markers.append(m)
        show.tracks[i].markers.sort { $0.time < $1.time }
    }

    private func markersRT(_ t: Track) -> [MarkerRT] {
        let sr = sound.sampleRate
        return t.markers.sorted { $0.time < $1.time }.compactMap { m in
            guard let c = m.cueID else { return nil }
            return MarkerRT(frame: Int(m.time * sr), cueID: c, label: m.label)
        }
    }

    // MARK: forme d'onde
    func requestPeaks(_ t: Track) {
        guard peaks[t.id] == nil, !computing.contains(t.id) else { return }
        computing.insert(t.id)
        let id = t.id, path = t.path
        DispatchQueue.global(qos: .userInitiated).async {
            let p = ShowController.computePeaks(path: path, buckets: 4000)
            DispatchQueue.main.async {
                self.computing.remove(id)
                self.peaks[id] = p
            }
        }
    }

    private static func computePeaks(path: String, buckets: Int) -> [Float] {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)), f.length > 0 else { return [] }
        let total = Int(f.length)
        let per = max(1, total / buckets)
        let n = min(buckets, total)
        var out = [Float](repeating: 0, count: n)
        let chunk: AVAudioFrameCount = 65536
        guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: chunk) else { return [] }
        var frame = 0
        while frame < total {
            do { try f.read(into: buf, frameCount: chunk) } catch { break }
            let len = Int(buf.frameLength)
            if len == 0 { break }
            guard let d = buf.floatChannelData else { break }
            let chs = Int(buf.format.channelCount)
            for i in 0..<len {
                let b = min(n - 1, (frame + i) / per)
                var m: Float = 0
                for c in 0..<min(chs, 2) { m = max(m, abs(d[c][i])) }
                if m > out[b] { out[b] = m }
            }
            frame += len
        }
        return out
    }

    // MARK: diffusion
    func refreshDevices() {
        devices = AudioDevices.all()
        refreshMIDI()
        guard device == nil else { return }
        if let d = device(for: show) {
            show.deviceUID = d.uid        // même carte, identifiant différent (autre Mac)
            show.deviceName = d.name
        } else if show.deviceUID.isEmpty,
                  let d = devices.first(where: { $0.outputChannels > 2 }) ?? devices.first(where: { $0.outputChannels > 0 }) {
            show.deviceUID = d.uid
            show.deviceName = d.name
        }
    }

    /// La carte du show : par identifiant, sinon par nom (l'identifiant change d'un Mac à l'autre).
    func device(for s: Show) -> AudioDevice? {
        devices.first { $0.uid == s.deviceUID }
            ?? (s.deviceName.isEmpty ? nil : devices.first { $0.name == s.deviceName && $0.outputChannels > 0 })
    }

    var device: AudioDevice? { devices.first { $0.uid == show.deviceUID } }
    var channelCount: Int { sound.running ? sound.channels : (device?.outputChannels ?? 2) }
    var inputCount: Int { sound.running ? sound.inputChannels : (device?.inputChannels ?? 2) }

    func start() {
        refreshDevices()
        guard let d = device else { addLog("Diffusion : choisis la carte de sortie"); return }
        if d.inputChannels > 0 && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            // sans l'accès micro, l'entrée du buzzer resterait muette
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if !granted { self.addLog("Accès micro refusé : le buzzer ne marchera pas (Réglages Système > Confidentialité > Micro)") }
                    self.start()
                }
            }
            return
        }
        let loops = Array(Set(sound.voices.filter { $0.loop && !$0.finished && $0.fadeTarget > 0 }.map { $0.trackID }))
        do {
            try sound.start(device: d)
            sound.update(zones: show.zones)
            running = true
            wantRunning = true
            lastCycles = sound.cycles
            lastCycleChange = Date()
            if show.deviceName != d.name { show.deviceName = d.name }
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled, .latencyCritical],
                    reason: "Cue Station : diffusion et buzzer")
            }
            addLog(String(format: "Audio démarré : %@, %d sorties, %d entrées, %.0f Hz", d.name, sound.channels, sound.inputChannels, sound.sampleRate))
            for z in show.zones where z.left > sound.channels || z.right > sound.channels {
                addLog("ATTENTION : la zone « \(z.name) » vise une sortie absente (\(sound.channels) sorties)")
            }
            if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized && d.inputChannels > 0 {
                addLog("ATTENTION : accès micro non autorisé, l'entrée du buzzer restera muette")
            }
            preloadAll()
            for id in loops + resumeLoops where !playing.contains(id) { play(id) }
            resumeLoops = []
        } catch {
            running = false
            addLog("Audio : erreur \(error.localizedDescription)")
        }
    }

    func stopEngine() {
        wantRunning = false
        resumeLoops = []
        sound.stop()
        running = false
        ducking = false
        playing = []
        meters.positions = [:]
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        addLog("Audio arrêté (diffusion et buzzer)")
    }

    /// Redémarre l'audio en relançant les boucles qui tournaient.
    func restartEngine(_ reason: String) {
        lastRestart = Date()
        resumeLoops = Array(Set(sound.voices.filter { $0.loop && !$0.finished && $0.fadeTarget > 0 }.map { $0.trackID }))
        addLog("Redémarrage audio : \(reason)")
        sound.stop()
        running = false
        start()
    }

    private func deviceProblem(_ msg: String) {
        guard wantRunning else { return }
        addLog("ATTENTION : \(msg)")
        refreshDevices()
        if device != nil && sound.running {
            restartEngine(msg)
        } else {
            resumeLoops = Array(Set(sound.voices.filter { $0.loop && !$0.finished && $0.fadeTarget > 0 }.map { $0.trackID }))
            sound.stop()
            running = false
            addLog("En attente de la carte : l'audio repartira tout seul quand elle sera rebranchée")
        }
    }

    /// Quand une carte est branchée/débranchée : met à jour la liste et reprend l'audio si besoin.
    private func watchDeviceList() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            guard let self = self else { return }
            self.devices = AudioDevices.all()
            if self.wantRunning {
                if self.sound.running && self.devices.first(where: { $0.uid == self.show.deviceUID }) == nil {
                    self.deviceProblem("la carte a été débranchée")
                } else if !self.sound.running, self.device != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        guard self.wantRunning, !self.sound.running else { return }
                        self.addLog("Carte rebranchée : reprise de l'audio")
                        self.start()
                    }
                }
            }
        }
    }

    func startAutoplay() {
        if !sound.running { start() }
        let list = show.tracks.filter { $0.autoplay }
        if list.isEmpty { addLog("Aucun son coché « Au démarrage »"); return }
        for t in list where !playing.contains(t.id) { play(t.id) }
    }

    // MARK: sons en mémoire
    /// Décode en tâche de fond tous les sons du show au taux de la carte.
    func preloadAll() {
        guard sound.running else { return }
        let rate = sound.sampleRate
        for t in show.tracks where !preloading.contains(t.id) {
            if let b = cache[t.id], b.path == t.path, abs(b.sampleRate - rate) < 0.5 { continue }
            guard FileManager.default.fileExists(atPath: t.path) else { continue }
            preloading.insert(t.id)
            let id = t.id, path = t.path, name = t.name
            decodeQueue.async {
                let result = Result { try TrackBuffer.decode(path: path, sampleRate: rate) }
                DispatchQueue.main.async {
                    self.preloading.remove(id)
                    switch result {
                    case .success(let b):
                        if self.track(id)?.path == path, abs(self.sound.sampleRate - rate) < 0.5 { self.cache[id] = b }
                        if self.preloading.isEmpty {
                            let mb = self.cache.values.reduce(0) { $0 + $1.megabytes }
                            self.addLog(String(format: "Sons chargés en mémoire : %d (%.0f Mo)", self.cache.count, mb))
                        }
                    case .failure(let e):
                        self.addLog("Son illisible : \(name) (\(e.localizedDescription))")
                    }
                }
            }
        }
    }

    private func buffer(for t: Track) -> TrackBuffer? {
        let rate = sound.sampleRate
        if let b = cache[t.id], b.path == t.path, abs(b.sampleRate - rate) < 0.5 { return b }
        do {
            let b = try TrackBuffer.decode(path: t.path, sampleRate: rate)
            cache[t.id] = b
            return b
        } catch {
            addLog("Lecture impossible : \(t.name) (\(error.localizedDescription))")
            return nil
        }
    }

    @discardableResult
    func play(_ id: UUID, from: Double = 0, ducks: Bool = false) -> Bool {
        guard let t = track(id) else { return false }
        if !sound.running { start() }
        guard sound.running else { return false }
        guard let z = zone(t.zoneID) else { addLog("« \(t.name) » n'a pas de zone"); return false }
        guard let b = buffer(for: t) else { return false }
        stop(id, fade: 0.03)
        let v = Voice(trackID: t.id, trackName: t.name, zone: sound.zoneState(z.id), buffer: b,
                      loop: t.loop, ducks: ducks, startSeconds: from,
                      gain: Float(dbToLin(t.gainDb)), markers: markersRT(t))
        sound.add(v)
        playing.insert(t.id)
        if ducks { applyDuck(true) }
        return true
    }

    func stop(_ id: UUID, fade: Double = 0.3) {
        for v in sound.voices where v.trackID == id {
            v.rampSeconds = Float(max(0.01, fade))
            v.fadeTarget = 0
        }
    }

    func stopAll(fade: Double = 2) {
        for v in sound.voices {
            v.rampSeconds = Float(max(0.01, fade))
            v.fadeTarget = 0
        }
        applyDuck(false)
    }

    func stopZone(_ zoneID: UUID, fade: Double = 1) {
        for t in show.tracks where t.zoneID == zoneID { stop(t.id, fade: fade) }
    }

    private func applyDuck(_ on: Bool) {
        for z in show.zones {
            sound.zoneState(z.id).duck = (on && z.duckOnBuzzer) ? Float(dbToLin(z.duckDb)) : 1
        }
        ducking = on
    }

    // MARK: rafraîchissement de l'interface (10 fois par seconde)
    private func tick() {
        let done = sound.reap()
        if ducking && done.contains(where: { $0.ducks }) && !sound.voices.contains(where: { $0.ducks && $0.fadeTarget > 0 }) {
            applyDuck(false)
        }
        var pos: [UUID: Double] = [:]
        for v in sound.voices where !v.finished && v.fadeTarget > 0 { pos[v.trackID] = v.positionSeconds }
        let now = Set(pos.keys)
        if now != playing { playing = now }
        if pos != meters.positions { meters.positions = pos }
        var lv: [UUID: Double] = [:]
        for z in show.zones {
            let st = sound.zoneState(z.id)
            let p = st.peak
            st.peak = 0
            let db = p > 0 ? 20 * log10(Double(p)) : -120
            let prev = meters.levels[z.id] ?? -120
            lv[z.id] = (max(db, prev - 6) * 2).rounded() / 2
        }
        if lv != meters.levels { meters.levels = lv }
        let bl = sound.running && sound.buzzer.enabled ? (sound.buzzer.level * 2).rounded() / 2 : -120
        if bl != meters.buzzerLevel { meters.buzzerLevel = bl }

        // chien de garde : si la carte ne fait plus tourner l'audio, on relance
        if sound.running {
            let c = sound.cycles
            if c != lastCycles {
                lastCycles = c
                lastCycleChange = Date()
            } else if Date().timeIntervalSince(lastCycleChange) > 2, Date().timeIntervalSince(lastRestart) > 10 {
                restartEngine("la carte ne répondait plus")
            }
            if sound.overloads != lastOverloads {
                if sound.overloads - lastOverloads >= 5 || lastOverloads == 0 {
                    addLog("ATTENTION : surcharge audio (Mac trop chargé), \(sound.overloads) au total")
                }
                lastOverloads = sound.overloads
            }
        }
    }
}

func timeString(_ s: Double) -> String {
    let t = max(0, s)
    let m = Int(t) / 60
    let sec = t - Double(m * 60)
    return String(format: "%d:%06.3f", m, sec)
}

extension Color {
    static func cue(_ name: String) -> Color {
        switch name {
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        case "purple": return .purple
        case "pink": return .pink
        case "teal": return .teal
        case "gray": return .gray
        default: return .blue
        }
    }
}
