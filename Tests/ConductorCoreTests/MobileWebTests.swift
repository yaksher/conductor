import AppKit
import WebKit
import XCTest
@testable import ConductorCore

final class MobileWebTests: XCTestCase {
    func testOnlyBundledPhoneResourcesAreExposed() throws {
        for path in ["/", "/app.css", "/app.js", "/manifest.webmanifest",
                     "/icon-180.png", "/icon-192.png", "/icon-512.png"] {
            XCTAssertFalse(try XCTUnwrap(MobileWeb.data(path: path), path).isEmpty)
        }
        for path in ["/api", "/index.html", "/../Info.plist", "/app.js?token", "/MobileWeb.swift"] {
            XCTAssertNil(MobileWeb.data(path: path))
        }
    }

    @MainActor
    func testPhoneSessionInWebKit() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // Exercise the actual bundled page. Resolve all assets locally and replace
        // fetch before any application code runs. No network or Mac session.
        var html = String(decoding: try XCTUnwrap(MobileWeb.data(path: "/")), as: UTF8.self)
        for (path, type) in [("manifest.webmanifest", "application/manifest+json"), ("app.css", "text/css"),
                             ("app.js", "text/javascript"), ("icon-180.png", "image/png"), ("icon-192.png", "image/png")] {
            let data = try XCTUnwrap(MobileWeb.data(path: "/" + path))
            html = html.replacingOccurrences(of: "\"/\(path)\"", with: "\"data:\(type);base64,\(data.base64EncodedString())\"")
        }
        let fixture = #"""
        window.calls = [];
        window.paired = false;
        window.revision = "first";
        window.fetch = async (path, options) => {
          const req = JSON.parse(options.body);
          calls.push({path, ...req});
          if (path === "/pair") paired = true;
          if (!paired) return new Response("{}", {status:401});
          const reply = {id:req.id, ok:true, expiresAt:Date.now()/1000 + 3600};
          if (req.action === "snapshot") reply.snapshot = {
            project:"Orbit", ready:true, tickets:[],
            threads:[{id:"main", name:"Conductor", role:"conductor", running:true, status:"Working",
              revision, actions:["steer","send","approve","decline"]}],
            approvals:[{id:"only-once",agentID:"main",command:"echo <img src=x>"}]
          };
          if (req.action === "history") reply.history = [
            {id:"1", kind:"assistant", text:req.audience+" <script>unsafe</script>", timestamp:1000}
          ];
          return new Response(JSON.stringify(reply));
        };
        """#
        config.userContentController.addUserScript(WKUserScript(source: fixture, injectionTime: .atDocumentStart,
                                                                 forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        view.loadHTMLString(html, baseURL: URL(string: "https://localhost/"))
        func waitFor(_ expression: String) async throws {
            for _ in 0..<100 {
                if try await view.evaluateJavaScript("Boolean(\(expression))") as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(30))
            }
            throw ConductorError("Timed out waiting for \(expression)")
        }
        try await waitFor("document.querySelector('#pair')?.hidden === false")
        try await view.evaluateJavaScript("document.querySelector('#code').value='0123456789ABCDEFGHJKMNPQRS'; document.querySelector('#pair-button').click()")
        try await waitFor("document.querySelector('.row')")
        try await view.evaluateJavaScript("document.querySelector('.row').click()")
        try await waitFor("document.querySelector('.copy')?.textContent.startsWith('forYou') && !document.querySelector('.copy script')")
        try await view.evaluateJavaScript("document.querySelector('#fullStream').click()")
        try await waitFor("document.querySelector('.copy')?.textContent.startsWith('fullStream')")
        view.setFrameSize(NSSize(width: 360, height: 800))
        try await waitFor("document.documentElement.scrollWidth <= 360 && document.querySelector('#screen').scrollWidth <= 360")
        try await view.evaluateJavaScript("""
            const input = document.querySelector('#message');
            input.value = 'Keep going';
            input.dispatchEvent(new Event('input'));
            document.querySelector('#send').click();
            """)
        try await waitFor("calls.some(r => r.action === 'steer' && r.revision === 'first' && r.text === 'Keep going') && !input.value")
        try await view.evaluateJavaScript("""
            document.querySelector('#back').click();
            document.querySelector('[data-tab=Review]').click();
            document.querySelector('.row').click();
            """)
        try await waitFor("document.querySelector('dialog').open && !document.querySelector('pre img')")
        try await view.evaluateJavaScript("revision = 'second'; window.dispatchEvent(new Event('online')); void 0")
        try await waitFor("!document.querySelector('dialog').open && !calls.some(r => r.action === 'approve')")
        try await view.evaluateJavaScript("paired = false; window.dispatchEvent(new Event('online')); void 0")
        try await waitFor("!document.querySelector('#pair').hidden && !document.body.innerText.includes('Orbit') && !document.querySelector('#content').childElementCount")
    }
}
