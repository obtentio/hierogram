import AppKit
import AsciiCore
import MetalKit
import os.log
import SwiftUI

/// A texture-only surface inside the existing scroll/gesture/overlay hierarchy.
/// Creation and presentation failure leave the NSImage fallback visible underneath.
struct MetalStage: NSViewRepresentable {
    let frame: MetalPreviewFrame
    let interpolate: Bool
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {view.show(frame,interpolate:interpolate)}

    final class Surface: NSView, MTKViewDelegate {
        private let fallback=NSImageView()
        private var metal: MTKView?
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var currentFrame: MetalPreviewFrame?
        private var interpolate=false
        override init(frame: NSRect) {
            super.init(frame:frame)
            fallback.imageScaling = .scaleAxesIndependently
            fallback.translatesAutoresizingMaskIntoConstraints=false
            addSubview(fallback)
            NSLayoutConstraint.activate([fallback.leadingAnchor.constraint(equalTo:leadingAnchor),fallback.trailingAnchor.constraint(equalTo:trailingAnchor),fallback.topAnchor.constraint(equalTo:topAnchor),fallback.bottomAnchor.constraint(equalTo:bottomAnchor)])
        }
        required init?(coder: NSCoder) {fatalError("init(coder:) has not been implemented")}
        // Let the existing SwiftUI gesture surface own all input.
        override func hitTest(_ point: NSPoint) -> NSView? {nil}
        func show(_ frame: MetalPreviewFrame, interpolate: Bool) {
            self.currentFrame=frame;self.interpolate=interpolate
            fallback.image=frame.lazyNSImage()
            if metal == nil {setup(device:frame.texture.device)}
            fallback.isHidden=metal != nil
            metal?.draw()
        }
        private func setup(device: MTLDevice) {
            guard let queue=device.makeCommandQueue() else {return}
            let pipeline:MTLRenderPipelineState
            do {
                let library=try device.makeLibrary(source:Self.shader,options:nil)
                let d=MTLRenderPipelineDescriptor()
                d.vertexFunction=library.makeFunction(name:"screen")
                d.fragmentFunction=library.makeFunction(name:"present")
                d.colorAttachments[0].pixelFormat = .bgra8Unorm
                pipeline=try device.makeRenderPipelineState(descriptor:d)
            } catch {
                os_log("Metal stage pipeline failed: %{public}@",log:.default,type:.error,String(describing:error))
                return
            }
            self.queue=queue;self.pipeline=pipeline
            let view=MTKView(frame:bounds,device:device)
            view.colorPixelFormat = .bgra8Unorm
            view.colorspace=CGColorSpaceCreateDeviceRGB()
            view.clearColor=MTLClearColorMake(0,0,0,0)
            view.layer?.isOpaque=false
            view.framebufferOnly=true;view.isPaused=true;view.enableSetNeedsDisplay=true
            view.translatesAutoresizingMaskIntoConstraints=false
            view.delegate=self;view.alphaValue=0
            addSubview(view)
            NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo:leadingAnchor),view.trailingAnchor.constraint(equalTo:trailingAnchor),view.topAnchor.constraint(equalTo:topAnchor),view.bottomAnchor.constraint(equalTo:bottomAnchor)])
            metal=view
        }
        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {view.setNeedsDisplay(view.bounds)}
        func draw(in view: MTKView) {
            guard let frame=currentFrame,let pipeline,let command=queue?.makeCommandBuffer(),
                  let pass=view.currentRenderPassDescriptor,let drawable=view.currentDrawable,
                  let encoder=command.makeRenderCommandEncoder(descriptor:pass) else {view.alphaValue=0;fallback.isHidden=false;return}
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(frame.texture,index:0)
            var flag:UInt32=interpolate ? 1 : 0
            encoder.setFragmentBytes(&flag,length:4,index:0)
            encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
            encoder.endEncoding();command.present(drawable)
            command.addCompletedHandler { [weak self,weak view] command in
                DispatchQueue.main.async {
                    guard let self,let view,self.currentFrame === frame else {return}
                    let success=command.status == .completed
                    view.alphaValue=success ? 1 : 0
                    self.fallback.isHidden=success
                }
            }
            command.commit()
        }
        private static let shader="""
        #include <metal_stdlib>
        using namespace metal;
        struct Out {float4 position [[position]];float2 uv;};
        vertex Out screen(uint id [[vertex_id]]) {
            float2 p=id==0 ? float2(-1,-1) : id==1 ? float2(3,-1) : float2(-1,3);
            Out o;o.position=float4(p,0,1);o.uv=float2((p.x+1)*0.5,1-(p.y+1)*0.5);return o;
        }
        fragment float4 present(Out in [[stage_in]],texture2d<float> image [[texture(0)]],constant uint &linear [[buffer(0)]]) {
            constexpr sampler smooth(coord::normalized,address::clamp_to_edge,filter::linear);
            constexpr sampler crisp(coord::normalized,address::clamp_to_edge,filter::nearest);
            return linear ? image.sample(smooth,in.uv) : image.sample(crisp,in.uv);
        }
        """
    }
}

// NSImage defers this closure until a consumer actually draws or requests pixels.
// The MTKView stage only uses its size, leaving texture readback off the edit path.
extension MetalPreviewFrame {
    func lazyNSImage() -> NSImage {
        let size=NSSize(width:texture.width,height:texture.height)
        return NSImage(size:size,flipped:false) { rect in
            NSImage(cgImage:self.image,size:size).draw(in:rect)
            return true
        }
    }
}
