import AsciiCore
import Foundation

// Headless executable used by the bundled Finder Quick Action.
let inputs = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath:$0) }
guard !inputs.isEmpty else {
    FileHandle.standardError.write(Data("Usage: hierogram-cutout <images or folders>\n".utf8)); exit(2)
}
let fm = FileManager.default
let extensions:Set<String> = ["png","jpg","jpeg","heic","tiff","tif","bmp","webp"]
let modelDirectory = URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Models")
let modelURL = (try? fm.contentsOfDirectory(at:modelDirectory,includingPropertiesForKeys:nil))?.first { $0.pathExtension == "mlmodelc" }
let model = modelURL.flatMap { try? CoreMLMatting(compiledURL:$0) } ?? CoreMLMatting.loadAvailable()
var failed = false
for input in inputs {
    var isDir:ObjCBool = false
    guard fm.fileExists(atPath:input.path,isDirectory:&isDir) else { failed = true; continue }
    let files = isDir.boolValue ? ((try? fm.contentsOfDirectory(at:input,includingPropertiesForKeys:nil)) ?? []).filter { extensions.contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path } : [input]
    let output = (isDir.boolValue ? input : input.deletingLastPathComponent()).appendingPathComponent("Hierogram-Cutouts",isDirectory:true)
    do { try fm.createDirectory(at:output,withIntermediateDirectories:true) } catch { failed = true; continue }
    for file in files {
        guard let cg = Converter.loadOrientedImage(url:file) else { failed = true; continue }
        let mask = model?.predictMask(for:cg) ?? SubjectIsolate.analyze(image:cg).flatMap { $0.softMask(for:Set($0.instanceIDs)) }
        guard let mask, let result = SubjectIsolate.transparentCutout(image:cg,mask:mask) else { failed = true; continue }
        let stem = file.deletingPathExtension().lastPathComponent+"-cutout"
        var destination = output.appendingPathComponent(stem+".png"), suffix = 2
        while fm.fileExists(atPath:destination.path) { destination = output.appendingPathComponent(stem+"-\(suffix).png"); suffix += 1 }
        do { try result.pngData.write(to:destination,options:.atomic); print(destination.path) } catch { failed = true }
    }
}
exit(failed ? 1 : 0)
