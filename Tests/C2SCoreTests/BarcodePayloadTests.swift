import XCTest
@testable import C2SCore

final class BarcodePayloadTests: XCTestCase {

    private func urlValue(_ s: String) -> URL? {
        if case .url(let u) = BarcodePayload.classify(s).content { return u }
        return nil
    }
    private func isText(_ s: String) -> Bool {
        if case .text = BarcodePayload.classify(s).content { return true }
        return false
    }

    func testHTTPAndHTTPSAreURLs() {
        XCTAssertEqual(urlValue("http://example.com"), URL(string: "http://example.com"))
        XCTAssertEqual(urlValue("https://example.com/path?q=1"),
                       URL(string: "https://example.com/path?q=1"))
    }

    /// scheme 大小写不敏感(部分二维码全大写编码)。
    func testUppercaseSchemeIsURL() {
        XCTAssertNotNil(urlValue("HTTPS://Example.com"))
    }

    /// 解码常带首尾空白/换行 —— 分类前必须 trim,否则 URL 解析失败误判为文本。
    func testWhitespaceIsTrimmedBeforeParsing() {
        XCTAssertNotNil(urlValue("  https://example.com\n"))
    }

    func testBareDomainIsText() { XCTAssertTrue(isText("example.com")) } // scheme 为 nil
    func testPlainTextIsText() { XCTAssertTrue(isText("hello world")) } // macOS14 宽松解析也不得误判
    func testEmptyIsText() { XCTAssertTrue(isText("")) }

    func testMailtoIsEmail() {
        let res = BarcodePayload.classify("mailto:a@b.com?subject=Hi")
        XCTAssertEqual(res.content, .email(address: "a@b.com",
                                           url: URL(string: "mailto:a@b.com?subject=Hi")!))
    }

    func testTelIsPhone() {
        let res = BarcodePayload.classify("tel:+8613800000000")
        XCTAssertEqual(res.content, .phone(number: "+8613800000000",
                                           url: URL(string: "tel:+8613800000000")!))
    }

    func testWifiParsesSSIDAndPassword() {
        let raw = "WIFI:S:My\\;Net;T:WPA;P:sec\\:ret;;"
        let res = BarcodePayload.classify(raw)
        XCTAssertEqual(res.content, .wifi(ssid: "My;Net", password: "sec:ret", security: "WPA"))
        XCTAssertEqual(res.payload, raw)
    }

    func testOpenWifiHasNilPasswordAndSecurity() {
        let res = BarcodePayload.classify("WIFI:S:CafeGuest;T:nopass;;")
        XCTAssertEqual(res.content, .wifi(ssid: "CafeGuest", password: nil, security: nil))
    }

    func testVCardAndMeCardAreContacts() {
        let vcard = "BEGIN:VCARD\nVERSION:3.0\nFN:Alice Tanaka\nEND:VCARD"
        XCTAssertEqual(BarcodePayload.classify(vcard).content,
                       .contact(name: "Alice Tanaka", raw: vcard))

        let mecard = "MECARD:N:Bob Smith;TEL:12345;;"
        XCTAssertEqual(BarcodePayload.classify(mecard).content,
                       .contact(name: "Bob Smith", raw: mecard))
    }
}
