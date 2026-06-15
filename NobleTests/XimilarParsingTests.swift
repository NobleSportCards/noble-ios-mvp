@testable import Noble
import XCTest

/// Locks the parser to the documented `sport_id` response shape
/// (docs.ximilar.com/collectibles/recognition). The fixture mirrors the
/// official example; first device runs also log the live raw JSON so any
/// schema drift is caught against these expectations.
final class XimilarParsingTests: XCTestCase {
    private func fixtureData() throws -> Data {
        let bundle = Bundle(for: XimilarParsingTests.self)
        guard let url = bundle.url(forResource: "ximilar_sport_id", withExtension: "json") else {
            throw XCTSkip("Fixture missing from test bundle")
        }
        return try Data(contentsOf: url)
    }

    func testParsesBestMatchFirst() throws {
        let candidates = try XimilarService.parse(responseData: self.fixtureData())

        XCTAssertFalse(candidates.isEmpty)
        let best = candidates[0]
        XCTAssertEqual(best.playerName, "Jiri Prochazka")
        XCTAssertEqual(best.fullName, "Jiri Prochazka 2021 #128 Panini Chronicles UFC")
        XCTAssertEqual(best.year, 2021) // year arrives as STRING in the API
        XCTAssertEqual(best.setName, "Chronicles")
        XCTAssertEqual(best.cardNumber, "128")
        XCTAssertEqual(best.subSet, "UFC")
        XCTAssertEqual(best.sport, "MMA")
        XCTAssertEqual(best.distance ?? -1, 0.2077, accuracy: 0.0001)
        XCTAssertNotNil(best.links["ebay.com"])
    }

    func testDeduplicatesEchoedAlternativeAndCapsAtThree() throws {
        let candidates = try XimilarService.parse(responseData: self.fixtureData())
        // Fixture: best match + identical alternative (dropped) + distinct
        // Select #44 alternative → exactly 2 candidates.
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(candidates[1].setName, "Select")
        XCTAssertEqual(candidates[1].cardNumber, "44")
        XCTAssertLessThanOrEqual(candidates.count, 3)
    }

    func testComposesNameWhenFullNameAbsent() throws {
        // Real responses may omit `full_name` for some cards — the parser must
        // compose one from the parts instead of dropping a real match.
        let json = #"{"records":[{"_status":{"code":200},"_objects":[{"_identification":{"best_match":{"name":"Patrick Mahomes","year":"2017","set_name":"Prizm","card_number":"269","company":"Panini","subcategory":"Football"},"alternatives":[],"distances":[0.1]}}]}]}"#
            .data(using: .utf8)!
        let candidates = try XimilarService.parse(responseData: json)

        XCTAssertEqual(candidates.count, 1)
        let best = candidates[0]
        XCTAssertEqual(best.playerName, "Patrick Mahomes")
        XCTAssertEqual(best.year, 2017)
        XCTAssertEqual(best.setName, "Prizm")
        XCTAssertEqual(best.cardNumber, "269")
        XCTAssertEqual(best.sport, "Football")
        XCTAssertEqual(best.fullName, "Patrick Mahomes 2017 #269 Panini Prizm")
    }

    func testNoObjectsThrowsNoMatch() {
        let json = #"{"records":[{"_status":{"code":200}}]}"#.data(using: .utf8)!
        XCTAssertThrowsError(try XimilarService.parse(responseData: json)) { error in
            XCTAssertEqual(error as? IdentificationError, .noMatch)
        }
    }

    func testRecordLevelErrorSurfaces() {
        let json = #"{"records":[{"_status":{"code":500,"text":"boom"}}]}"#.data(using: .utf8)!
        XCTAssertThrowsError(try XimilarService.parse(responseData: json)) { error in
            XCTAssertEqual(error as? IdentificationError, .server(500))
        }
    }

    func testGarbageThrows() {
        XCTAssertThrowsError(try XimilarService.parse(responseData: Data("not json".utf8)))
    }

    func testSHA256IsStable() {
        let data = Data("noble".utf8)
        XCTAssertEqual(XimilarService.sha256(data), XimilarService.sha256(data))
        XCTAssertNotEqual(XimilarService.sha256(data), XimilarService.sha256(Data("nobles".utf8)))
        XCTAssertEqual(XimilarService.sha256(data).count, 64)
    }
}
