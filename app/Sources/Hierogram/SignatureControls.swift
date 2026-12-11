import AppKit
import SwiftUI
import AsciiCore
import UniformTypeIdentifiers

extension Model {
    func exportCarry() {
        guard let image=sourceCGImage else {return}
        let s=settings
        Task {
            let result=await Task.detached(priority:.userInitiated) {Result {try Carry.encode(image:image,cols:s.cols,dark:s.dark)}}.value
            switch result {case .success(let encoded):
                savePanel(defaultName:"Hierogram-Carry.txt",contentType:.plainText) {url in
                    do {try encoded.text.write(to:url,atomically:true,encoding:.utf8);self.noteExport(url,kind:"carry");self.showToast("Carry: \(encoded.width) × \(encoded.height), \(String(format:"%.1f",encoded.psnr)) dB")}
                    catch {self.showToast(error.localizedDescription)}
                }
            case .failure(let error):showToast(error.localizedDescription)}
        }
    }
    func importCarry(_ text:String) {
        let generation=photoGeneration
        Task {
            let result=await Task.detached(priority:.userInitiated) {Result {try Carry.decode(text)}}.value
            guard generation==photoGeneration else {return}
            switch result {case .success(let decoded):if let data=CutoutFinish.png(decoded.image) {load(imageData:data,ext:"png");showToast("Carry recovered: \(decoded.width) × \(decoded.height)")}
            case .failure(let error):showToast(error.localizedDescription)}
        }
    }
    func exportEdition(_ kind:Editions.Kind) {
        guard let stats else {return};let s=settings
        Task {
            let result=await Task.detached(priority:.userInitiated) {Result {try Editions.write(kind,stats:stats,cols:s.cols,recipe:s.art,text:s.word,dark:s.dark)}}.value
            switch result {case .success(let files):
                // A directory panel keeps paired masters and companion files together.
                let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.canCreateDirectories=true;panel.prompt="Save edition"
                guard panel.runModal() == .OK,let directory=panel.url else {return}
                do {let folder=directory.appendingPathComponent("Hierogram-\(kind.rawValue)-\(UUID().uuidString.prefix(8))");try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                    for file in files {try file.data.write(to:folder.appendingPathComponent(file.name),options:.atomic)};noteExport(folder,kind:"edition")
                } catch {showToast(error.localizedDescription)}
            case .failure(let error):showToast(error.localizedDescription)}
        }
    }
    func prepareSignaturePreview() {
        guard ["Breathe","Thread"].contains(settings.art.ink),settings.art.second == nil,let stats else {return}
        parallaxTask?.cancel();parallaxFrames=[]
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {return}
        let s=settings,generation=photoGeneration
        parallaxTask=Task {
            let frames=await Task.detached(priority:.userInitiated) {Self.signatureFrames(stats:stats,settings:s)}.value
            guard !Task.isCancelled,generation==photoGeneration,settings==s else {return}
            signatureAnimationStart=Date()
            parallaxFrames=frames.map {NSImage(cgImage:$0,size:.zero)}
        }
    }
    nonisolated static func signatureFrames(stats:CellStats,settings s:Settings) -> [CGImage] {
        let cell=min(8.0,640/Double(s.cols)),w=Int(Double(s.cols)*cell),h=Int(Double(stats.rows)*cell*2)
        let geometry=SignatureInk.layout(stats:stats,cols:s.cols,recipe:s.art,dark:s.dark,cell:cell,curve:s.toneMap)
        let chars=max(1,s.word.count),count=s.art.ink == "Thread" ? 32 : min(96,chars)
        return (0..<count).compactMap {frame in
            guard let g=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return nil}
            let bg:CGFloat=s.art.paper == "Grey" ? 0.5 : s.dark ? 0.05 : 1
            if !s.art.clearPaper {g.setFillColor(ArtInk.colour(s.art.cellHex,fallback:bg));g.fill(CGRect(x:0,y:0,width:w,height:h))}
            let ink=ArtInk.colour(s.art.inkHex,fallback:s.dark ? 1 : 0);g.setFillColor(ink);g.setStrokeColor(ink)
            SignatureInk.draw(geometry,in:g,height:Double(h),text:s.word,offset:s.art.offset+(s.art.ink == "Breathe" ? frame*chars/count : 0),progress:s.art.ink == "Thread" ? Double(frame+1)/Double(count) : 1)
            return g.makeImage()
        }
    }
    func exportSignatureGIF() {
        guard let stats else {return};let s=settings
        savePanel(defaultName:"Hierogram-Breathe.gif",contentType:.gif) {url in
            Task {let error=await Task.detached(priority:.userInitiated) {() -> String? in
                do {try ParallaxExport.writeGIF(frames:Self.signatureFrames(stats:stats,settings:s),to:url);return nil} catch {return error.localizedDescription}
            }.value;if let error {self.showToast(error)} else {self.noteExport(url,kind:"breathe-gif")}}
        }
    }
    func exportSignatureLoop() {
        guard let stats else {return};let s=settings
        savePanel(defaultName:"Hierogram-Breathe.mp4",contentType:.mpeg4Movie) {url in
            Task {let error=await Task.detached(priority:.userInitiated) {() -> String? in
                let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),gif=temp.appendingPathExtension("gif"),mp4=temp.appendingPathExtension("mp4")
                defer {try? FileManager.default.removeItem(at:gif);try? FileManager.default.removeItem(at:mp4)}
                do {let frames=Self.signatureFrames(stats:stats,settings:s);guard let first=frames.first else {return "No animation frames"}
                    try await ParallaxExport.writeFrames(image:first,gif:gif,mp4:mp4) {_,phase in frames[min(frames.count-1,Int(phase*Double(frames.count)))]}
                    try Data(contentsOf:mp4).write(to:url,options:.atomic);return nil
                } catch {return error.localizedDescription}
            }.value;if let error {self.showToast(error)} else {self.noteExport(url,kind:"breathe-mp4")}}
        }
    }
}
