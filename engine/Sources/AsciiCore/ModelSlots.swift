import Foundation
import CryptoKit
import CoreML

public enum ModelSlot: String, Codable, CaseIterable, Sendable { case subject = "Subject", depth = "Depth" }
public struct ModelRefusal: LocalizedError {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

public enum ModelHash {
    public static func data(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    /// Relative paths and file lengths are framed so renames and empty files affect the digest.
    public static func file(_ url: URL) throws -> String {
        let fm = FileManager.default
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw ModelRefusal("Model contains a symbolic link.") }
        let url = url.resolvingSymlinksInPath().standardizedFileURL
        let directory = values.isDirectory == true
        let files: [(String,URL)]
        if directory {
            guard let e = fm.enumerator(atPath:url.path) else { throw ModelRefusal("Model cannot be read.") }
            var found: [(String,URL)] = []
            for case let relative as String in e {
                let f = url.appendingPathComponent(relative)
                let v = try f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard v.isSymbolicLink != true else { throw ModelRefusal("Model contains a symbolic link.") }
                if v.isRegularFile == true { found.append((relative,f)) }
            }
            files = found.sorted { $0.0 < $1.0 }
        } else { files = [("",url)] }
        var hash = SHA256()
        for (path,f) in files {
            let size = try f.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            hash.update(data: Data("\(path.utf8.count):\(path):\(size):".utf8))
            let handle = try FileHandle(forReadingFrom: f)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func verify(_ url: URL, expected: String) throws {
        guard try file(url) == expected else { throw ModelRefusal("Model SHA-256 changed; load the original model again.") }
    }
}

public struct ModelFeature: Equatable {
    public let name: String
    public let shape: [Int]
    public let image: Bool
    public init(_ name: String, _ shape: [Int], image: Bool = false) { self.name = name; self.shape = shape; self.image = image }
}
public enum ModelContract {
    public static func check(slot: ModelSlot, inputs: [ModelFeature], outputs: [ModelFeature]) throws {
        guard inputs.count == 1, outputs.count == 1 else { throw ModelRefusal("\(slot.rawValue) needs one image input and one map output.") }
        let i = inputs[0], o = outputs[0]
        if slot == .subject {
            guard i.name == "image", !i.image, i.shape == [1,3,1024,1024], o.name == "mask_logits", !o.image, o.shape == [1,1,1024,1024] else {
                throw ModelRefusal("Subject needs image [1,3,1024,1024] → mask_logits [1,1,1024,1024], with ImageNet RGB normalization.")
            }
        } else {
            let validIn = i.image ? i.shape.count == 2 : (i.shape.count == 4 && i.shape[0] == 1 && i.shape[1] == 3)
            let validOut = (2...4).contains(o.shape.count) && o.shape.dropLast(2).allSatisfy { $0 == 1 }
            guard validIn, validOut, (i.shape + o.shape).allSatisfy({ $0 > 0 }), i.shape.suffix(2).allSatisfy({ $0 <= 8192 }), o.shape.suffix(2).allSatisfy({ $0 <= 8192 }) else {
                throw ModelRefusal("Depth needs a fixed RGB image input and a single two-dimensional depth map.")
            }
        }
    }
    public static func check(slot: ModelSlot, description: MLModelDescription) throws {
        func features(_ values: [String: MLFeatureDescription]) -> [ModelFeature] {
            values.map { name, v in
                if let c = v.imageConstraint { return ModelFeature(name, [c.pixelsHigh, c.pixelsWide], image: true) }
                return ModelFeature(name, v.multiArrayConstraint?.shape.map(\.intValue) ?? [])
            }
        }
        for input in description.inputDescriptionsByName.values {
            if let c = input.imageConstraint, ![kCVPixelFormatType_32BGRA,kCVPixelFormatType_32ARGB].contains(c.pixelFormatType) {
                throw ModelRefusal("Model input must be an RGB image.")
            }
            if let c = input.multiArrayConstraint, ![MLMultiArrayDataType.float16,.float32,.double].contains(c.dataType) {
                throw ModelRefusal("Model image tensor must contain floating-point RGB values.")
            }
        }
        for output in description.outputDescriptionsByName.values {
            if let c = output.imageConstraint, ![kCVPixelFormatType_OneComponent32Float,kCVPixelFormatType_OneComponent16Half,kCVPixelFormatType_OneComponent8].contains(c.pixelFormatType) {
                throw ModelRefusal("Depth image output must be a single-channel depth map.")
            }
        }
        try check(slot: slot, inputs: features(description.inputDescriptionsByName), outputs: features(description.outputDescriptionsByName))
    }
}

public enum HierogramModels {
    public static let depthDefaultURL = URL(string: "https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/main/DepthAnythingV2SmallF16.mlpackage/")!
    // Tree digest of Apple's unmodified package (paths + lengths + contents).
    public static let depthDefaultSHA256 = "b7ec37b897fb1d06ef772f9071ba6581f99cdf1a4d40655d580809d092e54023"
    public static var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Hierogram") }
}

/// All methods are synchronous worker operations; callers keep them off the main actor.
public final class ModelSlots: @unchecked Sendable {
    public struct Record: Codable, Sendable {
        public let name: String
        public let sourceHash: String
        public let compiledHash: String
    }
    public let root: URL
    private let lock = NSRecursiveLock()
    public init(root: URL = HierogramModels.support.appendingPathComponent("Models")) { self.root = root }
    public func record(_ slot: ModelSlot) -> Record? {
        lock.lock(); defer { lock.unlock() }
        return (try? Data(contentsOf: root.appendingPathComponent(slot.rawValue).appendingPathComponent("record.json"))).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }
    public func verifiedURL(_ slot: ModelSlot) throws -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard let r = record(slot) else {
            if FileManager.default.fileExists(atPath:root.appendingPathComponent(slot.rawValue).path) { throw ModelRefusal("Model hash record is missing or damaged; load the model again.") }
            return nil
        }
        let url = root.appendingPathComponent(slot.rawValue).appendingPathComponent("model.mlmodelc")
        try ModelHash.verify(url, expected: r.compiledHash)
        return url
    }
    @discardableResult public func install(_ source: URL, slot: ModelSlot, expectedHash: String? = nil) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        guard ["mlpackage", "mlmodel", "mlmodelc"].contains(source.pathExtension.lowercased()) else { throw ModelRefusal("Choose an .mlpackage, .mlmodel or .mlmodelc file.") }
        try Task.checkCancellation()
        let hash = try ModelHash.file(source)
        if let expectedHash, expectedHash != hash { throw ModelRefusal("Downloaded model SHA-256 does not match.") }
        if let r = record(slot), r.sourceHash == hash, let cached = try verifiedURL(slot) { return cached }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".install-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        // Validate and load the copied artifact, never a source that can change during compilation.
        let copy = staging.appendingPathComponent("source." + source.pathExtension)
        try fm.copyItem(at: source, to: copy)
        try ModelHash.verify(copy, expected: hash)
        let compiled: URL
        do { compiled = source.pathExtension.lowercased() == "mlmodelc" ? copy : try MLModel.compileModel(at: copy) }
        catch { throw ModelRefusal("Core ML could not compile this model: " + error.localizedDescription.components(separatedBy:.newlines).joined(separator:" ")) }
        defer { if compiled != copy { try? fm.removeItem(at: compiled) } }
        let cfg = MLModelConfiguration(); cfg.computeUnits = .all
        let model = try MLModel(contentsOf: compiled, configuration: cfg)
        try ModelContract.check(slot: slot, description: model.modelDescription)
        try Task.checkCancellation()
        let dest = staging.appendingPathComponent("model.mlmodelc")
        try fm.moveItem(at: compiled, to: dest)
        if fm.fileExists(atPath: copy.path) { try fm.removeItem(at: copy) }
        let record = Record(name: source.deletingPathExtension().lastPathComponent, sourceHash: hash, compiledHash: try ModelHash.file(dest))
        try JSONEncoder().encode(record).write(to: staging.appendingPathComponent("record.json"), options: .atomic)
        let target = root.appendingPathComponent(slot.rawValue)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: staging)
        } else { try fm.moveItem(at: staging, to: target) }
        return target.appendingPathComponent("model.mlmodelc")
    }
    /// Local URLs use the exact same hash/contract gate as downloaded packages.
    public func fetchDepth(from url: URL = HierogramModels.depthDefaultURL, sha256: String = HierogramModels.depthDefaultSHA256) async throws -> URL {
        if url.isFileURL { return try install(url, slot: .depth, expectedHash: sha256) }
        guard url.scheme == "https" else { throw ModelRefusal("Depth download requires HTTPS.") }
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let temp = tempRoot.appendingPathComponent("DepthAnythingV2SmallF16.mlpackage")
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }
        for path in ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin"] {
            try Task.checkCancellation()
            let (data, response) = try await URLSession.shared.data(from: url.appendingPathComponent(path))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ModelRefusal("Depth download failed; use Load Model… to choose a local package.") }
            let out = temp.appendingPathComponent(path)
            try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: out)
        }
        try Task.checkCancellation()
        return try install(temp, slot: .depth, expectedHash: sha256)
    }
}
