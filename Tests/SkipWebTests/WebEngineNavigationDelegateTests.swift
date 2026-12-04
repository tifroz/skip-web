// Copyright 2024–2026 Skip
#if os(iOS) && !SKIP
import XCTest
import WebKit
@testable import SkipWeb

final class WebEngineNavigationDelegateTests: XCTestCase {
    @MainActor
    private final class RecordingNavigationDelegate: SkipWebNavigationDelegate {
        var requestedURLs: [URL] = []
        var rejectedURL: URL?
        var events: [String] = []

        func webEngine(_ engine: WebEngine, shouldOverrideURLLoading url: URL) -> Bool {
            requestedURLs.append(url)
            return url == rejectedURL
        }

        func webEngineDidStartProvisionalNavigation(_ engine: WebEngine) {
            events.append("started")
        }

        func webEngineDidCommitNavigation(_ engine: WebEngine) {
            events.append("committed")
        }

        func webEngineDidFinishNavigation(_ engine: WebEngine) {
            events.append("finished")
        }

        func webEngine(_ engine: WebEngine, didFailNavigation error: Error) {
            events.append("failed")
        }
    }

    @MainActor
    func testLoadForwardsNavigationCallbacksToConfigurationDelegate() async throws {
        let delegate = RecordingNavigationDelegate()
        let configuration = WebEngineConfiguration(navigationDelegate: delegate)
        let engine = WebEngine(configuration: configuration)
        let url = try XCTUnwrap(URL(string: "about:blank"))

        try await engine.load(url: url)

        XCTAssertEqual(delegate.requestedURLs, [url])
        XCTAssertEqual(delegate.events, ["started", "committed", "finished"])
        XCTAssertFalse(engine.hasPendingURLLoad)
    }

    @MainActor
    func testRedirectReturningDefaultHandlingConsultsTheNavigationDelegate() async throws {
        let server = try WebsiteDataTestServer()
        let finalURL = try await server.start()
        defer { server.stop() }
        let initialURL = finalURL.deletingLastPathComponent().appendingPathComponent("redirect")
        let delegate = RecordingNavigationDelegate()
        delegate.rejectedURL = finalURL
        let config = WebEngineConfiguration(navigationDelegate: delegate)
        var redirects: [WebMainFrameNavigationOrigin] = []
        config.mainFrameNavigationPolicy = { _, url, origin in
            if url == initialURL { return .allowUserNavigation }
            redirects.append(origin)
            return .performDefaultHandling
        }
        let engine = WebEngine(configuration: config)
        do {
            try await engine.load(url: initialURL)
            XCTFail("The delegate rejected the final URL")
        } catch {
            XCTAssertEqual((error as NSError).domain, "WebKitErrorDomain")
        }
        XCTAssertEqual(redirects, [.redirectOfUserNavigation])
        XCTAssertEqual(delegate.requestedURLs, [finalURL])
        XCTAssertNil(engine.committedNavigationURL)
    }

    @MainActor
    func testHostCommandIsBoundToOneTargetAndCommitEndsItsRedirectPermission() throws {
        let target = try XCTUnwrap(URL(string: "https://example.test/watch"))
        let configuration = WebEngineConfiguration()
        var origins: [WebMainFrameNavigationOrigin] = []
        configuration.mainFrameNavigationPolicy = { _, _, origin in
            origins.append(origin)
            return origin == .hostCommand ? .allowUserNavigation : .performDefaultHandling
        }
        let engine = WebEngine(configuration: configuration)
        engine.prepareHostNavigation(target)
        XCTAssertEqual(engine.mainFrameDecision(for: target, origin: .page), .allowUserNavigation)
        XCTAssertTrue(engine.followsUserNavigation)
        engine.endMainFrameNavigation(committed: target)
        XCTAssertFalse(engine.followsUserNavigation)
        XCTAssertEqual(engine.mainFrameDecision(for: target, origin: .page), .performDefaultHandling)
        XCTAssertEqual(origins, [.hostCommand, .page])
        XCTAssertNil(configuration.popupChildMirroredConfiguration().mainFrameNavigationPolicy)
    }

    @MainActor
    func testFailureOfReplacedNavigationPreservesCurrentPermission() throws {
        let config = WebEngineConfiguration()
        config.mainFrameNavigationPolicy = { _, _, _ in .allowUserNavigation }
        let engine = WebEngine(configuration: config)
        let delegate = try XCTUnwrap(engine.webView.navigationDelegate)
        let first = try XCTUnwrap(engine.webView.loadHTMLString("one", baseURL: nil))
        let second = try XCTUnwrap(engine.webView.loadHTMLString("two", baseURL: nil))
        let target = try XCTUnwrap(URL(string: "https://example.test/two"))
        _ = engine.mainFrameDecision(for: target, origin: .hostCommand)
        delegate.webView?(engine.webView, didStartProvisionalNavigation: first)
        engine.prepareHostNavigation(target, userSelected: false)
        XCTAssertFalse(engine.followsUserNavigation)
        _ = engine.mainFrameDecision(for: target, origin: .hostCommand)
        delegate.webView?(engine.webView, didStartProvisionalNavigation: second)
        delegate.webView?(engine.webView, didFailProvisionalNavigation: first, withError: URLError(.cancelled))
        XCTAssertTrue(engine.followsUserNavigation)
        delegate.webView?(engine.webView, didFailProvisionalNavigation: second, withError: URLError(.cancelled))
        XCTAssertFalse(engine.followsUserNavigation)
    }

    @MainActor
    func testOldFailureBeforeReplacementStartsStillChecksItsResponse() async throws {
        guard #unavailable(iOS 27) else { throw XCTSkip("Exercises WebKit's deferred action policy before iOS 27") }
        let server = try WebsiteDataTestServer()
        let url = try await server.start()
        defer { server.stop() }
        let config = WebEngineConfiguration()
        config.mainFrameNavigationPolicy = { _, _, origin in
            origin == .hostCommand ? .allowUserNavigation : .cancel
        }
        let engine = WebEngine(configuration: config)
        let old = try XCTUnwrap(WKWebView().loadHTMLString("previous", baseURL: nil))
        _ = engine.mainFrameDecision(for: url, origin: .hostCommand)
        engine.startedMainFrameNavigation(old)

        let checked = expectation(description: "Replacement response checked")
        let delegate = OverlappingLoadDelegate(engine: engine, old: old, checked: checked)
        let view = WKWebView()
        view.navigationDelegate = delegate
        view.load(URLRequest(url: url))
        await fulfillment(of: [checked], timeout: 5)
        withExtendedLifetime(delegate) {}
    }

    @MainActor
    private final class OverlappingLoadDelegate: NSObject, WKNavigationDelegate {
        let engine: WebEngine
        let old: WKNavigation
        let checked: XCTestExpectation

        init(engine: WebEngine, old: WKNavigation, checked: XCTestExpectation) {
            self.engine = engine
            self.old = old
            self.checked = checked
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let policy = await engine.iosMainFrameDecision(action)
            XCTAssertEqual(policy, .allow)
            engine.finishedMainFrameNavigation(old)
            return .allow
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            engine.startedMainFrameNavigation(navigation)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            XCTAssertTrue(engine.shouldCancelMainFrameResponse(response) { _ in false })
            checked.fulfill()
            return .cancel
        }
    }

    @MainActor
    func testRejectedProfileFinishesPendingURLLoad() async {
        let engine = WebEngine(configuration: WebEngineConfiguration(profile: .named("")))
        do {
            try await engine.load(url: URL(string: "about:blank")!)
            XCTFail("Invalid profile should reject navigation")
        } catch {
            XCTAssertTrue(engine.hasRequestedContent)
            XCTAssertFalse(engine.hasPendingURLLoad)
            XCTAssertNil(engine.url)
        }
    }
    @MainActor
    func testCancelledLoadCannotClearReplacementReservation() async throws {
        let started = expectation(description: "First navigation started")
        let handler = StalledSchemeHandler(started: started)
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: "pending-test")
        let engine = WebEngine(webView: WKWebView(frame: .zero, configuration: configuration))
        let first = Task { try await engine.load(url: URL(string: "pending-test://first")!) }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(engine.hasPendingURLLoad)

        engine.stopLoading()
        let navigator = WebViewNavigator()
        navigator.webEngine = engine
        navigator.load(url: URL(string: "pending-test://replacement")!)
        do {
            try await first.value
            XCTFail("Stopped navigation should fail")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(engine.hasPendingURLLoad, "Old completion must preserve the replacement")
        engine.stopLoading()
        XCTAssertFalse(engine.hasPendingURLLoad)
    }

    @MainActor
    func testContentProcessTerminationFinishesPendingURLLoad() async throws {
        let started = expectation(description: "Navigation started")
        let handler = StalledSchemeHandler(started: started)
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: "pending-test")
        let engine = WebEngine(webView: WKWebView(frame: .zero, configuration: configuration))
        let load = Task { try await engine.load(url: URL(string: "pending-test://terminated")!) }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(engine.hasPendingURLLoad)
        engine.webView.navigationDelegate?.webViewWebContentProcessDidTerminate?(engine.webView)
        do {
            try await load.value
            XCTFail("Terminated content process should fail navigation")
        } catch {
            XCTAssertEqual((error as NSError).domain, WKErrorDomain)
            XCTAssertEqual((error as NSError).code, WKError.webContentProcessTerminated.rawValue)
        }
        XCTAssertFalse(engine.hasPendingURLLoad)
        engine.stopLoading()
    }

    /// Holds real WebKit navigation open until the test cancels it or reports termination.
    private final class StalledSchemeHandler: NSObject, WKURLSchemeHandler {
        private var started: XCTestExpectation?

        init(started: XCTestExpectation) { self.started = started }

        func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
            started?.fulfill()
            started = nil
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
    }

}
#endif
