import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os

// Moteur audio v7 : un seul IOProc Core Audio sur la carte (CQ12T...), en entrée ET en sortie.
// - Les sons sont décodés une fois en mémoire au taux de la carte : aucune lecture disque
//   ni conversion pendant le show, aucun thread par son.
// - Le signal du buzzer part et revient dans le même cycle audio : la détection ne dépend
//   ni de l'interface ni d'un second moteur, et le canal d'entrée est lu explicitement.

/// Petit verrou (l'audio n'attend jamais : il utilise tryLock).
final class Lock {
    private let p: UnsafeMutablePointer<os_unfair_lock>
    init() {
        p = .allocate(capacity: 1)
        p.initialize(to: os_unfair_lock())
    }
    deinit { p.deallocate() }
    @inline(__always) func lock() { os_unfair_lock_lock(p) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(p) }
    @inline(__always) func tryLock() -> Bool { os_unfair_lock_trylock(p) }
    @inline(__always) func run<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(p)
        defer { os_unfair_lock_unlock(p) }
        return body()
    }
}

/// Réglages d'une zone lus par le rendu audio.
final class ZoneState {
    var left = 0          // canal de sortie (0 = premier), -1 = aucun
    var right = 1         // -1 = zone mono (tout sur left)
    var gain: Float = 1
    var muted = false
    var duck: Float = 1   // baisse pendant un son « baisser les zones »
    var peak: Float = 0   // crête depuis la dernière lecture (vu-mètre)
}

struct MarkerRT {
    let frame: Int        // position dans un passage du son, en échantillons de la carte
    let cueID: UUID
    let label: String
}

/// Un son entièrement décodé en mémoire (stéréo, au taux de la carte).
final class TrackBuffer {
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    let frames: Int
    let sampleRate: Double
    let path: String

    private init(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double, path: String) {
        self.left = left
        self.right = right
        self.frames = frames
        self.sampleRate = sampleRate
        self.path = path
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    var megabytes: Double { Double(frames * 8) / 1_048_576 }

    struct DecodeError: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    /// Décode tout le fichier (wav, aiff, mp3, m4a...) au taux voulu.
    static func decode(path: String, sampleRate: Double) throws -> TrackBuffer {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let src = file.processingFormat
        let srcCh = Int(src.channelCount)
        guard srcCh > 0, file.length > 0 else { throw DecodeError("fichier vide") }
        guard let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
              let conv = AVAudioConverter(from: src, to: dst) else { throw DecodeError("conversion impossible") }
        conv.channelMap = srcCh == 1 ? [0, 0] : [0, 1]
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        let capacity = Int(Double(file.length) * sampleRate / src.sampleRate * 1.01) + 16384
        let l = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        l.initialize(repeating: 0, count: capacity)
        r.initialize(repeating: 0, count: capacity)

        let chunk: AVAudioFrameCount = 32768
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: chunk),
              let outBuf = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: chunk) else {
            l.deallocate(); r.deallocate()
            throw DecodeError("mémoire insuffisante")
        }
        var ended = false
        var written = 0
        var idle = 0
        while true {
            outBuf.frameLength = 0
            var err: NSError?
            let status = conv.convert(to: outBuf, error: &err) { _, st in
                if ended { st.pointee = .endOfStream; return nil }
                do { try file.read(into: inBuf, frameCount: chunk) } catch {
                    ended = true; st.pointee = .endOfStream; return nil
                }
                if inBuf.frameLength == 0 { ended = true; st.pointee = .endOfStream; return nil }
                st.pointee = .haveData
                return inBuf
            }
            if status == .error {
                l.deallocate(); r.deallocate()
                throw DecodeError(err?.localizedDescription ?? "erreur de décodage")
            }
            let n = Int(outBuf.frameLength)
            if n > 0, let d = outBuf.floatChannelData {
                let m = min(n, capacity - written)
                if m > 0 {
                    (l + written).update(from: d[0], count: m)
                    (r + written).update(from: d[1], count: m)
                    written += m
                }
                idle = 0
            } else {
                idle += 1
            }
            if status == .endOfStream || (ended && n == 0) || idle > 8 { break }
        }
        guard written > 0 else {
            l.deallocate(); r.deallocate()
            throw DecodeError("aucun échantillon lu")
        }
        return TrackBuffer(left: l, right: r, frames: written, sampleRate: sampleRate, path: path)
    }
}

/// Un son en cours de lecture.
final class Voice {
    let trackID: UUID
    let trackName: String
    let zone: ZoneState
    let buffer: TrackBuffer
    let loop: Bool
    let ducks: Bool
    let startFrame: Int

    var gain: Float              // volume du son (écrit par l'interface)
    var fadeTarget: Float = 1    // 0 = arrêt en fondu
    var rampSeconds: Float = 0.08

    // écrits par le thread audio
    fileprivate var pos: Int
    fileprivate var current: Float = -1
    private(set) var played = 0
    private(set) var finished = false

    // marqueurs (file des marqueurs seulement)
    var markers: [MarkerRT]
    var lastAbs: Int

    init(trackID: UUID, trackName: String, zone: ZoneState, buffer: TrackBuffer, loop: Bool, ducks: Bool,
         startSeconds: Double, gain: Float, markers: [MarkerRT]) {
        self.trackID = trackID
        self.trackName = trackName
        self.zone = zone
        self.buffer = buffer
        self.loop = loop
        self.ducks = ducks
        self.gain = gain
        self.markers = markers
        startFrame = max(0, min(buffer.frames - 1, Int(startSeconds * buffer.sampleRate)))
        pos = startFrame
        lastAbs = startFrame - 1
    }

    var iterationFrames: Int { buffer.frames }
    var sampleRate: Double { buffer.sampleRate }
    var absoluteFrame: Int { startFrame + played }
    func markFinished() { finished = true }

    var positionSeconds: Double {
        let a = absoluteFrame
        let p = loop ? a % iterationFrames : min(a, iterationFrames)
        return Double(p) / sampleRate
    }

    fileprivate func advance(_ n: Int, ended: Bool) {
        played += n
        if ended { finished = true }
    }
}

/// Signal et détection du buzzer, exécutés dans le cycle audio.
final class BuzzerDSP {
    // réglages (écrits par l'interface)
    var enabled = false
    var toneOn = true
    var outCh = 2               // 0 = premier canal
    var inCh = 0
    var toneHz = 300.0
    var toneAmp: Float = 0.708
    var threshold = -30.0
    var hysteresis = 6.0
    var holdSeconds = 0.04
    var invert = false
    var armed = true            // armé et pas verrouillé

    // état (thread audio)
    fileprivate var phase = 0.0
    fileprivate var s1 = 0.0, s2 = 0.0, count = 0
    fileprivate var pressedFrames = 0
    fileprivate var latched = true      // il faut voir l'état « repos » avant le premier déclenchement
    private(set) var level = -120.0
    private(set) var inputSeen = false

    // calibration (moyenne, min, max des niveaux mesurés)
    var calibrating = false
    private(set) var calMin = 0.0, calMax = 0.0, calSum = 0.0, calCount = 0

    /// Appelé (sur la file principale) à chaque appui détecté.
    var onFire: (() -> Void)?

    func resetDetection() {
        s1 = 0; s2 = 0; count = 0
        pressedFrames = 0
        latched = true
        inputSeen = false
    }

    func beginCalibration() {
        calMin = .infinity; calMax = -.infinity; calSum = 0; calCount = 0
        calibrating = true
    }

    var calAverage: Double? { calCount > 0 ? calSum / Double(calCount) : nil }

    /// Analyse un bloc d'entrée (fenêtres de 10 ms, Goertzel à la fréquence du signal).
    fileprivate func analyze(_ p: UnsafePointer<Float>, stride: Int, frames: Int, sampleRate: Double) {
        let window = max(64, Int(sampleRate * 0.01))
        let w = 2 * Double.pi * toneHz / sampleRate
        let c = 2 * cos(w)
        var a = s1, b = s2, n = count
        for i in 0..<frames {
            let s = Double(p[i * stride]) + c * a - b
            b = a
            a = s
            n += 1
            if n >= window {
                let power = max(0, a * a + b * b - c * a * b)
                let amp = 2 * sqrt(power) / Double(n)
                evaluate(20 * log10(amp + 1e-9), frames: n, sampleRate: sampleRate)
                a = 0; b = 0; n = 0
            }
        }
        s1 = a; s2 = b; count = n
    }

    private func evaluate(_ lvl: Double, frames: Int, sampleRate: Double) {
        level = lvl
        inputSeen = true
        if calibrating {
            calMin = min(calMin, lvl); calMax = max(calMax, lvl); calSum += lvl; calCount += 1
            pressedFrames = 0
            return
        }
        let pressed = invert ? (lvl <= threshold) : (lvl >= threshold)
        let released = invert ? (lvl > threshold + hysteresis) : (lvl < threshold - hysteresis)
        if pressed {
            pressedFrames += frames
            let hold = max(frames, Int(holdSeconds * sampleRate))
            if !latched && armed && pressedFrames >= hold {
                latched = true
                armed = false
                if let f = onFire { DispatchQueue.main.async(execute: f) }
            }
        } else if released {
            pressedFrames = 0
            latched = false
        }
    }
}

final class SoundEngine {
    private(set) var running = false
    private(set) var channels = 0
    private(set) var inputChannels = 0
    private(set) var sampleRate = 48000.0
    private(set) var deviceName = ""
    private(set) var deviceID = AudioDeviceID(0)

    let buzzer = BuzzerDSP()
    /// Nombre de cycles audio exécutés (le chien de garde vérifie qu'il avance).
    private(set) var cycles: UInt64 = 0
    private(set) var overloads = 0
    /// Appelé sur la file principale si la carte disparaît ou change de fréquence.
    var onDeviceProblem: ((String) -> Void)?

    private var procID: AudioDeviceIOProcID?
    private let lock = Lock()
    private var rtVoices: [Voice] = []
    private var ioVoices: [Voice] = []
    private var zones: [UUID: ZoneState] = [:]
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    // correspondance canal → tampon (préallouée)
    private static let maxCh = 128
    private let outBase = UnsafeMutablePointer<UnsafeMutablePointer<Float>?>.allocate(capacity: SoundEngine.maxCh)
    private let outStride = UnsafeMutablePointer<Int>.allocate(capacity: SoundEngine.maxCh)

    let markerQueue = DispatchQueue(label: "fr.ohmylord.cuestation.markers", qos: .userInteractive)
    private var markerTimer: DispatchSourceTimer?
    /// Appelé sur la file des marqueurs quand un marqueur part.
    var onMarker: ((Voice, MarkerRT) -> Void)?

    struct EngineError: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    init() {
        outBase.initialize(repeating: nil, count: SoundEngine.maxCh)
        outStride.initialize(repeating: 1, count: SoundEngine.maxCh)
    }

    deinit {
        stop()
        outBase.deallocate()
        outStride.deallocate()
    }

    // MARK: zones
    func zoneState(_ id: UUID) -> ZoneState {
        if let z = zones[id] { return z }
        let z = ZoneState()
        zones[id] = z
        return z
    }

    func update(zones list: [Zone]) {
        for z in list {
            let s = zoneState(z.id)
            let l = z.left - 1
            let r = z.right - 1
            s.left = (l >= 0 && (channels == 0 || l < channels)) ? l : -1
            s.right = (z.right > 0 && r != l && (channels == 0 || r < channels)) ? r : -1
            s.gain = Float(dbToLin(z.gainDb))
            s.muted = z.muted
        }
    }

    // MARK: voix
    var voices: [Voice] { lock.run { rtVoices } }

    func add(_ v: Voice) { lock.run { rtVoices.append(v) } }

    /// Retire les voix terminées et les renvoie.
    func reap() -> [Voice] {
        lock.run {
            let done = rtVoices.filter { $0.finished }
            if !done.isEmpty { rtVoices.removeAll { $0.finished } }
            return done
        }
    }

    func stopAllImmediately() {
        let vs = lock.run { () -> [Voice] in let v = rtVoices; rtVoices = []; return v }
        for v in vs { v.markFinished() }
    }

    // MARK: démarrage
    func start(device: AudioDevice) throws {
        stop()
        let id = device.id
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr, rate > 0 else {
            throw EngineError("\(device.name) ne répond pas")
        }
        let outCh = AudioDevices.channels(id, kAudioObjectPropertyScopeOutput)
        guard outCh > 0 else { throw EngineError("\(device.name) n'a pas de sortie") }
        guard AudioDevices.isFloat(id, kAudioObjectPropertyScopeOutput) else { throw EngineError("format de \(device.name) non géré") }

        // tampon de 512 échantillons : plus de marge pour les Mac moins puissants
        var frames = UInt32(512)
        addr.mSelector = kAudioDevicePropertyBufferFrameSize
        _ = AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)

        sampleRate = rate
        channels = min(outCh, SoundEngine.maxCh)
        inputChannels = AudioDevices.channels(id, kAudioObjectPropertyScopeInput)
        deviceName = device.name
        deviceID = id
        buzzer.resetDetection()

        var proc: AudioDeviceIOProcID?
        var st = AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil) { [unowned self] _, inData, _, outData, _ in
            self.io(input: inData, output: outData)
        }
        guard st == noErr, let p = proc else { throw EngineError("impossible d'ouvrir \(device.name) (code \(st))") }
        st = AudioDeviceStart(id, p)
        guard st == noErr else {
            AudioDeviceDestroyIOProcID(id, p)
            throw EngineError("impossible de démarrer \(device.name) (code \(st))")
        }
        procID = p
        running = true
        watch(id)
        startMarkerTimer()
    }

    func stop() {
        markerTimer?.cancel()
        markerTimer = nil
        unwatch()
        if let p = procID {
            AudioDeviceStop(deviceID, p)
            AudioDeviceDestroyIOProcID(deviceID, p)
        }
        procID = nil
        stopAllImmediately()
        ioVoices = []
        running = false
    }

    // MARK: surveillance de la carte
    private func watch(_ id: AudioDeviceID) {
        let items: [(AudioObjectPropertySelector, String)] = [
            (kAudioDevicePropertyDeviceIsAlive, "alive"),
            (kAudioDevicePropertyNominalSampleRate, "rate"),
            (kAudioDeviceProcessorOverload, "overload"),
        ]
        for (sel, kind) in items {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self = self, self.running else { return }
                switch kind {
                case "overload":
                    self.overloads += 1
                case "rate":
                    var r = Float64(0)
                    var s = UInt32(MemoryLayout<Float64>.size)
                    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                       mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
                    if AudioObjectGetPropertyData(id, &a, 0, nil, &s, &r) == noErr, r > 0, abs(r - self.sampleRate) > 0.5 {
                        self.onDeviceProblem?(String(format: "la fréquence de la carte est passée à %.0f Hz", r))
                    }
                default:
                    var alive = UInt32(1)
                    var s = UInt32(MemoryLayout<UInt32>.size)
                    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                                       mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
                    if AudioObjectGetPropertyData(id, &a, 0, nil, &s, &alive) != noErr || alive == 0 {
                        self.onDeviceProblem?("la carte a été débranchée")
                    }
                }
            }
            if AudioObjectAddPropertyListenerBlock(id, &addr, DispatchQueue.main, block) == noErr {
                listeners.append((addr, block))
            }
        }
    }

    private func unwatch() {
        for (a, b) in listeners {
            var addr = a
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, DispatchQueue.main, b)
        }
        listeners = []
    }

    // MARK: cycle audio (thread temps réel)
    private func io(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        cycles &+= 1
        let outs = UnsafeMutableAudioBufferListPointer(output)
        var nch = 0
        var frames = Int.max
        for b in outs {
            let c = Int(b.mNumberChannels)
            guard c > 0 else { continue }
            if let d = b.mData {
                memset(d, 0, Int(b.mDataByteSize))
                frames = min(frames, Int(b.mDataByteSize) / (4 * c))
            }
            let base = b.mData?.assumingMemoryBound(to: Float.self)
            for k in 0..<c where nch < SoundEngine.maxCh {
                outBase[nch] = base.map { $0 + k }
                outStride[nch] = c
                nch += 1
            }
        }
        if frames == Int.max { frames = 0 }

        // buzzer : entrée
        let bz = buzzer
        if bz.enabled {
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            var first = 0
            for b in ins {
                let c = Int(b.mNumberChannels)
                if bz.inCh >= first && bz.inCh < first + c, let d = b.mData, c > 0 {
                    let n = Int(b.mDataByteSize) / (4 * c)
                    bz.analyze(d.assumingMemoryBound(to: Float.self) + (bz.inCh - first), stride: c, frames: n, sampleRate: sampleRate)
                    break
                }
                first += c
            }
        }
        guard frames > 0 else { return }

        // buzzer : signal
        if bz.enabled && bz.toneOn && bz.outCh >= 0 && bz.outCh < nch, let p = outBase[bz.outCh] {
            let st = outStride[bz.outCh]
            let inc = 2 * Double.pi * bz.toneHz / sampleRate
            let amp = bz.toneAmp
            var ph = bz.phase
            for i in 0..<frames {
                p[i * st] += amp * Float(sin(ph))
                ph += inc
                if ph > 2 * Double.pi { ph -= 2 * Double.pi }
            }
            bz.phase = ph
        }

        // sons
        if lock.tryLock() {
            if ioVoices.count != rtVoices.count || !zip(ioVoices, rtVoices).allSatisfy({ $0 === $1 }) {
                ioVoices = rtVoices
            }
            lock.unlock()
        }
        let sr = Float(sampleRate)
        for v in ioVoices {
            if v.finished { continue }
            let z = v.zone
            var target = v.fadeTarget * v.gain * z.gain * (z.muted ? 0 : 1)
            if !v.ducks { target *= z.duck }
            if v.current < 0 { v.current = target }
            let start = v.current
            let ramp = max(0.005, v.fadeTarget == 0 ? v.rampSeconds : 0.08)
            let maxDelta = Float(frames) / (ramp * sr)
            var end = target
            if end > start + maxDelta { end = start + maxDelta } else if end < start - maxDelta { end = start - maxDelta }
            v.current = end

            let lp: UnsafeMutablePointer<Float>? = (z.left >= 0 && z.left < nch) ? outBase[z.left] : nil
            let rp: UnsafeMutablePointer<Float>? = (z.right >= 0 && z.right < nch) ? outBase[z.right] : nil
            let ls = z.left >= 0 && z.left < nch ? outStride[z.left] : 1
            let rs = z.right >= 0 && z.right < nch ? outStride[z.right] : 1
            let L = v.buffer.left, R = v.buffer.right, total = v.buffer.frames
            var p = v.pos
            var g = start
            let step = (end - start) / Float(frames)
            var peak: Float = 0
            var done = 0
            var ended = false
            for i in 0..<frames {
                if p >= total {
                    if v.loop { p = 0 } else { ended = true; break }
                }
                g += step
                let a = L[p] * g
                let b = R[p] * g
                if let lp = lp {
                    if let rp = rp {
                        lp[i * ls] += a
                        rp[i * rs] += b
                    } else {
                        lp[i * ls] += 0.5 * (a + b)
                    }
                } else if let rp = rp {
                    rp[i * rs] += 0.5 * (a + b)
                }
                let m = max(abs(a), abs(b))
                if m > peak { peak = m }
                p += 1
                done += 1
            }
            if !v.loop && p >= total { ended = true }
            v.pos = p
            if peak > z.peak { z.peak = peak }
            v.advance(done, ended: ended || (v.fadeTarget == 0 && end <= 0.0001))
        }
    }

    // MARK: marqueurs MIDI (toutes les 5 ms)
    private func startMarkerTimer() {
        let t = DispatchSource.makeTimerSource(queue: markerQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.checkMarkers() }
        t.resume()
        markerTimer = t
    }

    private func checkMarkers() {
        for v in voices {
            if v.finished || v.fadeTarget == 0 || v.markers.isEmpty { continue }
            let now = v.absoluteFrame
            let last = v.lastAbs
            guard now > last else { continue }
            v.lastAbs = now
            let len = v.iterationFrames
            let firstIt = v.loop ? max(0, last) / len : 0
            let lastIt = v.loop ? now / len : 0
            for m in v.markers {
                var it = firstIt
                while it <= lastIt {
                    let occ = it * len + m.frame
                    if occ > last && occ <= now { onMarker?(v, m) }
                    it += 1
                }
            }
        }
    }

    /// Remplace les marqueurs d'une voix en cours (depuis l'éditeur).
    func setMarkers(_ markers: [MarkerRT], for v: Voice) {
        markerQueue.async { v.markers = markers }
    }
}

func dbToLin(_ db: Double) -> Double { db <= -80 ? 0 : pow(10, db / 20) }
