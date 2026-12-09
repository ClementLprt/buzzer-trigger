import AVFoundation
import Foundation

/// Réglages du buzzer, enregistrés sur le Mac et copiés dans les shows exportés.
struct BuzzerSettings: Codable, Equatable {
    var outChannel = 3
    var inChannel = 1
    var toneHz = 300.0
    var toneDb = -3.0
    var toneOn = true
    var threshold = -30.0
    var hysteresis = 6.0
    var holdMs = 40.0
    var lockSeconds = 60.0
    var invert = false

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = BuzzerSettings()
        outChannel = c.value(.outChannel, def.outChannel)
        inChannel = c.value(.inChannel, def.inChannel)
        toneHz = c.value(.toneHz, def.toneHz)
        toneDb = c.value(.toneDb, def.toneDb)
        toneOn = c.value(.toneOn, def.toneOn)
        threshold = c.value(.threshold, def.threshold)
        hysteresis = c.value(.hysteresis, def.hysteresis)
        holdMs = c.value(.holdMs, def.holdMs)
        lockSeconds = c.value(.lockSeconds, def.lockSeconds)
        invert = c.value(.invert, def.invert)
    }
}

struct CalStats: Equatable {
    let min: Double, max: Double, avg: Double
}

/// Buzzer : un signal part de la carte (canal de sortie), revient par le contact du buzzer
/// (canal d'entrée) et chaque appui lance le cue choisi. Le signal et la détection tournent
/// dans le moteur audio de la diffusion (même carte, même cycle) : voir BuzzerDSP.
final class BuzzerInput: ObservableObject {
    // MARK: état affiché
    @Published var running = false          // écoute demandée
    @Published var armed = true
    @Published var locked = false
    @Published var lockEnd: Date? = nil
    @Published var calibrating: String? = nil
    @Published var idle: CalStats? = nil
    @Published var press: CalStats? = nil
    @Published var lastTrigger: Date? = nil

    // MARK: réglages (sauvegardés sur ce Mac)
    @Published var outChannel: Int = 3 { didSet { changed() } }
    @Published var inChannel: Int = 1 { didSet { changed() } }
    @Published var toneHz: Double = 300 { didSet { changed() } }
    @Published var toneDb: Double = -3 { didSet { changed() } }
    @Published var toneOn: Bool = true { didSet { changed() } }
    @Published var threshold: Double = -30 { didSet { changed() } }
    @Published var hysteresis: Double = 6 { didSet { changed() } }
    @Published var holdMs: Double = 40 { didSet { changed() } }
    @Published var lockSeconds: Double = 60 { didSet { changed() } }
    @Published var invert: Bool = false { didSet { changed() } }

    private var lockTimer: Timer?
    private var loading = true
    private var early: [String] = []

    /// Le show : moteur audio, cue lancé par le buzzer, journal commun.
    weak var show: ShowController? {
        didSet {
            for l in early.reversed() { show?.addLog(l) }
            early = []
            show?.buzzer = self
            dsp?.onFire = { [weak self] in self?.trigger(source: "buzzer") }
            push()
        }
    }

    private var dsp: BuzzerDSP? { show?.sound.buzzer }

    init() {
        load()
        loading = false
        if !MIDIOut.shared.ready { addLog("Erreur : impossible de créer le port MIDI virtuel") }
    }

    // MARK: réglages
    var settings: BuzzerSettings {
        var b = BuzzerSettings()
        b.outChannel = outChannel; b.inChannel = inChannel
        b.toneHz = toneHz; b.toneDb = toneDb; b.toneOn = toneOn
        b.threshold = threshold; b.hysteresis = hysteresis; b.holdMs = holdMs
        b.lockSeconds = lockSeconds; b.invert = invert
        return b
    }

    /// Reprend les réglages d'un show ouvert (venant d'un autre Mac par exemple).
    func apply(_ b: BuzzerSettings) {
        loading = true
        outChannel = b.outChannel; inChannel = b.inChannel
        toneHz = b.toneHz; toneDb = b.toneDb; toneOn = b.toneOn
        threshold = b.threshold; hysteresis = b.hysteresis; holdMs = b.holdMs
        lockSeconds = b.lockSeconds; invert = b.invert
        loading = false
        changed()
        addLog(String(format: "Réglages repris du show : sortie %d, entrée %d, seuil %.0f dB%@", outChannel, inChannel, threshold, invert ? ", inversé" : ""))
    }

    private func changed() {
        guard !loading else { return }
        push()
        let d: [String: Any] = [
            "outChannel": outChannel, "inChannel": inChannel,
            "toneHz": toneHz, "toneDb": toneDb, "toneOn": toneOn, "threshold": threshold,
            "hysteresis": hysteresis, "holdMs": holdMs, "lockSeconds": lockSeconds, "invert": invert,
        ]
        UserDefaults.standard.set(d, forKey: "settings.v1")
    }

    private func load() {
        let d = UserDefaults.standard.dictionary(forKey: "settings.v1") ?? [:]
        outChannel = d["outChannel"] as? Int ?? 3
        inChannel = d["inChannel"] as? Int ?? 1
        toneHz = d["toneHz"] as? Double ?? 300
        toneDb = d["toneDb"] as? Double ?? -3
        toneOn = d["toneOn"] as? Bool ?? true
        threshold = d["threshold"] as? Double ?? -30
        hysteresis = d["hysteresis"] as? Double ?? 6
        holdMs = d["holdMs"] as? Double ?? 40
        lockSeconds = d["lockSeconds"] as? Double ?? 60
        invert = d["invert"] as? Bool ?? false
    }

    /// Envoie les réglages au moteur audio.
    private func push() {
        guard let d = dsp else { return }
        d.outCh = outChannel - 1
        d.inCh = inChannel - 1
        d.toneHz = toneHz
        d.toneAmp = Float(pow(10, min(0, toneDb) / 20))
        d.toneOn = toneOn
        d.threshold = threshold
        d.hysteresis = hysteresis
        d.holdSeconds = holdMs / 1000
        d.invert = invert
        d.armed = armed && !locked
    }

    // MARK: journal
    func addLog(_ text: String) {
        if let sh = show { sh.addLog("Buzzer : " + text) } else { early.insert("Buzzer : " + text, at: 0) }
    }

    /// L'écoute tourne vraiment (demandée et audio démarré).
    var listening: Bool { running && (show?.sound.running ?? false) }

    // MARK: démarrage / arrêt
    func start() {
        guard let sh = show, let d = dsp else { return }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            addLog("Accès micro refusé : Réglages Système > Confidentialité et sécurité > Micro > Cue Station")
        }
        push()
        d.resetDetection()
        d.enabled = true
        running = true
        if !sh.sound.running { sh.start() }
        let outs = sh.channelCount, ins = sh.inputCount
        if outChannel > outs { addLog("ATTENTION : la carte n'a que \(outs) sorties") }
        if inChannel > ins { addLog("ATTENTION : la carte n'a que \(ins) entrées") }
        addLog("Écoute : signal sur la sortie \(outChannel), retour sur l'entrée \(inChannel) (\(sh.sound.deviceName.isEmpty ? "carte de la Diffusion" : sh.sound.deviceName))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self, self.listening, let d = self.dsp else { return }
            if !d.inputSeen { self.addLog("ATTENTION : rien ne revient de l'entrée \(self.inChannel) (accès micro ? carte ?)") }
        }
    }

    func stop() {
        dsp?.enabled = false
        running = false
        endLock(rearm: false)
        addLog("Écoute arrêtée")
    }

    // MARK: déclenchement
    func trigger(source: String) {
        dsp?.armed = false
        guard armed, !locked else {
            addLog("appui ignoré (\(locked ? "verrou en cours" : "désarmé"))")
            return
        }
        lastTrigger = Date()
        if let sh = show, sh.show.buzzerCueID != nil {
            sh.go(sh.show.buzzerCueID, from: source)
        } else {
            addLog("appui détecté, mais aucun cue n'est associé au buzzer")
        }
        beginLock()
    }

    /// Appelé par le PANIC général.
    func panic() {
        if armed { setArmed(false) }
        endLock(rearm: false)
    }

    private func beginLock() {
        lockTimer?.invalidate()
        guard lockSeconds > 0 else { endLock(rearm: true); return }
        locked = true
        lockEnd = Date().addingTimeInterval(lockSeconds)
        dsp?.armed = false
        let t = Timer(timeInterval: lockSeconds, repeats: false) { [weak self] _ in self?.endLock(rearm: true) }
        RunLoop.main.add(t, forMode: .common)
        lockTimer = t
    }

    func endLock(rearm: Bool) {
        lockTimer?.invalidate()
        lockTimer = nil
        let wasLocked = locked
        locked = false
        lockEnd = nil
        dsp?.armed = armed
        if wasLocked && rearm { addLog("Fin du verrou, prêt") }
    }

    func setArmed(_ value: Bool) {
        armed = value
        dsp?.armed = value && !locked
        addLog(value ? "Armé" : "Désarmé")
    }

    // MARK: calibration
    func calibrate(_ mode: String) {
        guard listening, let d = dsp else { addLog("Démarre d'abord l'écoute"); return }
        calibrating = mode
        d.beginCalibration()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            d.calibrating = false
            self.calibrating = nil
            guard let avg = d.calAverage else { self.addLog("Mesure : aucun signal reçu"); return }
            let st = CalStats(min: d.calMin, max: d.calMax, avg: avg)
            if mode == "repos" {
                self.idle = st
                self.addLog(String(format: "Repos : %.1f dB (de %.1f à %.1f)", st.avg, st.min, st.max))
            } else {
                self.press = st
                self.addLog(String(format: "Appui : %.1f dB (de %.1f à %.1f)", st.avg, st.min, st.max))
            }
            guard let a = self.idle, let b = self.press else { return }
            let inverted = b.avg < a.avg
            let low = inverted ? b.max : a.max      // haut de l'état « sans signal »
            let high = inverted ? a.min : b.min     // bas de l'état « avec signal »
            let gap = high - low
            self.loading = true
            self.invert = inverted
            self.threshold = ((low + high) / 2).rounded()
            self.hysteresis = min(12, max(3, (gap / 4).rounded()))
            self.loading = false
            self.changed()
            self.addLog(String(format: "Seuil %.0f dB, hystérésis %.0f dB, %@, écart %.0f dB%@", self.threshold, self.hysteresis,
                               inverted ? "inversé" : "normal", gap, gap < 20 ? " : TROP FAIBLE (monte le niveau du signal ou le gain d'entrée)" : " : OK"))
        }
    }
}
