import AppKit
import ConductorCore
import MetalKit

/// Run after the timed phases so the fixtures don't warm or displace their cache.
@MainActor enum RendererSelfTest {
    private static func check(_ value: Bool, _ reason: String) throws {
        guard value else { throw ConductorError("Renderer check failed: " + reason) }
    }

    static func run(_ surface: Surface) throws {
        try check(TypesetFormula.make(#"\frac{1}{2}"#, display: true, dark: false) != nil,
                  "SwiftMath fonts and layout")
        try anchors()
        try fragments()
        try oversizedRow(surface)
    }

    private static func anchors() throws {
        let transcript = Transcript()
        let rows = (0..<200).map { i in
            var row = TranscriptItem(id:"row-\(i)",agentID:Agent.mainID,kind:.assistant,text:"row \(i)")
            row.sequence = Int64(i)
            return row
        }
        transcript.reset(Array(rows[50..<150]),earlier:true)
        func layout(_ height: CGFloat = 200) -> [String:CGFloat] {
            var tops = [String:CGFloat]()
            transcript.layout(in:Rect(x:0,y:10,width:300,height:height),height:{ _ in 50 }) { row,y,_ in
                tops[row.id] = y
            }
            return tops
        }
        try check(layout()["row-149"] == 160 && transcript.following,"initial tail")
        transcript.scroll(130)
        let scrolled = layout()
        try check(scrolled["row-147"] == 190 && !transcript.following,"partial row scroll")
        transcript.receive(rows[150],visible:true)
        transcript.prepend(Array(rows[0...50]))
        try check(layout() == scrolled,"prepend and incoming message moved the anchor")
        try check(layout(300)["row-147"] == 290,"resize lost bottom anchor")
        transcript.receive(rows[130],visible:false)
        try check(layout() == scrolled,"removing an earlier row moved the anchor")
        transcript.scroll(-300)
        try check(layout()["row-150"] == 160 && transcript.following,"return to latest")
        transcript.scroll(.greatestFiniteMagnitude)
        _ = layout()
        try check(transcript.visited <= 21,"unbounded wheel movement")
        transcript.reset(Array(rows.prefix(2)))
        transcript.scroll(180)
        try check(layout()["row-0"] == 10 && transcript.following,"short conversation alignment")
    }

    private static func fragments() throws {
        let transcript = Transcript()
        var row = TranscriptItem(agentID:Agent.mainID,kind:.assistant,
                                 text:String(repeating:"e\u{301} 👨‍👩‍👧‍👦\r\n",count:150)+String(repeating:"漢",count:1700))
        transcript.reset([row])
        let rect = Rect(x:0,y:0,width:200,height:100)
        func layout() -> [(String,CGFloat)] {
            var pieces = [(String,CGFloat)]()
            transcript.layout(in:rect,height:{ _ in 100 }) { _,top,_ in
                if let part = transcript.fragment { pieces.append((part.text,top)) }
            }
            return pieces
        }
        var backwards = [String]()
        for _ in 0..<20 {
            let visible = layout()
            try check(visible.count == 1,"fragment alignment")
            backwards.append(visible[0].0)
            if backwards.joined().utf8.count >= row.text.utf8.count { break }
            transcript.scroll(100)
        }
        try check(backwards.reversed().joined().utf8.elementsEqual(row.text.utf8),"lost text across fragment boundaries")
        for expected in backwards.reversed().dropFirst() {
            transcript.scroll(-100)
            try check(layout().first?.0 == expected,"reverse scroll reflow")
        }
        transcript.scroll(145)
        let anchor = layout()
        for _ in 0..<100 {
            row.text += " word"
            transcript.receive(row,visible:true)
            let next = layout()
            try check(next.elementsEqual(anchor,by: ==),"append moved reading position inside message")
        }
        row.text = "Replacement"
        transcript.receive(row,visible:true)
        try check(layout().first?.0 == row.text,"stale fragments after replacement")
    }

    private static func oversizedRow(_ surface: Surface) throws {
        let canvas = surface.canvas
        var row = TranscriptItem(agentID:Agent.mainID,kind:.assistant,
                                 text:(0..<50_000).map { "Log line \($0)\n" }.joined())
        surface.items.reset([row])
        for width in [1152,520,850] {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width*2,height:900,mipmapped:false)
            desc.usage = [.renderTarget,.shaderRead]
            desc.storageMode = .shared
            guard let texture = canvas.device.makeTexture(descriptor:desc) else { throw ConductorError("No resize texture") }
            func render(_ scene: () -> Void) throws {
                try autoreleasepool {
                    guard let command = canvas.render(texture,scale:2,scene:scene) else { throw ConductorError("No command buffer") }
                    command.waitUntilCompleted()
                    if let error = command.error { throw error }
                }
            }
            for _ in 0..<3 {
                let misses = canvas.misses
                try render { surface.paint() }
                try check(surface.items.visited <= 6 && canvas.misses-misses < 60,"oversized message layout or rasterization")
                try check(canvas.cost <= 64*1024*1024,"texture cache over budget")
                row.text += "another line\n"
                surface.items.receive(row,visible:true)
            }
            surface.items.scroll(180)
            try render { surface.paint() }
            try check(!surface.items.following,"oversized message scroll")
            surface.items.latest()

            // Draw the end of a wrapped label well beyond the old 2048pt cap.
            let text = String(repeating:"W\n",count:240) + "END"
            var height: CGFloat = 0
            let misses = canvas.misses
            try render {
                height = canvas.label(text,0,0,64,15,wrap:true,measure:true).height
                canvas.label(text,0,400-height,64,15,wrap:true)
            }
            try check(height > 4096 && canvas.misses-misses <= 2,"tall text strip bounds")
            var pixels = [UInt8](repeating:0,count:128*40*4)
            texture.getBytes(&pixels,bytesPerRow:128*4,from:MTLRegionMake2D(0,760,128,40),mipmapLevel:0)
            try check(stride(from:0,to:pixels.count,by:4).contains { pixels[$0] > 100 },"clipped final line")
        }
    }
}
