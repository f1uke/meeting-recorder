import XCTest
@testable import Meeting

final class DictationEngineSelectionTests: XCTestCase {
    private func route(_ engine: DictationEngine, key: String = "", installed: Bool) -> DictationRoute {
        DictationProviderFactory.route(config: DictationProviderConfig(
            engine: engine, geminiKey: key, geminiModel: "gemini-2.5-pro", glossary: "",
            poopeyInstalled: installed
        ))
    }

    private func isLive(_ r: DictationRoute) -> Bool {
        if case .live = r { return true }
        return false
    }

    private func clipProvider(_ r: DictationRoute) -> TranscriptionProvider? {
        if case .clip(let p) = r { return p }
        return nil
    }

    func test_poopeySelected_installed_typesLive() {
        XCTAssertTrue(isLive(route(.poopeyASR, installed: true)))
    }

    func test_poopeySelected_notInstalled_fallsBackToLocalClip() {
        XCTAssertTrue(clipProvider(route(.poopeyASR, installed: false)) is LocalProvider)
    }

    func test_geminiSelected_withKey_usesGeminiClip_evenWhenPoopeyInstalled() {
        XCTAssertTrue(clipProvider(route(.gemini, key: "abc", installed: true)) is GeminiProvider)
    }

    func test_geminiSelected_noKey_usesPoopeyWhenInstalled_elseLocal() {
        XCTAssertTrue(isLive(route(.gemini, installed: true)))
        XCTAssertTrue(clipProvider(route(.gemini, installed: false)) is LocalProvider)
    }

    func test_fallbackProvider_isLocalTurbo() {
        XCTAssertTrue(DictationProviderFactory.fallbackProvider() is LocalProvider)
    }
}
