import AVFoundation
import CoreGraphics
import ImageIO
import Foundation

public enum ParallaxExport {
    public static func writeGIF(image:CGImage,depth:CGImage,to url:URL) throws {
        guard let dest=CGImageDestinationCreateWithURL(url as CFURL,"com.compuserve.gif" as CFString,32,nil) else { throw ModelRefusal("GIF could not be created.") }
        CGImageDestinationSetProperties(dest,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFLoopCount:0]] as CFDictionary)
        for i in 0..<32 {
            try Task.checkCancellation()
            guard let frame=DepthEffects.parallax(image,depth:depth,phase:Double(i)/32) else { throw ModelRefusal("GIF frame could not be rendered.") }
            CGImageDestinationAddImage(dest,frame,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFDelayTime:1.0/16]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw ModelRefusal("GIF could not be finished.") }
    }

    /// Both files share 32 frames at 16 fps, a two-second seamless cycle.
    public static func write(image:CGImage,depth:CGImage,gif:URL,mp4:URL) async throws {
        try await writeFrames(image:image,gif:gif,mp4:mp4) { frame, phase in DepthEffects.parallax(frame,depth:depth,phase:phase) }
    }
    public static func writeGIF(frames:[CGImage],to url:URL,fps:Double = 16) throws {
        guard !frames.isEmpty,let dest=CGImageDestinationCreateWithURL(url as CFURL,"com.compuserve.gif" as CFString,frames.count,nil) else {throw ModelRefusal("GIF could not be created.")}
        CGImageDestinationSetProperties(dest,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFLoopCount:0]] as CFDictionary)
        for frame in frames {try Task.checkCancellation();CGImageDestinationAddImage(dest,frame,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFDelayTime:1/fps]] as CFDictionary)}
        guard CGImageDestinationFinalize(dest) else {throw ModelRefusal("GIF could not be finished.")}
    }
    public static func writeFrames(image:CGImage,gif:URL,mp4:URL,render:(CGImage,Double)->CGImage?) async throws {
        let count=32,fps:Int32=16
        let w=max(2,(min(image.width,1280)/2)*2), h=max(2,(Int(Double(image.height)*Double(w)/Double(image.width))/2)*2)
        guard let resized=CutoutCPU.image(CutoutFinish.rgba(image,width:w,height:h),w,h),
              let destination=CGImageDestinationCreateWithURL(gif as CFURL,"com.compuserve.gif" as CFString,count,nil) else { throw ModelRefusal("Loop export could not create GIF.") }
        CGImageDestinationSetProperties(destination,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFLoopCount:0]] as CFDictionary)
        let writer=try AVAssetWriter(outputURL:mp4,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:w,AVVideoHeightKey:h])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:w,kCVPixelBufferHeightKey as String:h])
        guard writer.canAdd(input) else { throw ModelRefusal("Loop export could not create video.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? ModelRefusal("Video writer could not start.") }
        writer.startSession(atSourceTime:.zero)
        do {
            for i in 0..<count {
                try Task.checkCancellation()
                guard let frame=render(resized,Double(i)/Double(count)),let pb=CoreMLMatting.makePixelBuffer(from:frame,width:w,height:h) else { throw ModelRefusal("Loop frame could not be rendered.") }
                CGImageDestinationAddImage(destination,frame,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFDelayTime:1/Double(fps)]] as CFDictionary)
                while !input.isReadyForMoreMediaData {
                    if writer.status == .failed { throw writer.error ?? ModelRefusal("Video encoding failed.") }
                    try await Task.sleep(nanoseconds:5_000_000)
                }
                guard adaptor.append(pb,withPresentationTime:CMTime(value:Int64(i),timescale:fps)) else { throw writer.error ?? ModelRefusal("Video frame could not be written.") }
            }
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed,CGImageDestinationFinalize(destination) else { throw writer.error ?? ModelRefusal("Loop export could not finish.") }
        } catch {
            writer.cancelWriting(); try? FileManager.default.removeItem(at:gif); try? FileManager.default.removeItem(at:mp4); throw error
        }
    }
}
