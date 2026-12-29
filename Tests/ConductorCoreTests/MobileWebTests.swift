import AppKit
import WebKit
import XCTest
@testable import ConductorCore

final class MobileWebTests: XCTestCase {
    @MainActor
    func testAutomaticQRPairing() async throws {
        let (view, _) = try await pairedPhone(scan: true)
        let ok = try await view.evaluateJavaScript("""
            !location.search && !location.hash && calls.every(c => !c.urlSuffix) && calls[0].path === '/session' &&
            calls.filter(c => c.path === '/pair').length === 1 &&
            calls[2].path === '/projects' && calls[2].time - calls[1].time >= 1000 &&
            calls[1].code === '0123456789ABCDEFGHJKMNPQRS' && !document.querySelector('#code').value
            """)
        XCTAssertEqual(ok as? Bool, true)
    }

    @MainActor
    func testQueryCodeIgnoredAndScopedRequests() async throws {
        let (_, waitFor) = try await pairedPhone(queryCode: true)
        try await waitFor("""
            calls.every(c => c.requestID && !c.urlSuffix && c.credentials === 'same-origin' &&
              (c.path === '/api' ? c.project === 'one' : !c.project)) &&
            new Set(calls.map(c => c.requestID)).size === calls.length
            """)
    }

    @MainActor
    func testAppScopeAndDuplicateProjectNames() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("""
            window.projectList = [
              {id:"12345678-1000-4000-8000-000000000000", name:"Orbit", ready:true},
              {id:"12345678-2000-4000-8000-000000000000", name:"Orbit", ready:true}
            ];
            document.querySelector('#switch').click();
            """)
        try await waitFor("""
            document.querySelector('#pair small').textContent.includes('current and future projects hosted by this Conductor app') &&
            document.querySelector('#choices button:first-child strong')?.textContent === 'Orbit · 12345678-1' &&
            document.querySelector('#choices button:last-child strong')?.textContent === 'Orbit · 12345678-2'
            """)
        try await view.evaluateJavaScript("document.querySelector('#choices button:last-child').click()")
        try await waitFor("""
            document.querySelector('#project').textContent === 'Orbit · 12345678-2' &&
            calls.some(c => c.path === '/api' && c.project === projectList[1].id)
            """)
        try await view.evaluateJavaScript("document.querySelector('[data-tab=Review]').click(); document.querySelector('.row').click()")
        try await waitFor("document.querySelector('#detail').textContent.includes('Orbit · 12345678-2')")
    }

    @MainActor
    func testBrowserRejectsTerminalRoute() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("""
            post('/terminal', {action:'start'}).catch(() => window.blocked = true); void 0
            """)
        try await waitFor("window.blocked && !calls.some(c => c.path === '/terminal') && !document.body.innerText.includes('Terminal')")
    }

    @MainActor
    func testAutomaticRenewalAndDeviceReplacement() async throws {
        let (view, waitFor) = try await pairedPhone(restored: true)
        try await waitFor("calls.filter(c => c.path === '/renew' && c.device === 'paired').length === 1")
        try await view.evaluateJavaScript("""
            accessUntil = 0;
            refresh(); refresh(); void 0
            """)
        // Another tab already rotated the cookie. Rechecking the session suffices.
        try await waitFor("accessUntil > Date.now() && !renewal && calls.filter(c => c.path === '/renew').length === 1")
        try await view.evaluateJavaScript("""
            window.replacement = 'different'; accessUntil = 0;
            refresh(); void 0
            """)
        try await waitFor("!document.querySelector('#pair').hidden && !projectID && !snapshot && !deviceID")
    }

    @MainActor
    func testBootstrapAndPollRespectCooldown() async throws {
        let (view, waitFor) = try await pairedPhone(restored: true)
        try await waitFor("""
            calls.slice(0, 3).map(c => c.path).join() === "/session,/renew,/projects" &&
            calls[1].time - calls[0].time >= 1000 && calls[2].time - calls[1].time >= 1000
            """)
        try await view.evaluateJavaScript("""
            drafts.set("main", "Keep this"); window.limitPoll = true; refresh(); void 0
            """)
        try await waitFor("failures === 1 && deviceID && drafts.get('main') === 'Keep this'")
        try await view.evaluateJavaScript("refresh(); void 0")
        try await waitFor("""
            failures === 0 && drafts.get('main') === 'Keep this' &&
            calls.at(-1).time - calls.at(-2).time >= 1000
            """)
    }

    @MainActor
    func testUnconfirmedLogoutClearsStateAndWarnsAfterLostRenewalOrRefusal() async throws {
        for failure in ["window.loseRenewal = true; window.accessSeconds = accessUntil = 0",
                        "window.loseRenewal = 'invalid'; window.accessSeconds = accessUntil = 0",
                        "window.logoutStatus = 401", "window.logoutStatus = 429"] {
            let (view, waitFor) = try await pairedPhone()
            try await view.evaluateJavaScript("\(failure); signOut(); void 0")
            try await waitFor("""
                !deviceID && !snapshot && !expiresAt && !document.querySelector('#pair').hidden &&
                document.querySelector('#pair-error').textContent === 'Couldn’t confirm revocation. Revoke this device on the Mac.' &&
                calls.filter(c => c.path === '/forget').length === 1 &&
                calls.filter(c => c.path === '/logout').length === (window.loseRenewal ? 0 : 1)
                """)
        }
    }

    @MainActor
    func testPageHideDuringUncertainDisconnectBlocksAutomaticRestore() async throws {
        for path in ["/logout", "/renew"] {
            let (view, waitFor) = try await pairedPhone()
            try await view.evaluateJavaScript("""
                clearTimeout(pollTimer);
                if ('\(path)' === '/renew') window.accessSeconds = accessUntil = 0;
                const originalFetch = window.fetch;
                window.fetch = async (route, options) => {
                    if (route !== '\(path)') return originalFetch(route, options);
                    await new Promise(resolve => window.releaseLostResponse = resolve);
                    throw new TypeError("Response lost");
                };
                signOut().then(() => window.logoutSettled = true); void 0
                """)
            try await waitFor("window.releaseLostResponse")
            try await view.evaluateJavaScript("""
                window.dispatchEvent(new Event('pagehide'));
                window.beforeRestore = calls.length;
                releaseLostResponse(); void 0
                """)
            try await waitFor("window.logoutSettled")
            try await view.evaluateJavaScript("start(); void 0")
            try await waitFor("""
                disconnected() && !deviceID && !snapshot && calls.length === window.beforeRestore &&
                !document.querySelector('#pair').hidden &&
                document.querySelector('#pair-error').textContent.includes('confirm revocation')
                """)
        }
    }

    @MainActor
    func testTwoTabsQueuedReplacementSurvivesStaleReadAndLogoutCleanup() async throws {
        for rejected in ["/api", "/logout"] {
            let store = WKWebsiteDataStore.nonPersistent()
            let (old, waitOld) = try await pairedPhone(store: store)
            let (next, waitNext) = try await pairedPhone(restored: true, store: store)
            try await old.evaluateJavaScript("""
                clearTimeout(pollTimer);
                window.rejectNext = '\(rejected)';
                \(rejected == "/logout" ? "signOut()" : "refresh()"); void 0
                """)
            try await waitOld("window.releaseRejection")
            // Queue a new pairing behind the old request, before the old
            // tab can enqueue its cleanup. Both views use real Web Locks.
            try await next.evaluateJavaScript("""
                showPair(); window.replacement = 'replacement';
                document.querySelector('#code').value = '0123456789ABCDEFGHJKMNPQRS';
                document.querySelector('#pair-button').click();
                navigator.locks.query().then(state => window.queued = state.pending.some(l => l.name === sessionLock));
                void 0
                """)
            try await waitNext("window.queued")
            try await old.evaluateJavaScript("releaseRejection(); void 0")
            try await waitOld("!deviceID && !snapshot && !document.querySelector('#pair').hidden")
            try await waitNext("deviceID === 'replacement' && document.querySelector('#choices button')")
            try await old.evaluateJavaScript("navigator.locks.request(sessionLock, () => window.settled = true); void 0")
            try await waitOld("window.settled && !calls.some(c => c.path === '/forget') && !disconnected()")
            try await next.evaluateJavaScript("document.querySelector('#choices button').click()")
            try await waitNext("snapshot && deviceID === 'replacement' && localStorage.getItem('fixture-cookie') === 'replacement'")
            try await next.evaluateJavaScript("signOut(); void 0")
            try await waitNext("!deviceID && !localStorage.getItem('fixture-cookie') && !disconnected()")
        }
    }

    @MainActor
    func testPageHideQueuedBeforeLogoutLockRespectsReplacement() async throws {
        for replacement in [false, true] {
            let (view, waitFor) = try await pairedPhone()
            try await view.evaluateJavaScript("""
                clearTimeout(pollTimer);
                navigator.locks.request(sessionLock, () => new Promise(resolve => window.unlock = resolve));
                void 0
                """)
            try await waitFor("window.unlock")
            try await view.evaluateJavaScript("""
                signOut().then(() => window.logoutSettled = true);
                window.dispatchEvent(new Event('pagehide'));
                if (\(replacement)) recordPairing(owner('replacement'));
                unlock(); void 0
                """)
            try await waitFor("""
                window.logoutSettled && !calls.some(c => ['/logout', '/forget'].includes(c.path)) &&
                (\(replacement) ? sharedPairing() === owner('replacement') : disconnected())
                """)
        }
    }

    @MainActor
    func testReadOnlyStorageWarnsBeforeDisconnecting() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("""
            Storage.prototype.setItem = () => { throw new DOMException("Full", "QuotaExceededError"); };
            signOut(); void 0
            """)
        try await waitFor("""
            !deviceID && !snapshot && document.querySelector('#pair-error').textContent.includes('Revoke this device on the Mac') &&
            document.querySelector('#pair-error').textContent.includes('Clear this site') &&
            sharedPairing() === owner('paired') && !calls.some(c => ['/logout', '/forget'].includes(c.path))
            """)
    }

    @MainActor
    func testUnavailableStorageLeavesSharedCookiesUntouched() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("""
            Object.defineProperty(window, "localStorage", {get() { throw new Error("Unavailable"); }});
            window.logoutStatus = 401;
            signOut(); void 0
            """)
        try await waitFor("!deviceID && !snapshot && document.querySelector('#pair-error').textContent.includes('Clear this site')")
        let forgot = try await view.evaluateJavaScript("calls.some(c => c.path === '/forget')")
        XCTAssertEqual(forgot as? Bool, false)
        try await view.evaluateJavaScript("""
            document.querySelector('#code').value = '0123456789ABCDEFGHJKMNPQRS';
            document.querySelector('#pair-button').click();
            """)
        try await waitFor("""
            document.querySelector('#pair-error').textContent.includes('Allow site storage') &&
            calls.filter(c => c.path === '/pair').length === 1
            """)
    }

    @MainActor
    func testSwitchDropsDraftsAndLateHistory() async throws {
        let (view, waitFor) = try await pairedPhone()
        try await view.evaluateJavaScript("document.querySelector('.row').click()")
        try await waitFor("document.querySelector('.reply-action')")
        try await view.evaluateJavaScript("""
            document.querySelector('.reply-action').click();
            const field = document.querySelector('#message');
            field.value = 'Orbit draft';
            field.dispatchEvent(new Event('input'));
            window.pauseHistory = true;
            refresh(); void 0
            """)
        try await waitFor("window.releaseHistory")
        try await view.evaluateJavaScript("""
            document.querySelector('#switch').click();
            document.querySelector('#detail button').click()
            """)
        try await waitFor("document.querySelectorAll('#choices button').length === 2 && !field.value && !drafts.size && !replyDrafts.size")
        try await view.evaluateJavaScript("""
            window.pauseHistory = false;
            document.querySelectorAll('#choices button')[1].click()
            """)
        try await waitFor("document.querySelector('#project').textContent === 'Luna'")
        try await view.evaluateJavaScript("document.querySelector('.row').click()")
        try await waitFor("document.querySelector('.copy')?.textContent.startsWith('Luna')")
        try await view.evaluateJavaScript("releaseHistory(); void 0")
        try await waitFor("!field.value && !replyDrafts.size && document.querySelector('.copy')?.textContent.startsWith('Luna')")
        try await view.evaluateJavaScript("window.removed = true; refresh(); void 0")
        try await waitFor("!projectID && !snapshot && document.querySelector('#choices button') && !document.querySelector('.copy')")
        try await view.evaluateJavaScript("""
            window.removed = false;
            window.offlineProject = true;
            document.querySelector('#choices button').click()
            """)
        try await waitFor("!document.querySelector('#other-project').hidden")
        try await view.evaluateJavaScript("document.querySelector('#other-project').click()")
        try await waitFor("!projectID && document.querySelector('#choices button')")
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
    private func pairedPhone(scan: Bool = false, queryCode: Bool = false, restored: Bool = false,
                             store: WKWebsiteDataStore? = nil) async throws -> (WKWebView, (String) async throws -> Void) {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store ?? .nonPersistent()
        // Exercise the actual bundled page. Resolve all assets locally and replace
        // fetch before any application code runs. No network or Mac session.
        var html = String(decoding: try XCTUnwrap(MobileWeb.data(path: "/")), as: UTF8.self)
        for (path, type) in [("manifest.webmanifest", "application/manifest+json"), ("app.css", "text/css"),
                             ("app.js", "text/javascript"), ("icon-180.png", "image/png"), ("icon-192.png", "image/png")] {
            let data = try XCTUnwrap(MobileWeb.data(path: "/" + path))
            html = html.replacingOccurrences(of: "\"/\(path)\"", with: "\"data:\(type);base64,\(data.base64EncodedString())\"")
        }
        var fixture = #"""
        window.calls = [];
        window.paired = false;
        window.revision = "first";
        window.fetch = async (path, options) => {
          const req = JSON.parse(options.body);
          const project = options.headers["X-Mobile-Project"];
          calls.push({path, time:performance.now(), device:options.headers["X-Mobile-Device"], project, credentials:options.credentials,
            requestID:options.headers["X-Request-ID"], urlSuffix:location.search + location.hash, ...req});
          if (window.sharedFixture) {
            // Model the browser's shared cookie jar, independently of the
            // app's ownership record. Only the mock server reads this key.
            const cookie = localStorage.getItem("fixture-cookie");
            if (path === "/pair") localStorage.setItem("fixture-cookie", window.replacement || "paired");
            else if (path === "/forget") localStorage.removeItem("fixture-cookie");
            else if (!cookie || (options.headers["X-Mobile-Device"] && cookie !== options.headers["X-Mobile-Device"])) {
              return new Response("{}", {status:401});
            } else if (window.rejectNext === path) {
              window.rejectNext = null;
              await new Promise(resolve => window.releaseRejection = resolve);
              return new Response("{}", {status:401});
            } else if (path === "/logout") localStorage.removeItem("fixture-cookie");
            paired = true;
          }
          if (path === "/pair") paired = true;
          if (path === "/renew" && window.loseRenewal) {
            if (window.loseRenewal === "invalid") return new Response("{}");
            throw new TypeError("Disconnected");
          }
          if (path === "/logout") return new Response("{}", {status:window.logoutStatus || 200});
          if (path === "/forget") return new Response("{}");
          if (window.limitPoll && req.action === "snapshot") {
            window.limitPoll = false;
            return new Response("{}", {status:429, headers:{"Retry-After":"1"}});
          }
          if (!paired) return new Response("{}", {status:401});
          const reply = {id:req.id, deviceID:window.replacement || "paired", ok:true, expires_in:window.accessSeconds ?? 900, durationHours:168, expiresAt:Date.now()/1000 + (path === "/renew" ? 604800 : 3600)};
          if (path === "/renew") window.accessSeconds = reply.expires_in = 900;
          if (path === "/projects") reply.projects = window.projectList || [
            {id:"one", name:"Orbit", ready:true}, {id:"two", name:"Luna", ready:true}
          ];
          if (path === "/api" && window.offlineProject) throw new TypeError("Offline");
          if (path === "/api" && window.removed) return new Response("{}", {status:403});
          if (req.action === "history" && window.pauseHistory) await new Promise(resolve => window.releaseHistory = resolve);
          if (req.images && window.rejectImage) {
            reply.ok = false;
            reply.error = "Upload refused";
          }
          if (req.action === "snapshot") reply.snapshot = {
            project:project === "two" ? "Luna" : "Orbit", ready:true, tickets:window.ticketList || [],
            threads:[{id:"main", name:"Conductor", role:"conductor", running:true, status:"Working",
              revision, actions:["steer","send","approve","decline"]}],
            approvals:[{id:"only-once",agentID:"main",command:"echo <img src=x>"}]
          };
          if (req.action === "history") reply.history = req.before === "2" ? [
            {id:"1", itemID:"source", kind:"assistant", text:"Older message", timestamp:500}
          ] : [
            {id:"25", itemID:"answer", kind:"assistant", text:(project === "two" ? "Luna " : "")+req.audience+" <script>unsafe</script>", timestamp:1000,
              reply:{itemID:"source", authorName:"You", excerpt:"Older <img src=x>", before:"2"}}
          ];
          if (req.replyingTo && window.rejectReply) { reply.ok = false; reply.error = "Reply refused"; }
          return new Response(JSON.stringify(reply));
        };
        """#
        if restored { fixture += "\nwindow.paired = true; window.accessSeconds = 0;" }
        if store != nil { fixture += "\nwindow.sharedFixture = true;" }
        config.userContentController.addUserScript(WKUserScript(source: fixture, injectionTime: .atDocumentStart,
                                                                 forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        let query = (scan || queryCode) ? (scan ? "#" : "?") + "code=0123456789ABCDEFGHJKMNPQRS" : ""
        view.loadHTMLString(html, baseURL: URL(string: "https://localhost/" + query))
        func waitFor(_ expression: String) async throws {
            for _ in 0..<160 {
                if try await view.evaluateJavaScript("Boolean(\(expression))") as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(30))
            }
            throw ConductorError("Timed out waiting for \(expression)")
        }
        if !scan && !restored {
            try await waitFor("document.querySelector('#pair')?.hidden === false")
            if queryCode {
                try await waitFor("!location.search && !document.querySelector('#code').value && !calls.some(c => c.path === '/pair')")
            }
            try await view.evaluateJavaScript("document.querySelector('#code').value='0123456789ABCDEFGHJKMNPQRS'; document.querySelector('#pair-button').click()")
        }
        try await waitFor("document.querySelector('#choices button') && !calls.some(c => c.path.startsWith('/api'))")
        try await view.evaluateJavaScript("document.querySelector('#choices button').click()")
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
            calls.some(r => r.path === '/api/images' && r.project === 'one' && r.device === 'paired' && r.action === 'send' && r.text === '' && r.replyingTo === 'answer' &&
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
