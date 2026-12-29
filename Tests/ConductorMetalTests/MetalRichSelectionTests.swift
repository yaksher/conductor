import MetalKit
import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalRichSelectionTests:XCTestCase {
    @MainActor func testSelectionAcrossEvictedSoftBreaksAndReversedDrag() throws {
        let text = String(repeating:"az",count:30_000)
        let row = TranscriptItem(agentID:Agent.mainID,kind:.assistant,text:text)
        let transcript = Transcript()
        transcript.reset([row])
        let selection = MetalRichSelection()
        let viewport = Rect(x:0,y:0,width:300,height:100)
        func frame() throws -> MetalRichSelection.Region {
            var region:MetalRichSelection.Region?
            transcript.layout(in:viewport,height:{ _ in 100 }) { _,_,_ in
                guard let part = transcript.fragment else { return }
                let layout = MetalRichLayout(text:part.text,style:part.style,width:300,pt:14)
                let key = MetalRichSelection.Key(row:.thread(row.id,0),start:part.start)
                region = .init(key:key,end:part.end,layout:layout,origin:.zero,visible:viewport)
            }
            XCTAssertLessThanOrEqual(transcript.visited,2)
            return try XCTUnwrap(region)
        }
        let tail = try frame()
        selection.anchor = .init(region:tail,index:tail.layout.length-3)
        for _ in 0..<7 { transcript.scroll(100); _ = try frame() }
        let earlier = try frame()
        selection.regions = [earlier]
        selection.cursor = .init(region:earlier,index:3)
        let start = try XCTUnwrap(earlier.key.start)
        let expected = String(text[start...].dropFirst(3).dropLast(3))
        XCTAssertTrue(selection.text(in:transcript) == expected)
        XCTAssertTrue(selection.range(in:earlier)?.location == 3)
        for _ in 0..<7 { transcript.scroll(-100); _ = try frame() }
        let again = try frame()
        XCTAssertEqual(selection.range(in:again)?.length,tail.layout.length-3)
        XCTAssertTrue(selection.text(in:transcript) == expected)
        let oldAnchor = selection.anchor
        selection.anchor = selection.cursor
        selection.cursor = oldAnchor
        XCTAssertTrue(selection.text(in:transcript) == expected)
        transcript.receive(row,visible:false)
        XCTAssertNil(selection.text(in:transcript))
    }

    @MainActor func testLongInlineSeamsKeepLinkTraitsAndCopy() throws {
        let label = String(repeating:"long label ",count:900) + "end"
        let text = "**[" + label + "](https://example.org)**"
        let row = TranscriptItem(agentID:Agent.mainID,kind:.assistant,text:text)
        let transcript = Transcript()
        transcript.reset([row])
        var pieces = [String]()
        var first = false
        for _ in 0..<5 {
            var current:Transcript.Fragment?
            transcript.layout(in:Rect(x:0,y:0,width:280,height:100),height:{ _ in 100 }) { _,_,_ in current = transcript.fragment }
            let part = try XCTUnwrap(current)
            let blocks = MetalChatMarkdown.blocks(part.text,style:part.style,size:14)
            guard case .prose(let body) = blocks.first else { return XCTFail("Lost paragraph") }
            pieces.append(body.string)
            let attrs = body.attributes(at:0,effectiveRange:nil)
            XCTAssertEqual((attrs[.link] as? URL)?.absoluteString,"https://example.org")
            let font = try XCTUnwrap(attrs[.font] as? NSFont)
            XCTAssertEqual(font,NSFont.systemFont(ofSize:14,weight:.semibold))
            first = part.first
            if first { break }
            transcript.scroll(100)
        }
        XCTAssertTrue(first)
        XCTAssertGreaterThan(pieces.count,1)
        XCTAssertTrue(pieces.reversed().joined() == label)
    }

    @MainActor func testIndependentWideBlocksAndBoundedHorizontalTiles() throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let canvas = try Canvas(device)
        let view = Surface(canvas:canvas)
        let text = """
        Prose wraps within the available viewport even with a very wide table and code.

        | A | B | C | D |
        |---|---|---|---|
        | x | y | z | [url](https://example.org) |

        ```swift
        \(String(repeating:"W",count:2400))
        ```
        """
        let row = TranscriptItem(agentID:Agent.mainID,kind:.assistant,text:text)
        view.items.reset([row])
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:360,height:920,mipmapped:false)
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor:descriptor))
        func draw() throws -> MetalRichSelection.Region {
            view.hits.removeAll()
            let command = try XCTUnwrap(canvas.render(texture,scale:2) {
                _ = view.richLabel(text,0,0,180,row:row)
            })
            command.waitUntilCompleted()
            XCTAssertEqual(command.status,.completed)
            return try XCTUnwrap(canvas.selection.regions.first)
        }
        let first = try draw()
        XCTAssertEqual(first.layout.size.width,180)
        XCTAssertEqual(first.layout.overflow.count,2)
        let table = first.layout.overflow[0], code = first.layout.overflow[1]
        XCTAssertGreaterThan(table.top,35)
        XCTAssertGreaterThan(code.width,16000)
        XCTAssertLessThan(code.bottom-code.top,35)
        XCTAssertTrue(canvas.selection.scroll(at:CGPoint(x:40,y:table.top+12),delta:-500))
        let panned = try draw()
        XCTAssertEqual(panned.offset(at:table.top+12),244)
        XCTAssertEqual(panned.offset(at:code.top+5),0)
        XCTAssertTrue(view.hits.contains { if case .chat(.rich(.link)) = $0.1 { return true }; return false })
        let misses = canvas.misses
        XCTAssertTrue(canvas.selection.scroll(at:CGPoint(x:40,y:code.top+5),delta:-99999))
        let last = try draw()
        XCTAssertEqual(last.offset(at:code.top+5),code.width-180)
        XCTAssertLessThanOrEqual(canvas.misses-misses,2)
    }

    @MainActor func testScopeResetInvalidatesSelectionBeforeRepaint() throws {
        _ = NSApplication.shared
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = Surface(canvas:try Canvas(device))
        let row = TranscriptItem(agentID:Agent.mainID,kind:.assistant,text:"private")
        let selection = view.canvas.selection
        view.items.reset([row])
        let key = MetalRichSelection.Key(row:.thread(row.id,0),start:row.text.startIndex)
        let layout = MetalRichLayout(text:row.text,style:.prose,width:320,pt:14)
        let region = MetalRichSelection.Region(key:key,end:row.text.endIndex,layout:layout,origin:.zero,
                                               visible:Rect(origin:.zero,size:layout.size))
        for change in [{ view.filtered.toggle() }, { view.selected = "worker" }, { view.items.reset([row]) },
                       { view.page = .overview }, { view.sideChatVisible.toggle() }] {
            view.page = .thread
            selection.validate(view)
            selection.anchor = .init(region:region,index:0)
            selection.cursor = .init(region:region,index:layout.length)
            XCTAssertEqual(selection.text(in:view.items),"private")
            change()
            selection.validate(view)
            XCTAssertNil(selection.anchor)
            XCTAssertNil(selection.text(in:view.items))
        }
    }
}
