// FaceLock - checks your face when you log in or unlock your Mac.
// If it doesn't recognize you, it covers every screen in white until the password is typed.
//
// Modes:
//   facelock --enroll [--profile NAME]      add a face scan to a profile (default: Rocco)
//   facelock --reset-face [--profile NAME]  delete that profile
//   facelock --set-password  choose the unlock password
//   facelock --grant-camera  ask macOS for camera permission
//   facelock --test-lock     show the lock screen once (Esc or password closes it)
//   facelock                 normal mode (started automatically at login)

import AVFoundation
import Vision
import AppKit
import CryptoKit
import CoreImage
import CoreML

// MARK: - Files

let home = FileManager.default.homeDirectoryForCurrentUser
let supportDir = home.appendingPathComponent("Library/Application Support/FaceLock")
// Old single-face files (moved into the "Rocco" profile automatically).
let legacySamplesURL = supportDir.appendingPathComponent("face_samples.dat")
let legacyThresholdURL = supportDir.appendingPathComponent("threshold.txt")
// Each face profile gets its own folder: profiles/<name>/face_samples.dat + threshold.txt
let profilesDir = supportDir.appendingPathComponent("profiles")
let firstProfileName = "Rocco"
let passwordURL = supportDir.appendingPathComponent("password.hash")
let disabledURL = supportDir.appendingPathComponent("disabled")
let intruderDir = supportDir.appendingPathComponent("Intruder Photos")   // exists = FaceLock switched off
let logURL = home.appendingPathComponent("Library/Logs/FaceLock.log")

let settingsURL = supportDir.appendingPathComponent("settings.json")
let neededMatches = 2

// Choices shown in the Settings window.
let intervalChoices: [(String, Double, Double)] = [
    ("Off", 0, 0),
    ("Every 2-5 minutes", 120, 300),
    ("Every 5-10 minutes", 300, 600),
    ("Every 10-20 minutes", 600, 1200),
    ("Every 20-40 minutes", 1200, 2400)
]
let strictnessChoices: [(String, Float)] = [("Relaxed", 1.08), ("Normal", 1.0), ("Strict", 0.92)]

// Cut-off for the face model: faces closer than this count as the same person.
// (Distance between two face embeddings of length 1: 0 = identical, ~1.41 = unrelated.)
let defaultCutoff: Float = 1.05

struct Settings: Codable {
    var checkInterval = 2      // index into intervalChoices
    var strictness = 1         // index into strictnessChoices
    var scanSeconds = 6.0
    var intruderPhotos: Bool? = nil   // nil = on (older settings files don't have it)
    var ownerName: String? = nil       // whose Mac this is (asked at install)

    var takePhotos: Bool { intruderPhotos ?? true }

    static func load() -> Settings {
        guard let data = try? Data(contentsOf: settingsURL),
              var s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        s.checkInterval = min(max(s.checkInterval, 0), intervalChoices.count - 1)
        s.strictness = min(max(s.strictness, 0), strictnessChoices.count - 1)
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: settingsURL) }
    }
}

func log(_ s: String) {
    print(s)
    let line = "\(Date()): \(s)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

func sha256(_ s: String) -> String {
    return SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

// A face "fingerprint" is a list of numbers, scaled to length 1.
typealias FacePrint = [Float]

func distance(_ a: FacePrint, _ b: FacePrint) -> Float {
    guard a.count == b.count, !a.isEmpty else { return .greatestFiniteMagnitude }
    var sum: Float = 0
    for i in 0..<a.count { let d = a[i] - b[i]; sum += d * d }
    return sum.squareRoot()
}

func normalized(_ v: FacePrint) -> FacePrint {
    let len = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return len > 0 ? v.map { $0 / len } : v
}

// File format: [Int32 vector length] then every vector's Floats, one after another.
func saveSamples(_ samples: [FacePrint], to url: URL) throws {
    guard let dim = samples.first?.count else { return }
    var data = Data()
    var d = Int32(dim)
    data.append(Data(bytes: &d, count: 4))
    for v in samples where v.count == dim {
        v.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
    }
    try data.write(to: url)
}

func loadSamples(from url: URL) -> [FacePrint] {
    guard let data = try? Data(contentsOf: url), data.count > 4 else { return [] }
    let dim = Int(data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    let body = data.dropFirst(4)
    guard dim > 0, body.count % (dim * 4) == 0 else { return [] }
    let floats: [Float] = body.withUnsafeBytes { raw in
        (0..<(raw.count / 4)).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
    }
    return stride(from: 0, to: floats.count, by: dim).map { Array(floats[$0..<($0 + dim)]) }
}

// MARK: - Face profiles

struct FaceProfile {
    let name: String
    let samples: [FacePrint]
    let threshold: Float
}

func cleanProfileName(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
    let kept = String(raw.unicodeScalars.filter { allowed.contains($0) })
    return kept.trimmingCharacters(in: .whitespaces)
}

func profileFolder(_ name: String) -> URL { profilesDir.appendingPathComponent(name) }
func profileSamplesURL(_ name: String) -> URL { profileFolder(name).appendingPathComponent("faces_v2.dat") }
func profileThresholdURL(_ name: String) -> URL { profileFolder(name).appendingPathComponent("threshold.txt") }

// Moves the original single face scan into the "Rocco" profile - no rescan needed.
func migrateLegacyFace() {
    let fm = FileManager.default
    guard fm.fileExists(atPath: legacySamplesURL.path) else { return }
    let dest = profileFolder(firstProfileName)
    if fm.fileExists(atPath: profileSamplesURL(firstProfileName).path) { return }
    do {
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        try fm.moveItem(at: legacySamplesURL, to: profileSamplesURL(firstProfileName))
        if fm.fileExists(atPath: legacyThresholdURL.path) {
            try fm.moveItem(at: legacyThresholdURL, to: profileThresholdURL(firstProfileName))
        }
        log("Moved your existing face scan into the \"\(firstProfileName)\" profile")
    } catch {
        log("Couldn't move the old face scan: \(error)")
    }
}

func profileNames() -> [String] {
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: profilesDir.path)) ?? [])
        .filter { FileManager.default.fileExists(atPath: profileSamplesURL($0).path) }
    // Rocco first, then the rest A-Z.
    let owner = Settings.load().ownerName ?? firstProfileName
    return names.sorted { a, b in
        if a == owner { return true }
        if b == owner { return false }
        return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
    }
}

func loadProfiles() -> [FaceProfile] {
    return profileNames().compactMap { name in
        let s = loadSamples(from: profileSamplesURL(name))
        guard !s.isEmpty,
              let t = try? String(contentsOf: profileThresholdURL(name), encoding: .utf8),
              let tv = Float(t.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return FaceProfile(name: name, samples: s, threshold: tv)
    }
}

// MARK: - Face recognition model

// A real face-recognition network (ArcFace / MobileFaceNet) converted to Core ML.
// It turns a lined-up 112x112 face into 512 numbers; the same person gives
// close numbers from different angles, different people give far-apart numbers.
let faceModel: VNCoreMLModel? = {
    let candidates = [
        Bundle.main.url(forResource: "FaceEmbed", withExtension: "mlmodelc"),
        URL(fileURLWithPath: "/Applications/FaceLock.app/Contents/Resources/FaceEmbed.mlmodelc")
    ].compactMap { $0 }
    for url in candidates where FileManager.default.fileExists(atPath: url.path) {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        if let m = try? MLModel(contentsOf: url, configuration: cfg), let v = try? VNCoreMLModel(for: m) {
            return v
        }
    }
    log("Face model missing - reinstall FaceLock")
    return nil
}()

// Where the eyes and mouth corners sit in the 112x112 picture the model expects
// (measured from the bottom-left, like Core Image).
let alignTemplate: [CGPoint] = [
    CGPoint(x: 38.2946, y: 112 - 51.6963),   // eye on the left of the picture
    CGPoint(x: 73.5318, y: 112 - 51.5014),   // eye on the right
    CGPoint(x: 41.5493, y: 112 - 92.3655),   // mouth corner, left
    CGPoint(x: 70.7299, y: 112 - 92.2041)    // mouth corner, right
]

// Rotation + scale + shift that moves the face's landmarks onto the template.
func alignTransform(_ src: [CGPoint]) -> CGAffineTransform {
    let n = CGFloat(src.count)
    let sm = CGPoint(x: src.map { $0.x }.reduce(0, +) / n, y: src.map { $0.y }.reduce(0, +) / n)
    let dm = CGPoint(x: alignTemplate.map { $0.x }.reduce(0, +) / n, y: alignTemplate.map { $0.y }.reduce(0, +) / n)
    var a: CGFloat = 0, b: CGFloat = 0, norm: CGFloat = 0
    for (p, q) in zip(src, alignTemplate) {
        let px = p.x - sm.x, py = p.y - sm.y
        let qx = q.x - dm.x, qy = q.y - dm.y
        a += px * qx + py * qy
        b += px * qy - py * qx
        norm += px * px + py * py
    }
    guard norm > 0 else { return .identity }
    let c = a / norm, s = b / norm
    let tx = dm.x - (c * sm.x - s * sm.y)
    let ty = dm.y - (s * sm.x + c * sm.y)
    return CGAffineTransform(a: c, b: s, c: -s, d: c, tx: tx, ty: ty)
}

// MARK: - Camera + face prints

final class FaceEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "facelock.frames")
    let sessionQueue = DispatchQueue(label: "facelock.session")
    let ciContext = CIContext()
    // Both callbacks are only touched on `queue`.
    var onPrint: ((CGRect?, FacePrint?) -> Void)?
    var onPreview: ((CVPixelBuffer, CGRect?, FacePrint?) -> Void)?
    var configured = false

    func configure() -> Bool {
        if configured { return true }
        session.sessionPreset = .vga640x480
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return false }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { return false }
        session.addOutput(output)
        configured = true
        return true
    }

    func start() { sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } } }
    func stop() { sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard onPrint != nil || onPreview != nil, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        currentBuffer = pb
        let (rect, fp) = analyze(pb)
        onPrint?(rect, fp)
        onPreview?(pb, rect, fp)
        currentBuffer = nil
    }

    // The frame being handled right now (only valid inside onPrint/onPreview).
    var currentBuffer: CVPixelBuffer?

    // A photo of the current frame, flipped like a selfie.
    func snapshot() -> CGImage? {
        guard let pb = currentBuffer else { return nil }
        let ci = CIImage(cvPixelBuffer: pb).oriented(.upMirrored)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    // Finds the biggest face in the frame. Returns where it is, and its face
    // "fingerprint" (none if the face is too small / far away or not clear enough).
    func analyze(_ pb: CVPixelBuffer) -> (CGRect?, FacePrint?) {
        let faceRequest = VNDetectFaceLandmarksRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([faceRequest])
        guard let faces = faceRequest.results,
              let face = faces.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height })
        else { return (nil, nil) }
        let box = face.boundingBox
        guard box.width > 0.12, let model = faceModel,
              let lm = face.landmarks, let le = lm.leftEye, let re = lm.rightEye, let lips = lm.outerLips
        else { return (box, nil) }

        let image = CIImage(cvPixelBuffer: pb)
        let size = image.extent.size
        func center(_ r: VNFaceLandmarkRegion2D) -> CGPoint {
            let pts = r.pointsInImage(imageSize: size)
            guard !pts.isEmpty else { return .zero }
            return CGPoint(x: pts.map { $0.x }.reduce(0, +) / CGFloat(pts.count),
                           y: pts.map { $0.y }.reduce(0, +) / CGFloat(pts.count))
        }
        let eyes = [center(le), center(re)].sorted { $0.x < $1.x }
        let lp = lips.pointsInImage(imageSize: size)
        guard let ml = lp.min(by: { $0.x < $1.x }), let mr = lp.max(by: { $0.x < $1.x }) else { return (box, nil) }

        // Line the face up (straighten, scale, centre) into a 112x112 picture.
        let t = alignTransform([eyes[0], eyes[1], ml, mr])
        let square = CGRect(x: 0, y: 0, width: 112, height: 112)
        let aligned = image.transformed(by: t).cropped(to: square)
        guard let crop = ciContext.createCGImage(aligned, from: square) else { return (box, nil) }

        let req = VNCoreMLRequest(model: model)
        req.imageCropAndScaleOption = .scaleFill
        try? VNImageRequestHandler(cgImage: crop, options: [:]).perform([req])
        guard let obs = req.results?.first as? VNCoreMLFeatureValueObservation,
              let arr = obs.featureValue.multiArrayValue else { return (box, nil) }
        let v: FacePrint = (0..<arr.count).map { Float(truncating: arr[$0]) }
        return (box, normalized(v))
    }
}

// MARK: - Setup modes

// In-depth face scan: several angles and distances, 15 shots each.
let enrollStages: [(String, String)] = [
    ("Front", "look straight at the camera"),
    ("Left", "turn your head a little to the left"),
    ("Right", "turn your head a little to the right"),
    ("Up", "tilt your chin up a bit"),
    ("Down", "tilt your chin down a bit"),
    ("Closer", "lean in toward the screen"),
    ("Farther", "lean back in your seat"),
    ("Expressions", "smile, talk, raise your eyebrows")
]
let shotsPerStage = 15

func enroll(profile: String) -> Never {
    try? FileManager.default.createDirectory(at: profileFolder(profile), withIntermediateDirectories: true)
    let engine = FaceEngine()
    let existing = loadSamples(from: profileSamplesURL(profile))
    var groups: [[FacePrint]] = []
    var current: [FacePrint] = []
    var stage = 0
    var resumeAt = Date.distantFuture
    var lastShot = Date.distantPast
    var lastHint = Date()

    func announce(_ i: Int) {
        print("\nStep \(i + 1) of \(enrollStages.count): \(enrollStages[i].0.uppercased())")
        print("  \(enrollStages[i].1.prefix(1).uppercased() + enrollStages[i].1.dropFirst()), and keep moving slowly.")
        print("  Starting in 3 seconds...")
        resumeAt = Date().addingTimeInterval(3)
        lastHint = resumeAt
    }

    AVCaptureDevice.requestAccess(for: .video) { ok in
        guard ok, engine.configure() else { print("Couldn't open the camera."); exit(1) }
        guard faceModel != nil else { print("The face model is missing - reinstall FaceLock."); exit(1) }
        if !existing.isEmpty { print("Adding to the \(existing.count) face samples you already saved.") }
        print("Face scan for profile \"\(profile)\": \(enrollStages.count) steps, about a minute. Follow the prompts.")
        engine.queue.sync {
            announce(0)
            engine.onPrint = { _, fp in
                let now = Date()
                guard now >= resumeAt else { return }
                guard let fp = fp else {
                    if now.timeIntervalSince(lastHint) > 5 && now.timeIntervalSince(lastShot) > 5 {
                        print("  Can't see your face - turn a little less, or get more light on your face.")
                        lastHint = now
                    }
                    return
                }
                guard now.timeIntervalSince(lastShot) > 0.25 else { return }
                lastShot = now
                current.append(fp)
                if current.count % 5 == 0 { print("  \(current.count)/\(shotsPerStage)") }
                if current.count >= shotsPerStage {
                    groups.append(current)
                    current = []
                    stage += 1
                    if stage >= enrollStages.count {
                        engine.onPrint = nil
                        engine.stop()
                        if !existing.isEmpty { groups.insert(existing, at: 0) }
                        finishEnroll(groups, profile: profile)
                    } else {
                        announce(stage)
                    }
                }
            }
        }
        engine.start()
    }
    dispatchMain()
}

// Works out how close a face has to be to count as you.
// Each shot is compared against the shots from the OTHER steps, so the match
// distance is set by how much your own face changes between angles.
func finishEnroll(_ groups: [[FacePrint]], profile: String) {
    let all = groups.flatMap { $0 }
    var nearest: [Float] = []
    for (gi, g) in groups.enumerated() {
        for s in g {
            var best = Float.greatestFiniteMagnitude
            for (gj, other) in groups.enumerated() where gj != gi {
                for o in other { best = min(best, distance(s, o)) }
            }
            if best < .greatestFiniteMagnitude { nearest.append(best) }
        }
    }
    guard !nearest.isEmpty else { print("Not enough data - run the scan again."); exit(1) }
    nearest.sort()
    let p75 = nearest[Int(Double(nearest.count - 1) * 0.75)]
    print("Angle-to-angle spread for this face: \(p75) (cut-off is \(defaultCutoff))")
    let threshold = defaultCutoff
    do {
        try saveSamples(all, to: profileSamplesURL(profile))
        try String(threshold).write(to: profileThresholdURL(profile), atomically: true, encoding: .utf8)
        print("\nSaved \"\(profile)\" (\(all.count) shots). Match threshold: \(threshold)")
        print("Tip: run the scan again in different lighting (daytime, night, lamp) to make it even better.")
        exit(0)
    } catch {
        print("Couldn't save: \(error)")
        exit(1)
    }
}

func setPassword() -> Never {
    try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
    guard let c1 = getpass("New FaceLock password (you won't see it as you type): ") else { exit(1) }
    let p1 = String(cString: c1)
    guard let c2 = getpass("Type it again: ") else { exit(1) }
    let p2 = String(cString: c2)
    guard !p1.isEmpty, p1 == p2 else { print("Passwords didn't match. Run it again."); exit(1) }
    do {
        try sha256(p1).write(to: passwordURL, atomically: true, encoding: .utf8)
        print("Password saved.")
        exit(0)
    } catch {
        print("Couldn't save the password: \(error)")
        exit(1)
    }
}

func grantCamera() -> Never {
    let done = DispatchSemaphore(value: 0)
    AVCaptureDevice.requestAccess(for: .video) { ok in
        log(ok ? "Camera allowed" : "Camera NOT allowed")
        done.signal()
    }
    done.wait()
    exit(0)
}

// MARK: - Lock screen app

// Lets a scroll view's content start at the top.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class FaceLockApp: NSObject, NSWindowDelegate {
    let engine = FaceEngine()
    var settings = Settings()
    var profiles: [FaceProfile] = []   // read on engine.queue, written via engine.queue.sync
    var strictness: Float = 1          // multiplier from the Strictness setting (read on engine.queue)
    var testMode = false
    var busy = false
    var locked = false
    var scanID = 0
    var screenLocked = false
    var checkTimer: Timer?
    var enabled = true
    var statusItem: NSStatusItem?
    var windows: [NSWindow] = []
    var field: NSSecureTextField?
    var message: NSTextField?

    // Settings window
    var settingsWindow: NSWindow?
    var previewOn = false
    var previewView: NSImageView?
    var previewLabel: NSTextField?
    var newPw1: NSSecureTextField?
    var newPw2: NSSecureTextField?
    var pwStatus: NSTextField?
    var profilePopup: NSPopUpButton?
    var photoCountLabel: NSTextField?
    var frameCount = 0

    // Intruder photos
    var pendingShot: CGImage?
    var grabbing = false
    var shotsThisLock = 0
    var lockPhotoView: NSImageView?
    var lockIconView: NSImageView?
    let ciContext = CIContext()

    // MARK: Loading

    func load() -> Bool {
        settings = Settings.load()
        migrateLegacyFace()
        profiles = loadProfiles()
        strictness = strictnessChoices[settings.strictness].1
        guard !profiles.isEmpty else { log("Setup problem: no saved face (run --enroll)"); return false }
        guard FileManager.default.fileExists(atPath: passwordURL.path) else {
            log("Setup problem: no password (run --set-password)"); return false
        }
        log("Loaded profiles: " + profiles.map { "\($0.name) (\($0.samples.count) shots)" }.joined(separator: ", "))
        return true
    }

    // Picks up new or changed profiles without restarting FaceLock.
    func reloadFace() {
        let p = loadProfiles()
        engine.queue.sync { self.profiles = p }
    }

    func applyStrictness() {
        let m = strictnessChoices[settings.strictness].1
        engine.queue.sync { self.strictness = m }
    }

    // Closest profile to this face. Runs on engine.queue.
    func bestMatch(_ fp: FacePrint) -> (name: String, distance: Float, cutoff: Float, isMatch: Bool)? {
        var best: (name: String, distance: Float, cutoff: Float, isMatch: Bool)? = nil
        for p in profiles {
            let d = p.samples.map { distance(fp, $0) }.min() ?? .greatestFiniteMagnitude
            let cut = p.threshold * strictness
            // Compare by how far under/over each profile's own cut-off the face is.
            if best == nil || d / cut < best!.distance / best!.cutoff {
                best = (p.name, d, cut, d < cut)
            }
        }
        return best
    }

    // Camera runs while a scan is happening or the live view is open.
    func updateCamera() {
        if busy || previewOn || grabbing {
            if engine.configure() { engine.start() }
        } else {
            engine.stop()
        }
    }

    // MARK: Scanning

    enum ScanKind: String { case login, unlock, routine, away, activity, manual }
    enum ScanResult { case recognized, stranger, noFace, cameraProblem }

    // "Away mode": a routine check found nobody at the Mac. Instead of locking,
    // FaceLock checks every minute, and checks straight away when someone types
    // or uses the mouse/trackpad. Typing with no face in view = lock.
    var awayMode = false
    var awayTimer: Timer?
    var activityTimer: Timer?
    let awayCheckEvery: Double = 60

    func scan(_ kind: ScanKind) {
        guard enabled, !busy, !locked else { return }
        reloadFace()
        guard !profiles.isEmpty else { log("No saved faces right now - skipping check (\(kind.rawValue))"); return }
        busy = true
        scanID += 1
        let id = scanID
        let limit = settings.scanSeconds
        log("Scanning (\(kind.rawValue))")

        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized, engine.configure() else {
            log("Camera unavailable - locking")
            finishScan(.cameraProblem, kind)
            return
        }

        let started = Date()
        var hits = 0
        var sawFace = false
        var bestText = "none"
        var matchedName = ""
        var strangerShot: CGImage? = nil
        var lastShot = Date.distantPast
        let wantPhotos = settings.takePhotos
        engine.queue.sync {
            engine.onPrint = { [weak self] _, fp in
                guard let self = self else { return }
                if let fp = fp {
                    sawFace = true
                    if let m = self.bestMatch(fp) {
                        bestText = "\(m.name) \(m.distance) / cut-off \(m.cutoff)"
                        if m.isMatch { hits += 1; matchedName = m.name }
                        else if wantPhotos && Date().timeIntervalSince(lastShot) > 0.7 {
                            strangerShot = self.engine.snapshot()
                            lastShot = Date()
                        }
                    }
                }
                if hits >= neededMatches {
                    self.engine.onPrint = nil
                    log("Recognized \(matchedName) (\(bestText))")
                    DispatchQueue.main.async { self.finishScan(.recognized, kind) }
                } else if Date().timeIntervalSince(started) > limit {
                    self.engine.onPrint = nil
                    if sawFace {
                        log("Someone else (closest: \(bestText))")
                        let shot = strangerShot ?? (wantPhotos ? self.engine.snapshot() : nil)
                        DispatchQueue.main.async { self.pendingShot = shot; self.finishScan(.stranger, kind) }
                    } else {
                        log("No face in view")
                        let shot = wantPhotos ? self.engine.snapshot() : nil
                        DispatchQueue.main.async { self.pendingShot = shot; self.finishScan(.noFace, kind) }
                    }
                }
            }
        }
        updateCamera()

        // Backstop in case the camera never sends a frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + limit + 6) {
            guard self.busy, self.scanID == id else { return }
            self.engine.queue.sync { self.engine.onPrint = nil }
            log("Camera gave no frames - locking")
            self.finishScan(.cameraProblem, kind)
        }
    }

    func finishScan(_ result: ScanResult, _ kind: ScanKind) {
        let shot = pendingShot
        pendingShot = nil
        guard busy else { return }
        busy = false
        updateCamera()
        switch result {
        case .recognized:
            if awayMode { log("You're back - leaving away mode") }
            leaveAwayMode()
            scheduleNextCheck()
        case .noFace where kind == .routine || kind == .away:
            // Nobody at the Mac - don't lock, just keep a closer eye on it.
            enterAwayMode()
        default:
            // Someone else, camera trouble, or typing/unlocking with no face in view.
            leaveAwayMode()
            showLock(photo: shot)
            if let shot = shot {
                saveIntruder(shot, reason: result == .stranger ? "unknown face" : "no face")
            }
        }
    }

    func enterAwayMode() {
        if !awayMode { log("Nobody there - away mode: checking every minute and on any typing") }
        awayMode = true
        pauseChecks()
        awayTimer?.invalidate()
        awayTimer = Timer.scheduledTimer(withTimeInterval: awayCheckEvery, repeats: false) { [weak self] _ in
            guard let self = self, self.awayMode else { return }
            if self.screenLocked || self.locked || self.busy || self.settingsWindow != nil {
                self.enterAwayMode()   // try again in a minute
            } else {
                self.scan(.away)
            }
        }
        startActivityWatch()
    }

    func leaveAwayMode() {
        awayMode = false
        awayTimer?.invalidate()
        awayTimer = nil
        activityTimer?.invalidate()
        activityTimer = nil
    }

    // Seconds since the last real key press, click, scroll or mouse/trackpad movement.
    // (Reading this doesn't need any extra permissions.)
    func secondsSinceInput() -> Double {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]
        return types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
    }

    func startActivityWatch() {
        guard activityTimer == nil else { return }
        activityTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self, self.awayMode, !self.busy, !self.locked, !self.screenLocked else { return }
            if self.secondsSinceInput() < 1.5 {
                log("Someone's using the Mac - checking now")
                self.scan(.activity)
            }
        }
    }

    // Re-check every few minutes in case you walked away and left the Mac open.
    func scheduleNextCheck() {
        checkTimer?.invalidate()
        checkTimer = nil
        let choice = intervalChoices[settings.checkInterval]
        guard enabled, !awayMode, choice.1 > 0 else { return }
        let wait = Double.random(in: choice.1...choice.2)
        checkTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            self?.periodicCheck()
        }
    }

    func periodicCheck() {
        guard enabled else { return }
        // Skip while the Mac's own lock screen is up, the settings are open, or FaceLock is busy/locked.
        guard !screenLocked, !locked, !busy, settingsWindow == nil else { scheduleNextCheck(); return }
        scan(.routine)
    }

    func pauseChecks() {
        checkTimer?.invalidate()
        checkTimer = nil
    }

    // MARK: Lock screen

    func showLock(photo: CGImage? = nil) {
        guard !locked else { return }
        settingsWindow?.close()
        locked = true
        shotsThisLock = 0
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        for (i, screen) in NSScreen.screens.enumerated() {
            let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.setFrame(screen.frame, display: true)
            w.appearance = NSAppearance(named: .darkAqua)
            w.backgroundColor = .black
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            w.isReleasedWhenClosed = false
            if let v = w.contentView { decorate(v, withPassword: i == 0, photo: i == 0 ? photo : nil) }
            w.orderFrontRegardless()
            windows.append(w)
        }
        guard let main = windows.first, let f = field else { return }
        main.makeKeyAndOrderFront(nil)
        main.makeFirstResponder(f)

        if !testMode {
            NSApp.presentationOptions = [.hideDock, .hideMenuBar, .disableProcessSwitching,
                                         .disableForceQuit, .disableSessionTermination, .disableHideApplication]
        }
        log(testMode ? "Showing test lock" : "Locked")
        // Test mode: show what the intruder photo looks like (not saved).
        if testMode && settings.takePhotos { grabPhoto { img in if let img = img { self.showLockPhoto(img) } } }
    }

    // The lock screen: plain black, small lock, "ACCESS DENIED" - a little dramatic, no sound.
    func decorate(_ view: NSView, withPassword: Bool, photo: CGImage? = nil) {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        let bg = gradientLayer(NSColor(calibratedRed: 0.07, green: 0.06, blue: 0.16, alpha: 1), .black)
        bg.frame = view.bounds
        view.layer?.addSublayer(bg)

        var items: [NSView] = []

        let cfg = NSImage.SymbolConfiguration(pointSize: 60, weight: .regular)
        var icon: NSImageView? = nil
        if let sym = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            let iv = NSImageView(image: sym)
            iv.contentTintColor = .white
            items.append(iv)
            icon = iv
        }

        if withPassword {
            // The intruder's photo (hidden until there is one).
            let pv = NSImageView()
            pv.imageScaling = .scaleProportionallyUpOrDown
            pv.wantsLayer = true
            pv.layer?.cornerRadius = 12
            pv.layer?.masksToBounds = true
            pv.layer?.borderWidth = 3
            pv.layer?.borderColor = NSColor(calibratedRed: 0.9, green: 0.2, blue: 0.2, alpha: 1).cgColor
            pv.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                pv.widthAnchor.constraint(equalToConstant: 360),
                pv.heightAnchor.constraint(equalToConstant: 270)
            ])
            pv.isHidden = true
            items.append(pv)
            lockPhotoView = pv
            lockIconView = icon
            if let photo = photo { showLockPhoto(photo) }
        }

        let title = NSTextField(labelWithString: "")
        title.attributedStringValue = NSAttributedString(string: "ACCESS DENIED", attributes: [
            .font: NSFont.systemFont(ofSize: 40, weight: .heavy),
            .foregroundColor: brandRed,
            .kern: 8
        ])
        title.alignment = .center
        items.append(title)

        let sub = NSTextField(labelWithString: "Face not recognized. This Mac is locked.")
        sub.font = .systemFont(ofSize: 20, weight: .regular)
        sub.textColor = NSColor(white: 0.7, alpha: 1)
        sub.alignment = .center
        items.append(sub)

        var pwField: NSSecureTextField? = nil
        if withPassword {
            let f = NSSecureTextField(frame: .zero)
            f.placeholderString = "Enter password to unlock"
            f.font = .systemFont(ofSize: 20)
            f.bezelStyle = .roundedBezel
            f.focusRingType = .none
            f.alignment = .center
            f.target = self
            f.action = #selector(submit)
            f.wantsLayer = true
            items.append(f)
            pwField = f

            let m = NSTextField(labelWithString: testMode ? "Test mode - Esc also closes this" : " ")
            m.font = .systemFont(ofSize: 18, weight: .semibold)
            m.textColor = .systemRed
            m.alignment = .center
            items.append(m)
            field = f
            message = m
        }

        let stack = NSStackView(views: items)
        stack.orientation = .vertical
        stack.spacing = 22
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        var constraints = [
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ]
        if let f = pwField { constraints.append(f.widthAnchor.constraint(equalToConstant: 340)) }

        // Small "Protected by FaceLock" badge at the bottom.
        let badgeIcon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        badgeIcon.translatesAutoresizingMaskIntoConstraints = false
        let badge = row([badgeIcon, label("Protected by FaceLock", size: 13, weight: .medium,
                                          color: NSColor(white: 0.5, alpha: 1))])
        badge.spacing = 8
        badge.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(badge)
        constraints += [
            badgeIcon.widthAnchor.constraint(equalToConstant: 22),
            badgeIcon.heightAnchor.constraint(equalToConstant: 22),
            badge.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            badge.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -36)
        ]
        NSLayoutConstraint.activate(constraints)
    }

    // MARK: Intruder photos

    func showLockPhoto(_ img: CGImage) {
        lockPhotoView?.image = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
        lockPhotoView?.isHidden = false
        lockIconView?.isHidden = true
    }

    // Turns the camera on just long enough for one photo.
    func grabPhoto(_ done: @escaping (CGImage?) -> Void) {
        guard !grabbing, !busy, AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              engine.configure() else { done(nil); return }
        grabbing = true
        var frames = 0
        engine.queue.sync {
            engine.onPrint = { [weak self] _, _ in
                guard let self = self else { return }
                frames += 1
                if frames < 8 { return }   // give the camera a moment to adjust its brightness
                let img = self.engine.snapshot()
                self.engine.onPrint = nil
                DispatchQueue.main.async {
                    guard self.grabbing else { return }
                    self.grabbing = false
                    self.updateCamera()
                    done(img)
                }
            }
        }
        updateCamera()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            guard self.grabbing else { return }
            self.engine.queue.sync { self.engine.onPrint = nil }
            self.grabbing = false
            self.updateCamera()
            done(nil)
        }
    }

    func saveIntruder(_ img: CGImage, reason: String) {
        try? FileManager.default.createDirectory(at: intruderDir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm-ss-SSS"
        let url = intruderDir.appendingPathComponent("\(f.string(from: Date())) \(reason).jpg")
        let rep = NSBitmapImageRep(cgImage: img)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return }
        do {
            try data.write(to: url)
            shotsThisLock += 1
            log("Intruder photo saved: \(url.lastPathComponent)")
            photoCountLabel?.stringValue = photoCountText()
        } catch {
            log("Couldn't save intruder photo: \(error)")
        }
    }

    func photoCountText() -> String {
        let n = ((try? FileManager.default.contentsOfDirectory(atPath: intruderDir.path)) ?? [])
            .filter { $0.hasSuffix(".jpg") }.count
        return n == 1 ? "1 photo saved" : "\(n) photos saved"
    }

    func shakeField() {
        guard let f = field else { return }
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [-14, 14, -10, 10, -6, 6, 0]
        shake.duration = 0.4
        f.layer?.add(shake, forKey: "shake")
    }

    func passwordMatches(_ typed: String) -> Bool {
        let stored = (try? String(contentsOf: passwordURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // If the password file is missing, let you in rather than trap you.
        return stored.isEmpty || sha256(typed) == stored
    }

    // Asks for the FaceLock password. nil = cancelled, true = right, false = wrong.
    func askPassword(title: String, info: String, button: String) -> Bool? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = input
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return passwordMatches(input.stringValue)
    }

    @objc func submit() {
        guard let f = field else { return }
        if passwordMatches(f.stringValue) {
            unlock()
        } else {
            f.stringValue = ""
            message?.stringValue = "WRONG PASSWORD"
            shakeField()
            log("Wrong password attempt")
            if settings.takePhotos {
                grabPhoto { img in
                    guard let img = img, self.locked else { return }
                    self.showLockPhoto(img)
                    if !self.testMode { self.saveIntruder(img, reason: "wrong password") }
                }
            }
        }
    }

    func unlock() {
        field = nil
        message = nil
        log("Unlocked with password")

        // Swap the lock screen for "Welcome back, Rocco", then fade it away.
        for (i, w) in windows.enumerated() {
            guard let v = w.contentView else { continue }
            v.subviews.forEach { $0.removeFromSuperview() }
            if i == 0 { showWelcome(in: v) }
        }

        lockPhotoView = nil
        lockIconView = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + (shotsThisLock > 0 ? 3.5 : 1.5)) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.5
                for w in self.windows { w.animator().alphaValue = 0 }
            }, completionHandler: {
                NSApp.presentationOptions = []
                for w in self.windows { w.orderOut(nil) }
                self.windows.removeAll()
                self.locked = false
                NSApp.setActivationPolicy(.accessory)
                if self.testMode { exit(0) }
                self.scheduleNextCheck()
            })
        }
    }

    func showWelcome(in view: NSView) {
        var items: [NSView] = []
        let logo = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.widthAnchor.constraint(equalToConstant: 110).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 110).isActive = true
        items.append(logo)
        let name = ownerName()
        let hello = NSTextField(labelWithString: name.isEmpty ? "Welcome back" : "Welcome back, \(name)")
        hello.font = .systemFont(ofSize: 42, weight: .bold)
        hello.textColor = .white
        hello.alignment = .center
        items.append(hello)
        if shotsThisLock > 0 {
            let n = shotsThisLock
            let warn = NSTextField(labelWithString: "\(n) photo\(n == 1 ? "" : "s") taken while your Mac was locked. See Settings > Intruder photos.")
            warn.font = .systemFont(ofSize: 18, weight: .medium)
            warn.textColor = NSColor(calibratedRed: 1, green: 0.75, blue: 0.3, alpha: 1)
            warn.alignment = .center
            items.append(warn)
        }

        let stack = NSStackView(views: items)
        stack.orientation = .vertical
        stack.spacing = 22
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    // MARK: Menu bar

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        refreshMenu()
    }

    func refreshMenu() {
        guard let item = statusItem else { return }
        let symbol = enabled ? "lock.fill" : "lock.open"
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "FaceLock")
        img?.isTemplate = true
        item.button?.image = img

        let menu = NSMenu()
        let status = NSMenuItem(title: enabled ? "FaceLock is ON" : "FaceLock is OFF", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(NSMenuItem.separator())
        if enabled {
            let off = NSMenuItem(title: "Turn Off…", action: #selector(turnOff), keyEquivalent: "")
            off.target = self
            menu.addItem(off)
            let now = NSMenuItem(title: "Check My Face Now", action: #selector(checkNow), keyEquivalent: "")
            now.target = self
            menu.addItem(now)
        } else {
            let on = NSMenuItem(title: "Turn On", action: #selector(turnOn), keyEquivalent: "")
            on.target = self
            menu.addItem(on)
        }
        menu.addItem(NSMenuItem.separator())
        let set = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: "")
        set.target = self
        menu.addItem(set)
        item.menu = menu
    }

    @objc func turnOn() {
        enabled = true
        try? FileManager.default.removeItem(at: disabledURL)
        log("Turned ON")
        refreshMenu()
        scheduleNextCheck()
    }

    // Turning it off needs the password, so whoever finds your Mac open can't just switch it off.
    @objc func turnOff() {
        guard let ok = askPassword(title: "Turn off FaceLock?",
                                   info: "Enter your FaceLock password. It stays off until you turn it back on from this menu.",
                                   button: "Turn Off") else { return }
        if ok {
            enabled = false
            pauseChecks()
            leaveAwayMode()
            FileManager.default.createFile(atPath: disabledURL.path, contents: Data())
            log("Turned OFF")
            refreshMenu()
        } else {
            log("Wrong password trying to turn off - locking")
            showLock()
        }
    }

    @objc func checkNow() {
        scan(.manual)
    }

    // MARK: Settings window (password protected)

    @objc func openSettings() {
        if let w = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }
        guard let ok = askPassword(title: "Open FaceLock Settings",
                                   info: "Enter your FaceLock password.", button: "Open") else { return }
        guard ok else {
            log("Wrong password opening settings - locking")
            showLock()
            return
        }
        buildSettingsWindow()
    }

    // Whose Mac this is: the name given at install, else the first profile.
    func ownerName() -> String {
        if let n = settings.ownerName, !n.isEmpty { return n }
        return profileNames().first ?? ""
    }

    // MARK: Style

    let brandCyan = NSColor(calibratedRed: 0.24, green: 0.88, blue: 1.0, alpha: 1)
    let brandRed = NSColor(calibratedRed: 1.0, green: 0.32, blue: 0.32, alpha: 1)
    let brandTop = NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.19, alpha: 1)
    let brandBottom = NSColor(calibratedRed: 0.09, green: 0.07, blue: 0.22, alpha: 1)

    func gradientLayer(_ top: NSColor, _ bottom: NSColor) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.colors = [top.cgColor, bottom.cgColor]
        g.startPoint = CGPoint(x: 0.5, y: 1)
        g.endPoint = CGPoint(x: 0.5, y: 0)
        g.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        return g
    }

    func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
               color: NSColor = NSColor(white: 0.85, alpha: 1)) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        return l
    }

    func note(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: 12)
        l.textColor = NSColor(white: 0.6, alpha: 1)
        l.preferredMaxLayoutWidth = 440
        return l
    }

    func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views)
        r.orientation = .horizontal
        r.spacing = 10
        r.alignment = .centerY
        return r
    }

    func pill(_ text: String, _ color: NSColor) -> NSView {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11, weight: .bold)
        l.textColor = .white
        l.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = color.cgColor
        v.layer?.cornerRadius = 9
        v.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 9),
            l.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -9),
            l.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            v.heightAnchor.constraint(equalToConstant: 18)
        ])
        return v
    }

    func primary(_ b: NSButton) -> NSButton {
        b.bezelColor = brandCyan.withAlphaComponent(0.75)
        b.keyEquivalent = ""
        return b
    }

    // A rounded "card" with an icon + title, holding a section of settings.
    func card(_ title: String, _ symbol: String, _ views: [NSView]) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
        box.layer?.cornerRadius = 14
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor(white: 1, alpha: 0.09).cgColor
        box.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        if let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)) {
            icon.image = sym
        }
        icon.contentTintColor = brandCyan
        let head = row([icon, label(title, size: 15, weight: .semibold, color: .white)])

        let inner = NSStackView(views: [head] + views)
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 10
        inner.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 16),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -16),
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            inner.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -16)
        ])
        return box
    }

    func buildSettingsWindow() {
        reloadFace()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 780),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "FaceLock"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = brandTop
        w.isReleasedWhenClosed = false
        w.delegate = self

        // Header: logo, name, on/off
        let logo = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        logo.translatesAutoresizingMaskIntoConstraints = false
        let titleCol = NSStackView(views: [
            label("FaceLock", size: 26, weight: .bold, color: .white),
            label(ownerName().isEmpty ? "Protecting this Mac" : "Protecting \(ownerName())'s Mac",
                  size: 13, color: NSColor(white: 0.65, alpha: 1))
        ])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2
        let status = pill(enabled ? "ON" : "OFF", enabled ? NSColor.systemGreen.withAlphaComponent(0.85) : NSColor(white: 0.4, alpha: 1))
        let hero = row([logo, titleCol, status])
        hero.spacing = 14

        // Live view
        let pv = NSImageView()
        pv.imageScaling = .scaleProportionallyUpOrDown
        pv.wantsLayer = true
        pv.layer?.backgroundColor = NSColor.black.cgColor
        pv.layer?.cornerRadius = 10
        pv.layer?.masksToBounds = true
        pv.translatesAutoresizingMaskIntoConstraints = false
        let pl = NSTextField(labelWithString: "Starting camera…")
        pl.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        previewView = pv
        previewLabel = pl

        // Password
        let p1 = NSSecureTextField()
        p1.placeholderString = "New password"
        p1.bezelStyle = .roundedBezel
        let p2 = NSSecureTextField()
        p2.placeholderString = "Type it again"
        p2.bezelStyle = .roundedBezel
        let saveBtn = primary(NSButton(title: "Save Password", target: self, action: #selector(savePassword)))
        let ps = NSTextField(labelWithString: "")
        ps.font = .systemFont(ofSize: 12, weight: .semibold)
        newPw1 = p1
        newPw2 = p2
        pwStatus = ps

        // Checks
        let interval = NSPopUpButton()
        interval.addItems(withTitles: intervalChoices.map { $0.0 })
        interval.selectItem(at: settings.checkInterval)
        interval.target = self
        interval.action = #selector(intervalChanged(_:))

        let strict = NSSegmentedControl(labels: strictnessChoices.map { $0.0 }, trackingMode: .selectOne,
                                        target: self, action: #selector(strictnessChanged(_:)))
        strict.selectedSegment = settings.strictness

        let scanTime = NSPopUpButton()
        let scanTimes: [Double] = [4, 6, 8, 10]
        scanTime.addItems(withTitles: scanTimes.map { "\(Int($0)) seconds" })
        scanTime.selectItem(at: scanTimes.firstIndex(of: settings.scanSeconds) ?? 1)
        scanTime.target = self
        scanTime.action = #selector(scanTimeChanged(_:))

        // Intruder photos
        let photoToggle = NSSwitch()
        photoToggle.state = settings.takePhotos ? .on : .off
        photoToggle.target = self
        photoToggle.action = #selector(photoSwitchChanged(_:))
        let pc = label(photoCountText(), color: NSColor(white: 0.7, alpha: 1))
        photoCountLabel = pc
        let openPhotos = NSButton(title: "Open Folder", target: self, action: #selector(openIntruderFolder))
        let deletePhotos = NSButton(title: "Delete All…", target: self, action: #selector(deleteIntruderPhotos))

        // Face profiles
        let pp = NSPopUpButton()
        profilePopup = pp
        fillProfilePopup()
        let newBtn = primary(NSButton(title: "New Profile…", target: self, action: #selector(newProfile)))
        let addBtn = NSButton(title: "Add a Scan", target: self, action: #selector(addFaceScan))
        let redoBtn = NSButton(title: "Redo From Scratch…", target: self, action: #selector(redoFaceScan))
        let delBtn = NSButton(title: "Delete…", target: self, action: #selector(deleteProfile))

        let cards: [NSView] = [
            card("Live face scan", "camera.viewfinder", [
                pv, pl,
                note("Green box = recognized. Red = no match. Numbers show how close the face is vs. the cut-off (lower is closer).")
            ]),
            card("Face checks", "clock.arrow.circlepath", [
                row([label("Re-check while the Mac is open"), interval]),
                row([label("Strictness"), strict]),
                row([label("Each check looks for"), scanTime]),
                note("Relaxed recognizes you more easily. Strict is harder to fool but may miss you in bad lighting."),
                note("If a check finds nobody at the Mac, it doesn't lock. It checks every minute instead, and right away if anyone types. Typing with no face in view locks it.")
            ]),
            card("Face profiles", "person.2.fill", [
                row([pp, newBtn]),
                row([addBtn, redoBtn, delBtn]),
                note("Any profile's face is allowed in. Scans open in Terminal and walk you through it. Extra scans in different lighting make a profile better.")
            ]),
            card("Intruder photos", "camera.fill", [
                row([photoToggle, label("Take a photo when FaceLock locks", color: .white)]),
                row([pc, openPhotos, deletePhotos]),
                note("The photo shows on the lock screen and gets saved. Wrong passwords take a photo too.")
            ]),
            card("Password", "key.fill", [
                row([p1, p2]),
                row([saveBtn, ps])
            ])
        ]

        let stack = NSStackView(views: [hero] + cards)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 40, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Background gradient + everything in a scroll view so it fits on any screen.
        let content = w.contentView!
        content.wantsLayer = true
        content.layer?.addSublayer(gradientLayer(brandTop, brandBottom))
        content.layer?.sublayers?.first?.frame = content.bounds

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.documentView = doc
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        var cons: [NSLayoutConstraint] = [
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            logo.widthAnchor.constraint(equalToConstant: 64),
            logo.heightAnchor.constraint(equalToConstant: 64),
            pv.widthAnchor.constraint(equalToConstant: 468),
            pv.heightAnchor.constraint(equalToConstant: 351),
            p1.widthAnchor.constraint(equalToConstant: 200),
            p2.widthAnchor.constraint(equalToConstant: 200)
        ]
        for c in cards { cons.append(c.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40)) }
        NSLayoutConstraint.activate(cons)

        stack.layoutSubtreeIfNeeded()
        let fullHeight = stack.fittingSize.height
        let screenHeight = (NSScreen.main?.visibleFrame.height ?? 800) - 60
        w.setContentSize(NSSize(width: 540, height: min(fullHeight, screenHeight)))
        w.contentMinSize = NSSize(width: 540, height: 300)
        w.contentMaxSize = NSSize(width: 540, height: fullHeight)
        content.layer?.sublayers?.first?.frame = content.bounds
        settingsWindow = w
        w.center()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        startPreview()
        log("Settings opened")
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === settingsWindow else { return }
        stopPreview()
        settingsWindow = nil
        previewView = nil
        previewLabel = nil
        newPw1 = nil
        newPw2 = nil
        pwStatus = nil
        profilePopup = nil
        photoCountLabel = nil
        log("Settings closed")
    }

    // MARK: Live view

    func startPreview() {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized, engine.configure() else {
            previewLabel?.stringValue = "Camera not available"
            return
        }
        previewOn = true
        engine.queue.sync {
            engine.onPreview = { [weak self] pb, rect, fp in self?.renderPreview(pb, rect, fp) }
        }
        updateCamera()
    }

    func stopPreview() {
        previewOn = false
        engine.queue.sync { engine.onPreview = nil }
        updateCamera()
    }

    // Runs on engine.queue.
    func renderPreview(_ pb: CVPixelBuffer, _ rect: CGRect?, _ fp: FacePrint?) {
        frameCount += 1
        if frameCount % 2 != 0 { return }   // ~15 fps is plenty

        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
        let w = cg.width, h = cg.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        // Mirror it so it moves like a mirror.
        ctx.saveGState()
        ctx.translateBy(x: CGFloat(w), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()

        var text = "No face found"
        var color = NSColor.secondaryLabelColor
        if let r = rect {
            if let fp = fp, let m = bestMatch(fp) {
                color = m.isMatch ? NSColor.systemGreen : NSColor.systemRed
                text = (m.isMatch ? "MATCH - \(m.name)" : "NO MATCH (closest: \(m.name))")
                    + String(format: "   %.3f / cut-off %.3f", m.distance, m.cutoff)
            } else {
                color = NSColor.systemOrange
                text = "Face too far away - move closer"
            }
            let box = CGRect(x: (1 - r.maxX) * CGFloat(w), y: r.minY * CGFloat(h),
                             width: r.width * CGFloat(w), height: r.height * CGFloat(h))
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(4)
            ctx.stroke(box)
        }

        guard let out = ctx.makeImage() else { return }
        let img = NSImage(cgImage: out, size: NSSize(width: w, height: h))
        DispatchQueue.main.async {
            self.previewView?.image = img
            self.previewLabel?.stringValue = text
            self.previewLabel?.textColor = color
        }
    }

    // MARK: Settings actions

    @objc func savePassword() {
        let a = newPw1?.stringValue ?? ""
        let b = newPw2?.stringValue ?? ""
        guard !a.isEmpty else {
            pwStatus?.textColor = .systemRed
            pwStatus?.stringValue = "Type a new password first"
            return
        }
        guard a == b else {
            pwStatus?.textColor = .systemRed
            pwStatus?.stringValue = "Passwords don't match"
            return
        }
        do {
            try sha256(a).write(to: passwordURL, atomically: true, encoding: .utf8)
            newPw1?.stringValue = ""
            newPw2?.stringValue = ""
            pwStatus?.textColor = .systemGreen
            pwStatus?.stringValue = "Password changed"
            log("Password changed")
        } catch {
            pwStatus?.textColor = .systemRed
            pwStatus?.stringValue = "Couldn't save it"
        }
    }

    @objc func intervalChanged(_ sender: NSPopUpButton) {
        settings.checkInterval = sender.indexOfSelectedItem
        settings.save()
        log("Re-check set to \(intervalChoices[settings.checkInterval].0)")
        scheduleNextCheck()
    }

    @objc func strictnessChanged(_ sender: NSSegmentedControl) {
        settings.strictness = sender.selectedSegment
        settings.save()
        applyStrictness()
        log("Strictness set to \(strictnessChoices[settings.strictness].0)")
    }

    @objc func scanTimeChanged(_ sender: NSPopUpButton) {
        let times: [Double] = [4, 6, 8, 10]
        settings.scanSeconds = times[max(0, min(sender.indexOfSelectedItem, times.count - 1))]
        settings.save()
        log("Scan time set to \(Int(settings.scanSeconds))s")
    }

    var binaryPath: String {
        return Bundle.main.executablePath ?? "/Applications/FaceLock.app/Contents/MacOS/facelock"
    }

    func runInTerminal(_ command: String) {
        settingsWindow?.close()   // frees the camera for the scan
        let script = """
        tell application "Terminal"
            activate
            do script "\(command)"
        end tell
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()
    }

    func fillProfilePopup() {
        guard let pp = profilePopup else { return }
        let keep = selectedProfile
        pp.removeAllItems()
        for p in profiles {
            pp.addItem(withTitle: "\(p.name)  (\(p.samples.count) shots)")
            pp.lastItem?.representedObject = p.name
        }
        if let k = keep, let idx = profiles.firstIndex(where: { $0.name == k }) { pp.selectItem(at: idx) }
    }

    var selectedProfile: String? {
        return profilePopup?.selectedItem?.representedObject as? String
    }

    func quoted(_ name: String) -> String { "'\(name)'" }   // names are already cleaned to letters/numbers/spaces

    func simpleAlert(_ title: String, _ info: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.runModal()
    }

    @objc func photoSwitchChanged(_ sender: NSSwitch) {
        settings.intruderPhotos = (sender.state == .on)
        settings.save()
        log("Intruder photos \(settings.takePhotos ? "on" : "off")")
    }

    @objc func openIntruderFolder() {
        try? FileManager.default.createDirectory(at: intruderDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(intruderDir)
    }

    @objc func deleteIntruderPhotos() {
        let alert = NSAlert()
        alert.messageText = "Delete all intruder photos?"
        alert.addButton(withTitle: "Delete All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: intruderDir.path)) ?? []
        for f in files where f.hasSuffix(".jpg") {
            try? FileManager.default.removeItem(at: intruderDir.appendingPathComponent(f))
        }
        photoCountLabel?.stringValue = photoCountText()
        log("Deleted intruder photos")
    }

    @objc func newProfile() {
        let alert = NSAlert()
        alert.messageText = "New face profile"
        alert.informativeText = "Give it a name (letters, numbers and spaces). Then Terminal walks that person through a face scan."
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.placeholderString = "Name"
        alert.accessoryView = input
        alert.addButton(withTitle: "Start Scan")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = cleanProfileName(input.stringValue)
        guard !name.isEmpty else { simpleAlert("No name", "Type a name for the profile."); return }
        if profileNames().contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            simpleAlert("\(name) already exists", "Pick that profile and use Add a Scan instead.")
            return
        }
        log("Creating profile \(name)")
        runInTerminal("'\(binaryPath)' --enroll --profile \(quoted(name))")
    }

    @objc func addFaceScan() {
        guard let name = selectedProfile else { return }
        log("Adding a scan to \(name)")
        runInTerminal("'\(binaryPath)' --enroll --profile \(quoted(name))")
    }

    @objc func redoFaceScan() {
        guard let name = selectedProfile else { return }
        let alert = NSAlert()
        alert.messageText = "Redo \(name)'s face scan from scratch?"
        alert.informativeText = "This deletes all of \(name)'s saved scans and starts a new one."
        alert.addButton(withTitle: "Redo Scan")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        log("Redoing \(name) from scratch")
        runInTerminal("'\(binaryPath)' --reset-face --profile \(quoted(name)) && '\(binaryPath)' --enroll --profile \(quoted(name))")
    }

    @objc func deleteProfile() {
        guard let name = selectedProfile else { return }
        guard profiles.count > 1 else {
            simpleAlert("Can't delete the last profile", "FaceLock needs at least one face. Use Redo From Scratch instead.")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Delete the \(name) profile?"
        alert.informativeText = "\(name)'s face won't be recognized anymore."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.removeItem(at: profileFolder(name))
        log("Deleted profile \(name)")
        reloadFace()
        fillProfilePopup()
    }
}

// MARK: - Start

let args = CommandLine.arguments
migrateLegacyFace()
var profileArg = Settings.load().ownerName ?? firstProfileName
if let i = args.firstIndex(of: "--profile"), i + 1 < args.count {
    let cleaned = cleanProfileName(args[i + 1])
    if !cleaned.isEmpty { profileArg = cleaned }
}
if let i = args.firstIndex(of: "--set-name"), i + 1 < args.count {
    let name = cleanProfileName(args[i + 1])
    var st = Settings.load()
    st.ownerName = name.isEmpty ? nil : name
    try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
    st.save()
    print(name.isEmpty ? "Name cleared." : "Name set to \(name).")
    exit(0)
}
if args.contains("--enroll") { enroll(profile: profileArg) }
if args.contains("--set-password") { setPassword() }
if args.contains("--grant-camera") { grantCamera() }
if args.contains("--reset-face") {
    try? FileManager.default.removeItem(at: profileFolder(profileArg))
    print("Profile \"\(profileArg)\" removed.")
    exit(0)
}

if args.contains("--check-setup") { exit(FaceLockApp().load() ? 0 : 1) }
if args.contains("--needs-scan") { exit(loadProfiles().isEmpty ? 0 : 1) }
if args.contains("--check-model") { exit(faceModel != nil ? 0 : 1) }

let app = NSApplication.shared
let faceLock = FaceLockApp()
faceLock.testMode = args.contains("--test-lock")

guard faceLock.load() else {
    log("FaceLock isn't set up yet (run --enroll and --set-password first). Exiting.")
    exit(0)
}

app.setActivationPolicy(.accessory)
faceLock.enabled = !FileManager.default.fileExists(atPath: disabledURL.path)
if !faceLock.testMode { faceLock.setupMenuBar() }

if faceLock.testMode {
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        if event.keyCode == 53 { exit(0) }   // Esc
        return event
    }
}

DistributedNotificationCenter.default().addObserver(
    forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
) { _ in
    faceLock.screenLocked = false
    faceLock.scan(.unlock)
}

DistributedNotificationCenter.default().addObserver(
    forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
) { _ in
    faceLock.screenLocked = true
    faceLock.pauseChecks()
    faceLock.leaveAwayMode()
}

NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
) { _ in
    faceLock.pauseChecks()
    faceLock.leaveAwayMode()
}

DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
    if faceLock.testMode { faceLock.showLock() } else { faceLock.scan(.login) }
}

app.run()
