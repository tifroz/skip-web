// Copyright 2023-2026 Skip
#if os(iOS) && !SKIP
import XCTest
import WebKit
@testable import SkipWeb

/// Checks compiled WebKit behavior, since accepted rule JSON can still match no domains.
@MainActor
final class WebContentBlockerWhitelistTests: XCTestCase {
    private final class RecordingController: WKUserContentController {
        var removedLists = 0
        override func remove(_ contentRuleList: WKContentRuleList) {
            removedLists += 1
            super.remove(contentRuleList)
        }
    }

    func testSharedControllerKeepsItsInstalledRulesDuringAnAllowedLoad() async throws {
        let server = try WebsiteDataTestServer()
        let url = try await server.start()
        defer { server.stop() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try #"[{"trigger":{"url-filter":"unused"},"action":{"type":"block"}}]"#
            .write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let controller = RecordingController()
        let nativeConfig = WKWebViewConfiguration()
        nativeConfig.userContentController = controller
        let config = WebEngineConfiguration(contentBlockers: .init(iOSRuleListPaths: [file.path]))
        config.mainFrameNavigationPolicy = { _, _, _ in .allow }
        let first = WebEngine(configuration: config, webView: WKWebView(frame: .zero, configuration: nativeConfig))
        var sibling: WebEngine? = WebEngine(configuration: config, webView: WKWebView(frame: .zero, configuration: nativeConfig))
        try await first.load(url: url)
        withExtendedLifetime(sibling) {}
        XCTAssertEqual(controller.removedLists, 0)
        sibling = nil
        try await first.load(url: url)
        XCTAssertGreaterThan(controller.removedLists, 0)
    }

    func testPermittedDocumentStillAppliesItsCosmeticRules() async throws {
        let server = try WebsiteDataTestServer()
        let url = try await server.start()
        defer { server.stop() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let rules = """
        [
          {"trigger":{"url-filter":"fixture$","resource-type":["document"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":"fixture$","resource-type":["document"]},"action":{"type":"css-display-none","selector":"body"}}
        ]
        """
        try rules.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let config = WebEngineConfiguration(contentBlockers: .init(iOSRuleListPaths: [file.path]))
        config.mainFrameNavigationPolicy = { _, _, _ in .allow }
        let engine = WebEngine(configuration: config)
        try await engine.load(url: url)
        XCTAssertEqual(server.requestCount(for: "/fixture"), 1)
        let display = try await engine.webView.evaluateJavaScript("getComputedStyle(document.body).display")
        XCTAssertEqual(display as? String, "none")
    }

    func testPermittedDocumentKeepsSubresourceAndChildFrameBlocks() throws {
        let source = """
        [
          {"trigger":{"url-filter":"all"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"top","load-context":["top-frame"],"resource-type":["document","image"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":"exception"},"action":{"type":"ignore-previous-rules"}}
        ]
        """
        let variant = WebContentBlockerConfiguration.augmentedIOSRuleListContent(source,
            whitelistedDomains: [], allowTopDocument: true)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(variant.utf8)) as? [[String: Any]])
        let triggers = rules.compactMap { $0["trigger"] as? [String: Any] }
        XCTAssertEqual(triggers.compactMap { $0["url-filter"] as? String }, ["all", "top", "exception"],
            "A rule list at WebKit's size limit must still fit after excluding top documents")
        guard triggers.count == 3 else { return }
        let subresources = try XCTUnwrap(triggers[0]["resource-type"] as? [String])
        XCTAssertTrue(subresources.contains("raw"))
        XCTAssertFalse(subresources.contains("document"))
        XCTAssertFalse(subresources.contains("top-document"))
        XCTAssertTrue(subresources.contains("child-document"))
        XCTAssertEqual(triggers[1]["load-context"] as? [String], ["top-frame"])
        XCTAssertEqual(triggers[1]["resource-type"] as? [String], ["image"])
    }

    func testCompiledExemptionsMatchExactAndSubdomainPages() async throws {
        let cases: [(String, [String], String)] = [
            ("video.example.com", [], "none"),
            ("video.example.com", ["example.com", "*.example.com"], "block"),
            ("example.com", ["example.com", "*.example.com"], "block"),
            ("example.com", ["*.example.com"], "none"),
            ("video.example.com", ["example.com"], "none"),
            ("badexample.com", ["example.com", "*.example.com"], "none"),
            ("example.com.evil.test", ["example.com", "*.example.com"], "none")
        ]
        for (host, domains, expected) in cases {
            let content = WebContentBlockerConfiguration.augmentedIOSRuleListContent(
                ##"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":"#target"}}]"##,
                whitelistedDomains: domains)
            let identifier = "whitelist-test-\(UUID().uuidString)"
            let ruleStore = WKContentRuleListStore.default()!
            let rule = try await ruleStore.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: content)
            let configuration = WKWebViewConfiguration()
            configuration.userContentController.add(try XCTUnwrap(rule))
            let webView = WKWebView(frame: .zero, configuration: configuration)
            let loader = WhitelistPageLoader()
            webView.navigationDelegate = loader
            await loader.load(webView, host: host)
            let display = try await webView.evaluateJavaScript("getComputedStyle(document.getElementById('target')).display")
            XCTAssertEqual(display as? String, expected, "host=\(host) domains=\(domains)")
            try await ruleStore.removeContentRuleList(forIdentifier: identifier)
        }
    }

    func testPopupPatternsMatchSourceSitesAndRejectLookalikeHosts() {
        let patterns = WebContentBlockerConfiguration.whitelistTopURLs(from: ["example.com"], includesBareSubdomains: true)
        for url in ["https://example.com/", "https://video.example.com:8443/page"] {
            XCTAssertTrue(patterns.contains { url.range(of: $0, options: .regularExpression) != nil })
        }
        for url in ["https://badexample.com/", "https://example.com.evil.test/", "https://example.com@evil.test/"] {
            XCTAssertFalse(patterns.contains { url.range(of: $0, options: .regularExpression) != nil })
        }
    }
}

@MainActor
private final class WhitelistPageLoader: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?

    func load(_ webView: WKWebView, host: String) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            webView.loadHTMLString("<html><body><div id='target'>Target</div></body></html>",
                baseURL: URL(string: "https://\(host)/"))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        continuation?.resume()
        continuation = nil
    }
}
#endif
