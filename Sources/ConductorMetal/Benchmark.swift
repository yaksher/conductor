import AppKit
import MetalKit
import ConductorCore

extension Surface {
    func loadSample() {
        projectName = "Render lab"
        snapshot = ProjectSnapshot()
        sample = true
        preview = false
        selected = Agent.mainID
        threads = [current]
        var rows = [TranscriptItem]()
        let prompts = ["Where is the time going when I scroll a long chat?",
                       "Which rows did you measure?",
                       "What happens when a new message arrives while I’m reading?",
                       "Can I try that without running any agents?"]
        let replies = ["The renderer keeps a reference to the bottom visible message. When you scroll, it walks just the rows that cross the edge of the viewport.",
                       "I measured the visible messages and reused their text textures. The rest of the transcript stays in memory without a view for each row.",
                       "Your reading position stays anchored. Click Latest to follow the live edge again, or keep scrolling through older messages.",
                       "Yes. This is a local transcript with 10,000 messages. Try scrolling, resizing the window, or jumping to the latest row. No network requests or model calls are made."]
        let end = Date()
        for n in 0..<10000 {
            let mine = n%2 == 0
            let i = (n/2)%4
            var row = TranscriptItem(id:"demo-\(n)",agentID:Agent.mainID,kind:mine ? .user : .assistant,
                                     text: mine ? prompts[i] : replies[i] + "  ·  \(n+1)",
                                     timestamp:end.addingTimeInterval(Double(n-10000)*18))
            row.sequence = Int64(n+1)
            rows.append(row)
        }
        items.reset(rows)
        refresh()
    }

    func benchmark(_ destination: String?) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:2304,height:1536,mipmapped:false)
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget,.shaderRead]
        guard let texture = canvas.device.makeTexture(descriptor:descriptor) else { throw ConductorError("No benchmark texture") }
        func draw() throws {
            guard let cmd = canvas.render(texture,scale:2,scene: { paint() }) else { throw ConductorError("No Metal command buffer") }
            cmd.waitUntilCompleted()
            if let error = cmd.error { throw error }
        }
        func save(_ path: String) throws {
            let bytes = texture.width*4
            let context = CGContext(data:nil,width:texture.width,height:texture.height,bitsPerComponent:8,bytesPerRow:bytes,
                                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue |
                                        CGImageAlphaInfo.premultipliedFirst.rawValue)!
            texture.getBytes(context.data!,bytesPerRow:bytes,from:MTLRegionMake2D(0,0,texture.width,texture.height),mipmapLevel:0)
            let png = NSBitmapImageRep(cgImage:context.makeImage()!).representation(using:.png,properties:[:])!
            try png.write(to:URL(fileURLWithPath:path),options:.atomic)
        }
        try draw()
        if let destination { try save(destination + "-home.png") }
        loadSample()
        try draw()
        if let destination { try save(destination + ".png") }
        print("Metal device \(canvas.device.name) · 2304×1536 · 10,000 messages")
        var peak = 0
        for phase in ["cached","scroll","stream"] {
            let misses = canvas.misses
            var times = [Double]()
            items.latest()
            for n in 0..<180 {
                let start = CACurrentMediaTime()
                if phase == "scroll" { items.scroll(26) }
                if phase == "stream" {
                    var row = items.items.last!
                    row.text += " word"
                    row.streaming = true
                    items.receive(row, visible:true)
                }
                try autoreleasepool { try draw() }
                times.append((CACurrentMediaTime()-start)*1000)
                peak = max(peak,items.visited)
                if phase == "scroll" && n == 179 && items.following { throw ConductorError("Scroll did not leave the tail") }
            }
            times.sort()
            print(String(format:"%@ · median %.2f ms · p95 %.2f ms · %d new tiles",phase,times[90],times[170],canvas.misses-misses))
        }
        guard peak < 40 else { throw ConductorError("Viewport visited too many rows") }
        print("Peak rows visited per frame: \(peak)")
        try RendererSelfTest.run(self)
    }
}
