import AppKit
import WebKit
import XCTest
@testable import ConductorCore

final class MobileWebTests: XCTestCase {
    @MainActor
    func testAutomaticQRPairing() async throws {
        let (view, _) = try await pairedPhone(scan: true)
        let ok = try await view.evaluateJavaScript("""
            !location.search && calls[0].path === '/session' &&
            calls.filter(c => c.path === '/pair').length === 1 &&
            calls[1].code === '0123456789ABCDEFGHJKMNPQRS' && !document.querySelector('#code').value
            """)
        XCTAssertEqual(ok as? Bool, true)
    }

    @MainActor
    func testRenewFromConnectionSheet() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("""
            document.querySelector('#connection').click();
            Array.from(document.querySelectorAll('#detail button')).find(b => b.textContent === 'Renew session for 7 days').click();
            """)
        try await waitFor("document.querySelector('#notice').textContent.includes('Session renewed')")
        let valid = try await view.evaluateJavaScript("""
            calls.filter(c => c.path === '/pair').length === 1 &&
            calls.filter(c => c.path === '/renew' && c.device === 'paired').length === 1 &&
            expiresAt > Date.now()/1000 + 604700
            """)
        XCTAssertEqual(valid as? Bool, true)
    }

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
    private func pairedPhone(scan: Bool = false) async throws -> (WKWebView, (String) async throws -> Void) {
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
          calls.push({path, device:options.headers["X-Mobile-Device"], ...req});
          if (path === "/pair") paired = true;
          if (!paired) return new Response("{}", {status:401});
          const reply = {id:req.id, deviceID:"paired", ok:true, durationHours:168, expiresAt:Date.now()/1000 + (path === "/renew" ? 604800 : 3600)};
          if (req.images && window.rejectImage) {
            reply.ok = false;
            reply.error = "Upload refused";
          }
          if (req.action === "snapshot") reply.snapshot = {
            project:"Orbit", ready:true, tickets:window.ticketList || [],
            threads:[{id:"main", name:"Conductor", role:"conductor", running:true, status:"Working",
              revision, actions:["steer","send","approve","decline"]}],
            approvals:[{id:"only-once",agentID:"main",command:"echo <img src=x>"}]
          };
          if (req.action === "history") reply.history = req.before === "2" ? [
            {id:"1", itemID:"source", kind:"assistant", text:"Older message", timestamp:500}
          ] : [
            {id:"25", itemID:"answer", kind:"assistant", text:req.audience+" <script>unsafe</script>", timestamp:1000,
              reply:{itemID:"source", authorName:"You", excerpt:"Older <img src=x>", before:"2"}}
          ];
          if (req.replyingTo && window.rejectReply) { reply.ok = false; reply.error = "Reply refused"; }
          return new Response(JSON.stringify(reply));
        };
        """#
        config.userContentController.addUserScript(WKUserScript(source: fixture, injectionTime: .atDocumentStart,
                                                                 forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        let query = scan ? "?code=0123456789ABCDEFGHJKMNPQRS" : ""
        view.loadHTMLString(html, baseURL: URL(string: "https://localhost/" + query))
        func waitFor(_ expression: String) async throws {
            for _ in 0..<100 {
                if try await view.evaluateJavaScript("Boolean(\(expression))") as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(30))
            }
            throw ConductorError("Timed out waiting for \(expression)")
        }
        if !scan {
            try await waitFor("document.querySelector('#pair')?.hidden === false")
            try await view.evaluateJavaScript("document.querySelector('#code').value='0123456789ABCDEFGHJKMNPQRS'; document.querySelector('#pair-button').click()")
        }
        try await waitFor("document.querySelector('.row')")
        return (view, waitFor)
    }

    @MainActor
    func testCompletedTicketFilterInWebKit() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("""
            const completed = document.querySelector('#show-completed');
            const tickets = document.querySelector('[data-tab=Tickets]');
            const list = document.querySelector('#content');
            const findTicket = value => {
              const field = document.querySelector('#search');
              field.value = value;
              field.dispatchEvent(new Event('input'));
            };
            const done = {id:"t-1", title:"Published notes", status:"done"};
            window.ticketList = [done, {id:"t-2", title:"Plan release", status:"todo"},
              {id:"t-3", title:"Old approach", status:"cancelled"}];
            tickets.click();
            """)
        try await waitFor("""
            !completed.checked && completed.type === 'checkbox' &&
            completed.labels[0].innerText.trim() === 'Show completed' &&
            list.querySelectorAll('.row').length === 2 && list.innerText.includes('Cancelled') &&
            !list.innerText.includes('Published notes')
            """)
        try await view.evaluateJavaScript("findTicket('PUBLISHED')")
        try await waitFor("!list.querySelector('.row') && list.innerText.includes('Show completed')")
        try await view.evaluateJavaScript("completed.labels[0].click()")
        try await waitFor("completed.checked && list.querySelectorAll('.row').length === 1 && list.innerText.includes('Published notes')")
        try await view.evaluateJavaScript("findTicket(''); window.dispatchEvent(new Event('online')); void 0")
        try await waitFor("list.querySelectorAll('.row').length === 3 && list.innerText.includes('Done · 1')")
        try await view.evaluateJavaScript("completed.click(); findTicket('unrelated')")
        try await waitFor("list.innerText.includes('No matches') && !list.innerText.includes('Show completed')")
        try await view.evaluateJavaScript("window.ticketList = [done]; tickets.click()")
        try await waitFor("list.innerText.includes('Completed tickets are hidden') && !list.querySelector('.row')")
        try await view.evaluateJavaScript("window.ticketList = []; tickets.click()")
        try await waitFor("list.innerText.includes('No tickets yet')")
        try await view.evaluateJavaScript("completed.click(); document.querySelector('[data-tab=Chats]').click()")
        try await waitFor("completed.labels[0].hidden && list.innerText.includes('Conductor')")
        try await view.evaluateJavaScript("paired = false; window.dispatchEvent(new Event('online')); void 0")
        try await waitFor("!document.querySelector('#pair').hidden && !completed.checked")
    }

    @MainActor
    func testPhoneSessionInWebKit() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("document.querySelector('.row').click()")
        try await waitFor("document.querySelector('.copy')?.textContent.startsWith('forYou') && !document.querySelector('.copy script')")
        try await view.evaluateJavaScript("document.querySelector('#fullStream').click()")
        try await waitFor("document.querySelector('.copy')?.textContent.startsWith('fullStream')")
        try await view.evaluateJavaScript("document.querySelector('.bubble .quote').click()")
        try await waitFor("document.activeElement.dataset.itemId === 'source' && !document.querySelector('.quote img')")
        try await view.evaluateJavaScript("document.querySelector('.more').click()")
        try await waitFor("document.querySelector('[data-item-id=answer] .reply-action')")
        try await view.evaluateJavaScript("document.querySelector('.reply-action').click()")
        try await waitFor("document.querySelector('#reply-draft').textContent.includes('fullStream') && !document.querySelector('#reply-draft script')")
        try await view.evaluateJavaScript("document.querySelector('#forYou').click()")
        try await waitFor("!document.querySelector('#reply-draft').textContent.includes('fullStream')")
        try await view.evaluateJavaScript("document.querySelector('#reply-draft .quote').click()")
        try await waitFor("document.querySelector('.copy')?.textContent.startsWith('fullStream')")
        view.setFrameSize(NSSize(width: 360, height: 800))
        try await waitFor("document.documentElement.scrollWidth <= 360 && document.querySelector('#screen').scrollWidth <= 360")
        try await view.evaluateJavaScript("""
            const input = document.querySelector('#message');
            // Offscreen WKWebView does not deliver keyboard focus events.
            input.dispatchEvent(new FocusEvent('focus'));
            const hint = document.querySelector('#hint');
            window.compactComposer = !hint.offsetHeight && getComputedStyle(input.closest('form')).paddingBottom === '6px';
            input.value = 'é'.repeat(4200);
            input.dispatchEvent(new Event('input'));
            window.warningVisible = hint.offsetHeight > 0 && hint.textContent.includes('Shorten');
            input.dispatchEvent(new FocusEvent('blur'));
            window.rejectReply = true;
            input.value = 'Keep going';
            input.dispatchEvent(new Event('input'));
            document.querySelector('#send').click();
            """)
        try await waitFor("document.querySelector('#notice').textContent.includes('Reply refused') && !document.querySelector('#send').disabled")
        let compact = try await view.evaluateJavaScript("window.compactComposer && window.warningVisible")
        XCTAssertEqual(compact as? Bool, true)
        try await waitFor("input.value === 'Keep going' && !document.querySelector('#reply-draft').hidden")
        try await view.evaluateJavaScript("window.rejectReply = false; document.querySelector('#send').click()")
        try await waitFor("calls.filter(r => r.action === 'steer' && r.revision === 'first' && r.replyingTo === 'answer' && r.text === 'Keep going').length === 2 && !input.value && document.querySelector('#reply-draft').hidden")
        // Simulate the native chooser and paste payload. Decoding, canvas
        // conversion, blob previews and message submission use the real page.
        try await view.evaluateJavaScript("""
            const picker = document.querySelector('#picker');
            const attach = document.querySelector('#attach');
            const send = document.querySelector('#send');
            const previews = document.querySelector('#previews');
            const png = atob(document.querySelector('#mark').src.split(',')[1]);
            const file = new File([Uint8Array.from(png, c => c.charCodeAt(0))], 'private.png', {type:'image/png'});
            function transfer(image) {
              const transfer = new DataTransfer();
              transfer.items.add(image);
              return transfer;
            }
            function paste(image) {
              const event = new Event('paste', {cancelable:true});
              Object.defineProperty(event, 'clipboardData', {value:transfer(image)});
              input.dispatchEvent(event);
            }
            picker.click = () => {
              picker.files = transfer(file).files;
              picker.dispatchEvent(new Event('change'));
            };
            attach.click();
            """)
        try await waitFor("previews.querySelector('img')?.naturalWidth > 0 && !send.disabled")
        try await waitFor("!calls.some(r => r.images) && !picker.value && document.documentElement.scrollWidth <= 360")
        try await view.evaluateJavaScript("previews.querySelector('button').click()")
        try await waitFor("!previews.childElementCount && send.disabled")
        try await view.evaluateJavaScript("document.querySelector('.reply-action').click(); paste(file)")
        try await waitFor("previews.childElementCount === 1 && !send.disabled")
        try await view.evaluateJavaScript("""
            document.querySelector('#controls').click();
            document.querySelector('#detail button').click();
            """)
        try await waitFor("""
            calls.some(r => r.path === '/api/images' && r.device === 'paired' && r.action === 'send' && r.text === '' && r.replyingTo === 'answer' &&
              r.images.length === 1 && r.images[0].startsWith('data:image/png;base64,') &&
              !JSON.stringify(r).includes('private.png')) && !previews.childElementCount && send.disabled && document.querySelector('#reply-draft').hidden
            """)
        try await view.evaluateJavaScript("""
            input.value = 'Compare this';
            input.dispatchEvent(new Event('input'));
            paste(new File(['bad'], 'bad.svg', {type:'image/svg+xml'}));
            """)
        try await waitFor("!document.querySelector('#notice').hidden && !previews.childElementCount && input.value === 'Compare this'")
        try await view.evaluateJavaScript("document.querySelector('.reply-action').click(); paste(file)")
        try await waitFor("previews.childElementCount === 1 && !send.disabled")
        try await view.evaluateJavaScript("window.rejectImage = true; send.click()")
        try await waitFor("""
            document.querySelector('#notice').textContent.includes('Upload refused') &&
              input.value === 'Compare this' && previews.childElementCount === 1 && !send.disabled &&
              !document.querySelector('#reply-draft').hidden
            """)
        try await view.evaluateJavaScript("window.rejectImage = false; send.click()")
        try await waitFor("""
            calls.filter(r => r.action === 'steer' && r.images && r.text === 'Compare this' && r.replyingTo === 'answer').length === 2 &&
            !input.value && !previews.childElementCount && document.querySelector('#reply-draft').hidden
            """)
        try await view.evaluateJavaScript("paste(file)")
        try await waitFor("previews.childElementCount === 1")
        try await view.evaluateJavaScript("""
            document.querySelector('#back').click();
            document.querySelector('[data-tab=Review]').click();
            document.querySelector('.row').click();
            """)
        try await waitFor("document.querySelector('dialog').open && !document.querySelector('pre img')")
        try await view.evaluateJavaScript("revision = 'second'; window.dispatchEvent(new Event('online')); void 0")
        try await waitFor("!document.querySelector('dialog').open && !calls.some(r => r.action === 'approve')")
        try await view.evaluateJavaScript("paired = false; window.dispatchEvent(new Event('online')); void 0")
        try await waitFor("!document.querySelector('#pair').hidden && !document.body.innerText.includes('Orbit') && !document.querySelector('#content').childElementCount && !previews.childElementCount && !imageDrafts.size")
    }
}
