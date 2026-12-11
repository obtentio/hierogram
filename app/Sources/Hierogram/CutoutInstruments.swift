import SwiftUI
import AsciiCore

/// Readouts come from the displayed refined matte, never from a previous Art conversion.
struct CutoutInstruments: View {
    @ObservedObject var model: Model
    @State private var bins = [Int](repeating:0,count:16)
    @State private var coverage = 0.0
    @State private var uncertain = 0.0
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("Matte").fontWeight(.semibold)
                Spacer()
                Text(String(format:"Subject %.0f%%",coverage*100))
                Text(String(format:"Doubt %.0f%%",uncertain*100)).foregroundStyle(Ink.muted)
            }
            HStack(alignment:.bottom,spacing:4) {
                ForEach(0..<16) { i in
                    RoundedRectangle(cornerRadius:2).fill(Ink.foreground.opacity(0.7))
                        .frame(height:max(1,48*Double(bins[i])/Double(max(1,bins.max() ?? 1))))
                }
            }.frame(height:48).accessibilityLabel("Matte Histogram")
        }.font(.system(size:11)).monospacedDigit().padding(16).background(Ink.panel)
            .onAppear { measure() }.onChange(of:model.cutoutAlphaImage) { _,_ in measure() }
    }
    private func measure() {
        guard let cg = model.cutoutAlphaImage?.cgImage(forProposedRect:nil,context:nil,hints:nil) else { return }
        let p = CutoutFinish.rgba(cg,width:64,height:64)
        var counts = [Int](repeating:0,count:16),sum = 0.0,doubt = 0
        for i in 0..<4096 {
            let value = Int(p[i*4]); counts[min(15,value/16)] += 1; sum += Double(value)/255
            if value>16 && value<239 { doubt += 1 }
        }
        bins = counts; coverage = sum/4096; uncertain = Double(doubt)/4096
    }
}
