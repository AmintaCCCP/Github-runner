import XCTest
@testable import GithubRunnerCore

final class TokenStoreCopyTests: XCTestCase {
    func testKnownKeychainStatusCodesUseFriendlyChineseCopyWithoutRawNumbers() {
        let cases: [(Int32, String)] = [
            (-128, "取消"),
            (-25293, "身份验证"),
            (-25308, "解锁"),
            (-25299, "已存在"),
            (-25300, "未在钥匙串中找到"),
            (-25294, "钥匙串"),
            (-26275, "损坏")
        ]

        for (status, expectedKeyword) in cases {
            let error = TokenStoreError.keychainError(status)
            let description = error.errorDescription ?? ""
            XCTAssertTrue(
                description.contains(expectedKeyword),
                "状态码 \(status) 的文案应包含“\(expectedKeyword)”，实际为：\(description)"
            )
            XCTAssertFalse(
                description.contains("\(status)"),
                "主错误文案不应直接暴露原始状态码 \(status)：\(description)"
            )
            XCTAssertEqual(error.diagnosticCode, "Keychain OSStatus \(status)")
            XCTAssertNotNil(error.recoverySuggestion)
        }
    }

    func testUnknownKeychainStatusCodeHidesRawNumberInPrimaryDescription() {
        let error = TokenStoreError.keychainError(-99999)
        let description = error.errorDescription ?? ""
        XCTAssertTrue(description.contains("钥匙串"))
        XCTAssertFalse(description.contains("-99999"))
        XCTAssertEqual(error.diagnosticCode, "Keychain OSStatus -99999")
        XCTAssertNotNil(error.recoverySuggestion)
    }

    func testEncodingAndUnsupportedPlatformErrorsProvideChineseCopy() {
        let encodingError = TokenStoreError.encodingFailed
        XCTAssertTrue((encodingError.errorDescription ?? "").contains("令牌"))
        XCTAssertEqual(encodingError.diagnosticCode, "TOKEN_UTF8_ENCODE_FAILED")

        let unsupportedError = TokenStoreError.unsupportedPlatform
        XCTAssertTrue((unsupportedError.errorDescription ?? "").contains("macOS"))
        XCTAssertEqual(unsupportedError.diagnosticCode, "KEYCHAIN_UNSUPPORTED_PLATFORM")
    }
}
