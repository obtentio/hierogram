import AsciiCore
import AppKit
import SwiftUI

/// Session autosave: the working state (recipe, image, cell edits, alt
/// text) survives quit/relaunch. Counts-only telemetry doctrine is
/// untouched — this file lives beside it in Application Support and
/// holds the user's own work, which is the point of saving it.
struct SessionState: Codable {
    var settings: Settings
    var sourcePath: String?
    /// Cell index -> single glyph. String keys because JSON wants them.
    var overrides: [String: String]
    var altText: String
    var recipeName: String?
    var cutout: Model.CutoutState? = nil
    var savedAt: Date
}

enum SessionStore {
    static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hierogram", isDirectory: true)
    }
    static var fileURL: URL { dir.appendingPathComponent("session.json") }
    static var workDir: URL { dir.appendingPathComponent("work", isDirectory: true) }

    static func load() -> SessionState? {
        let legacy = dir.deletingLastPathComponent().appendingPathComponent("GlyphPress/session.json")
        guard let data = (try? Data(contentsOf:fileURL)) ?? (try? Data(contentsOf:legacy)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SessionState.self, from: data)
    }

    static func save(_ state: SessionState) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(state) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Dropped, trimmed and isolated images land here instead of /tmp
    /// so a resumed session still has its pixels after a reboot.
    static func workURL(ext: String) -> URL {
        let name = "work-\(UUID().uuidString).\(ext)"
        do {
            try FileManager.default.createDirectory(at:workDir,withIntermediateDirectories:true)
            guard FileManager.default.isWritableFile(atPath:workDir.path) else { return FileManager.default.temporaryDirectory.appendingPathComponent(name) }
            return workDir.appendingPathComponent(name)
        } catch {
            return FileManager.default.temporaryDirectory.appendingPathComponent(name)
        }
    }

    static func pruneWork(olderThan days: Int = 7, keeping path: String? = nil) {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: workDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in files {
            if url.path == path { continue }
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if mod < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }
}

extension Model {
    /// Debounced so a slider burst writes one file, not sixty.
    func scheduleSessionSave() {
        sessionSaveTask?.cancel()
        sessionSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if Task.isCancelled { return }
            let state = SessionState(
                settings: self.settings,
                sourcePath: self.sourceURL?.path,
                overrides: Dictionary(uniqueKeysWithValues: self.overrides.map { (String($0.key), String($0.value)) }),
                altText: self.altText,
                recipeName: self.recipeName,
                cutout: self.cutoutState, savedAt: Date())
            SessionStore.save(state)
        }
    }

    /// Called once from sessionStart. A vanished image (cleaned temp
    /// file, moved original) keeps the recipe and says so — never a
    /// silent empty canvas.
    func restoreSession() {
        guard !restoredSession else { return }
        restoredSession = true
        guard let st = SessionStore.load() else {
            SessionStore.pruneWork()
            return
        }
        SessionStore.pruneWork(keeping: st.sourcePath)
        altText = st.altText
        recipeName = st.recipeName
        var ov: [Int: Character] = [:]
        for (k, v) in st.overrides {
            if let i = Int(k), let ch = v.first { ov[i] = ch }
        }
        overrides = ov
        settings = st.settings
        guard let path = st.sourcePath else { return }
        guard FileManager.default.fileExists(atPath: path) else {
            showToast("Last image file is gone — settings kept. Open an image to continue.")
            return
        }
        let url = URL(fileURLWithPath: path)
        cancelPhotoWork()
        sourceCGImage = Converter.loadOrientedImage(url:url)
        sourceURL = url
        sourceImage = NSImage(contentsOf: url)
        if let img = sourceImage, let rep = img.representations.first {
            sourcePixels = (rep.pixelsWide, rep.pixelsHigh)
            sourceInfo = "\(rep.pixelsWide) × \(rep.pixelsHigh) · \(url.pathExtension.uppercased())"
        }
        guard sourceImage != nil else {
            loadError = "The last image could not be re-read."
            return
        }
        if let cut = st.cutout { restoreCutout(cut) }
        scheduleConvert()
        showToast("Resumed where you left off")
        Telemetry.log("session_resume")
    }

    /// The one-tap copy: the destination decides the flavor. Discord
    /// gets the capped ANSI message, the scene gets ANSI text, every
    /// other target gets the multi-flavor rich clipboard.
    func copySmart() {
        switch settings.destination {
        case .discord:
            copyDiscord()
        case .scene where !colourCells.isEmpty:
            copyANSI()
        default:
            copyRich()
        }
    }
}