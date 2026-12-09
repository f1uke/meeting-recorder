import XCTest
@testable import Meeting

final class PoopeyProtocolTests: XCTestCase {
    func test_frame_isLittleEndianCountThenFloat32Samples() {
        let data = PoopeyProtocol.frame([1.0, -0.5])
        XCTAssertEqual(Array(data.prefix(4)), [2, 0, 0, 0])
        let samples = data.dropFirst(4).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        XCTAssertEqual(samples, [1.0, -0.5])
        XCTAssertEqual(PoopeyProtocol.endOfUtterance, Data([0, 0, 0, 0]))
    }

    func test_parse_readyDeltaAndFinal() throws {
        XCTAssertEqual(try PoopeyProtocol.parse(line: #"{"ready": true}"#), .ready)
        XCTAssertEqual(try PoopeyProtocol.parse(line: #"{"delta": "มี"}"#), .delta("มี"))
        XCTAssertEqual(
            try PoopeyProtocol.parse(line: #"{"delta": "error", "final": "มีerror", "done": true}"#),
            .final(delta: "error", text: "มีerror")
        )
    }

    func test_parse_rejectsGarbage() {
        XCTAssertThrowsError(try PoopeyProtocol.parse(line: "Traceback (most recent call last):"))
        XCTAssertThrowsError(try PoopeyProtocol.parse(line: #"{"other": 1}"#))
    }
}

final class LiveTextSpacerTests: XCTestCase {
    private func typed(_ deltas: [String]) -> String {
        var spacer = LiveTextSpacer()
        return deltas.map { spacer.push($0) }.joined()
    }

    func test_spaceAtThaiLatinBoundaries_acrossDeltas() {
        XCTAssertEqual(typed(["มันก็จะมี", "error", "บอกว่า"]), "มันก็จะมี error บอกว่า")
    }

    func test_spaceAtBoundary_insideOneDelta() {
        XCTAssertEqual(typed(["มีsectionเข้าใช้งาน"]), "มี section เข้าใช้งาน")
    }

    func test_modelSpacesBetweenLatinWords_areKept_andNotDoubled() {
        XCTAssertEqual(typed(["แบบ", "feature flag", " ", "เลย"]), "แบบ feature flag เลย")
    }

    func test_thaiCombiningMarks_stayWithTheirBase() {
        XCTAssertEqual(typed(["นี้", "ครับ"]), "นี้ครับ")
        XCTAssertEqual(typed(["ที่", "API"]), "ที่ API")
    }

    func test_leadingWhitespace_isDropped() {
        XCTAssertEqual(typed([" ", " hello"]), "hello")
    }

    func test_concatenationOfTypedChunks_equalsSpacedFinal() {
        let deltas = ["พอเข้าไป", "ดู", "มี", "error", "บอกว่า", "เก้าสิบ"]
        var whole = LiveTextSpacer()
        XCTAssertEqual(typed(deltas), whole.push(deltas.joined()))
    }
}
