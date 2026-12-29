import AppKit
import XCTest
@testable import ConductorCore
@testable import ConductorMetal

final class MetalRichTranscriptTests: XCTestCase {
    @MainActor func testRichLayoutAndOfflineEquation() throws {
        _ = NSApplication.shared
        let text = """
        # Title
        - First
        - [Link](https://example.org)

        | Left | Right |
        |---|---|
        | | value |

        ```swift
        let n = 42
        ```

        $$x^2$$
        """
        let layout = MetalRichLayout(text:text,style:.prose,width:320,pt:14)
        XCTAssertTrue(layout.size.height > 100)
        let rendered = layout.selectedText(NSRange(location:0,length:layout.length))
        XCTAssertTrue(rendered.contains("•"))
        XCTAssertFalse(rendered.contains("Copy table"))
        XCTAssertTrue(rendered.contains("$$x^2$$"))
        var targets = [String]()
        for (rect,target) in layout.targets {
            XCTAssertFalse(rect.isEmpty)
            switch target {
            case .copy(let value,_): targets.append(value)
            case .code(_,let value,_): targets.append(value)
            case .link(let url): targets.append(url.absoluteString)
            }
        }
        XCTAssertEqual(Set(targets),Set(["https://example.org","Left\tRight\n\tvalue","let n = 42","$$x^2$$"]))
        let bitmap = NSImage(size:layout.size)
        bitmap.lockFocusFlipped(true)
        layout.draw(in:Rect(origin:.zero,size:layout.size))
        bitmap.unlockFocus()
        XCTAssertNotNil(bitmap.tiffRepresentation)
    }

    @MainActor func testLongFencesAndStreamingTail() throws {
        let transcript = Transcript()
        let code = String(repeating:"echo 'abc👋'\n",count:2600)
        var row = TranscriptItem(agentID:Agent.mainID,kind:.assistant,text:"Intro\n~~~~sh\n"+code,streaming:true)
        transcript.reset([row])
        let rect = Rect(x:0,y:0,width:320,height:100)
        func lastPart() throws -> Transcript.Fragment {
            var result:Transcript.Fragment?
            transcript.layout(in:rect,height:{ _ in 100 }) { _,_,_ in result = transcript.fragment }
            return try XCTUnwrap(result)
        }
        let part = try lastPart()
        XCTAssertEqual(part.style,.code("~~~~sh"))
        XCTAssertEqual(transcript.visited,1)
        row.text += "~~~~~\n\nFinished\n"
        row.streaming = false
        transcript.receive(row,visible:true)
        let final = try lastPart()
        XCTAssertTrue(final.text.hasSuffix("Finished\n"))
        XCTAssertEqual(final.style,.prose)
        transcript.scroll(100)
        let closing = try lastPart()
        XCTAssertEqual(closing.style,.code("~~~~sh"))
        let copied = try XCTUnwrap(MetalChatMarkdown.completeCode(in:row.text,at:closing.start,index:0))
        XCTAssertTrue(copied.utf8.elementsEqual(code.dropLast().utf8))
        XCTAssertEqual(transcript.parts(row).joined(),row.text)
    }

    @MainActor func testLongTableResumesAtTailAndCopiesWholeGrid() throws {
        let text = "| Key | Value |\n|---|---|\n" + (0..<155).map { "| \($0) | x |\n" }.joined()
        let transcript = Transcript()
        transcript.reset([TranscriptItem(agentID:Agent.mainID,kind:.assistant,text:text)])
        var fragment:Transcript.Fragment?
        transcript.layout(in:Rect(x:0,y:0,width:200,height:100),height:{ _ in 100 }) { _,_,_ in fragment = transcript.fragment }
        let part = try XCTUnwrap(fragment)
        guard case .table = part.style else { return XCTFail("Lost table header") }
        let table = try XCTUnwrap(MetalChatMarkdown.completeTable(in:text,at:part.start,matching:"Key\tValue\n154\tx"))
        XCTAssertTrue(table.hasPrefix("Key\tValue\n0\tx\n"))
        XCTAssertTrue(table.hasSuffix("154\tx"))
    }

    @MainActor func testOperationDisclosureKeepsOriginal() {
        let transcript = Transcript()
        let row = TranscriptItem(agentID:Agent.mainID,kind:.command,text:"pwd",detail:"/tmp")
        transcript.reset([row])
        let rect = Rect(x:0,y:0,width:220,height:100)
        for expected in ["pwd","pwd\n\n/tmp","pwd"] {
            transcript.layout(in:rect,height:{ _ in 25 }) { _,_,_ in
                XCTAssertEqual(transcript.fragment?.text,expected)
            }
            transcript.toggle(row.id)
        }
        XCTAssertEqual(transcript.items.first,row)
    }

    func testLinkAndShellPolicies() throws {
        XCTAssertNil(TranscriptLink(try XCTUnwrap(URL(string:"javascript:alert(1)"))))
        XCTAssertNil(TranscriptLink(try XCTUnwrap(URL(string:"file://other/path"))))
        XCTAssertFalse(MetalChatMarkdown.canReview("swift","echo test"))
        XCTAssertFalse(MetalChatMarkdown.canReview("shell","echo a\u{202e}"))
        XCTAssertTrue(MetalChatMarkdown.canReview("BASH","echo test"))
    }
}
