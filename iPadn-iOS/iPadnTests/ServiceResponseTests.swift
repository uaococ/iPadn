import XCTest
@testable import iPadn

@MainActor
final class ServiceResponseTests: XCTestCase {
    /// Assertions below check the Chinese copy: pin the language instead of
    /// following whatever the simulator is set to. Set `locale:` on the
    /// formatting calls whose numbers or currency symbols are asserted.
    override func setUp() {
        super.setUp()
        AppText.locale = Locale(identifier: "zh-Hans")
    }

    /// Reduced from the public Apple response captured on 2026-11-08. Both
    /// the Document/Protocol envelope and the flat bag differ from the old mocks.
    private let bag = Data(#"""
    <?xml version="1.0" encoding="UTF-8" standalone="no"?>
    <Document xmlns="http://www.apple.com/itms/">
    <Protocol>
    <plist version="1.0"><dict>
    <key>authenticateAccount</key><string>https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate</string>
    <key>sign-sap-version</key><integer>200</integer>
    <key>afds-enabled</key><true/>
    <key>ampMusicAPIDomains</key><dict><key>catalog</key><string>amp-api-edge.music.apple.com</string></dict>
    </dict></plist></Protocol></Document>
    """#.utf8)

    func testActualAppleEnvelopeAndFlatBag() throws {
        XCTAssertThrowsError(try PropertyListSerialization.propertyList(from: bag, format: nil), "Reproduces NSCocoaErrorDomain 3840 in 1.7.4")
        let raw = try ApplePropertyList.dictionary(bag)
        XCTAssertEqual(raw["sign-sap-version"] as? Int, 200)
        XCTAssertEqual(raw["afds-enabled"] as? Bool, true)
        XCTAssertNotNil(raw["ampMusicAPIDomains"] as? [String: Any])
        XCTAssertEqual(try AppleAuthentication.endpoint(from: bag).absoluteString,
            "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate/")
    }

    func testStandardAndBinaryBagsStillWork() throws {
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            let data = try PropertyListSerialization.data(fromPropertyList: ["urlBag": ["authenticateAccount":
                "https://p25-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate"]], format: format, options: 0)
            XCTAssertEqual(try AppleAuthentication.endpoint(from: data).host, "p25-buy.itunes.apple.com")
        }
    }

    func testWrappedLoginChallengeAndCredentialData() throws {
        let xml = #"<Document xmlns="http://www.apple.com/itms/"><key>customerMessage</key><string>MZFinance.BadLogin.Configurator_message</string><key>failureType</key><string></string></Document>"#
        let raw = try ApplePropertyList.dictionary(Data(xml.utf8))
        guard case .verificationRequired? = AppleLoginResponse.failure(raw, submittedCode: false) as? AppleLoginError else {
            return XCTFail("Document-wrapped 2FA must reach the existing challenge handler")
        }
        let data = Data(#"<Document><Protocol><dict><key>passwordToken</key><string>a&amp;b&lt;c&gt;</string><key>blob</key><data>YWJj</data><key>ids</key><array><integer>42</integer></array></dict></Protocol></Document>"#.utf8)
        let credentials = try ApplePropertyList.dictionary(data)
        XCTAssertEqual(credentials["passwordToken"] as? String, "a&b<c>")
        XCTAssertEqual(credentials["blob"] as? Data, Data("abc".utf8))
        XCTAssertEqual(credentials["ids"] as? [Int], [42])

        XCTAssertEqual(StoreService.storefrontIdentifier("143465,34"), "143465")
        XCTAssertEqual(StoreService.country(forStorefront: "143465,34"), "CN")
        XCTAssertEqual(StoreService.country(forStorefront: "143441-1,29"), "US")

        let amdFailure = AppleLoginResponse.failure(["customerMessage": "AMD-Action::SP"], submittedCode: false)
        XCTAssertNotNil(amdFailure)
        XCTAssertFalse(amdFailure?.localizedDescription.contains("AMD-Action") == true)

        XCTAssertNil(AppleLoginResponse.failure(["dsPersonId": "10001", "passwordToken": "token"], submittedCode: false))
    }

    func testMalformedOrHTMLWrappedResponsesAreRejected() {
        for text in ["<Document><Protocol>", "<html><plist><dict/></plist></html>",
                     "<Document><script>ignored</script><dict/></Document>", "<Document><string>not a dictionary</string></Document>"] {
            XCTAssertThrowsError(try ApplePropertyList.dictionary(Data(text.utf8)))
        }
    }

    func testConfigurationDiagnosticPreservesMetadataAndReason() async throws {
        var reports: [String] = []
        _ = try await AppleAuthentication.configuration(guid: "AABBCCDDEEFF", send: { url in
            (self.bag, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, report: { reports.append($0) })
        XCTAssertTrue(reports.last?.contains("format=apple-document") == true)
        XCTAssertTrue(reports.last?.contains("result=valid") == true)
        reports = []
        do {
            _ = try await AppleAuthentication.configuration(guid: "AABBCCDDEEFF", send: { url in
                (Data("<Document><dict/></Document>".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, report: { reports.append($0) })
            XCTFail("Missing endpoint must fail with an explicit diagnostic")
        } catch { XCTAssertTrue(error is AppleAuthentication.ConfigurationError) }
        XCTAssertTrue(reports.last?.contains("configuration-missingEndpoint") == true)
        XCTAssertFalse(reports.joined().contains("AABBCCDDEEFF"))
    }

}
