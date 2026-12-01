import Foundation
import Testing

@testable import ConvexKit

struct Everything: Codable, Equatable {
    var int: Int
    var int64: Int64
    var double: Double
    var float: Float
    var bool: Bool
    var string: String
    var bytes: Data
    var date: Date
    var array: [Int]
    var nested: Nested
    var record: [String: Double]
    var optional: String?
    var id: Id<Everything>
    var any: ConvexValue

    struct Nested: Codable, Equatable {
        var name: String
    }
}

@Suite struct CodingTests {
    let everything = Everything(
        int: 42,
        int64: 1 << 60,
        double: 1.5,
        float: 0.25,
        bool: true,
        string: "hello",
        bytes: Data([1, 2, 3]),
        date: Date(timeIntervalSince1970: 1_700_000_000.5),
        array: [1, 2, 3],
        nested: .init(name: "inner"),
        record: ["a": 1],
        optional: nil,
        id: Id("abc123"),
        any: ["count": 3, "big": .int64(3), "list": [nil, true, "x"]]
    )

    @Test func encodesSwiftTypesAsConvexTypes() throws {
        let value = try ConvexValue(encoding: everything)
        #expect(
            value == .object([
                "int": .float64(42),
                "int64": .int64(1 << 60),
                "double": .float64(1.5),
                "float": .float64(0.25),
                "bool": .bool(true),
                "string": .string("hello"),
                "bytes": .bytes(Data([1, 2, 3])),
                "date": .float64(1_700_000_000_500),
                "array": .array([.float64(1), .float64(2), .float64(3)]),
                "nested": .object(["name": .string("inner")]),
                "record": .object(["a": .float64(1)]),
                "id": .string("abc123"),
                "any": .object([
                    "count": .float64(3),
                    "big": .int64(3),
                    "list": .array([.null, .bool(true), .string("x")]),
                ]),
            ]))
    }

    @Test func decodesWhatItEncodes() throws {
        let value = try ConvexValue(encoding: everything)
        #expect(try value.decode(Everything.self) == everything)
    }

    @Test func leavesOutNilProperties() throws {
        struct Args: Codable { var author: String? }
        #expect(try ConvexValue(encoding: Args(author: nil)) == .object([:]))
        #expect(try ConvexValue.object([:]).decode(Args.self).author == nil)
        #expect(try ConvexValue.object(["author": .null]).decode(Args.self).author == nil)
    }

    @Test func encodesAnEmptyStructAsAnObject() throws {
        #expect(try ConvexValue(encoding: NoArgs()) == .object([:]))
        #expect(try ConvexValue(encoding: [String]()) == .array([]))
    }

    @Test func integersDecodeFromNumbersAndInt64s() throws {
        #expect(try ConvexValue.float64(7).decode(Int.self) == 7)
        #expect(try ConvexValue.int64(7).decode(Int.self) == 7)
        #expect(try ConvexValue.float64(7).decode(Int64.self) == 7)
        #expect(try ConvexValue.int64(7).decode(Double.self) == 7)
        #expect(try ConvexValue.int64(7).decode(UInt8.self) == 7)
    }

    @Test func integersThatDontFitFailToDecode() {
        #expect(throws: DecodingError.self) { try ConvexValue.float64(7.5).decode(Int.self) }
        #expect(throws: DecodingError.self) { try ConvexValue.float64(300).decode(UInt8.self) }
        #expect(throws: DecodingError.self) { try ConvexValue.int64(-1).decode(UInt.self) }
        #expect(throws: DecodingError.self) { try ConvexValue.string("7").decode(Int.self) }
    }

    @Test func anIntTooLargeForANumberFailsToEncode() throws {
        #expect(try ConvexValue(encoding: 1 << 53) == .float64(9_007_199_254_740_992))
        #expect(throws: EncodingError.self) { try ConvexValue(encoding: (1 << 53) + 1) }
        #expect(try ConvexValue(encoding: Int64((1 << 53) + 1)) == .int64((1 << 53) + 1))
        #expect(throws: EncodingError.self) { try ConvexValue(encoding: UInt64.max) }
    }

    @Test func decodingErrorsNameTheField() throws {
        struct Outer: Codable { var items: [Item] }
        struct Item: Codable { var count: Int }
        let value: ConvexValue = ["items": [["count": 1], ["count": "two"]]]
        do {
            _ = try value.decode(Outer.self)
            Issue.record("Decoding should have failed")
        } catch DecodingError.typeMismatch(_, let context) {
            #expect(context.codingPath.map(\.stringValue) == ["items", "Index 1", "count"])
            #expect(context.debugDescription == "Expected a number, but found a string.")
        }
    }

    @Test func enumsWithRawValuesAreStrings() throws {
        enum Status: String, Codable { case active, archived }
        #expect(try ConvexValue(encoding: Status.archived) == .string("archived"))
        #expect(try ConvexValue.string("active").decode(Status.self) == .active)
    }

    @Test func nullDecodesAsConvexNullAndNil() throws {
        _ = try ConvexValue.null.decode(ConvexNull.self)
        #expect(try ConvexValue.null.decode(String?.self) == nil)
        #expect(try ConvexValue(encoding: ConvexNull()) == .null)
        #expect(throws: DecodingError.self) { try ConvexValue.string("x").decode(ConvexNull.self) }
    }

    @Test func specialFloatsSurvive() throws {
        let value = try ConvexValue(encoding: [Double.infinity, -0.0, .nan])
        guard case .array(let values) = value else {
            Issue.record("Expected an array")
            return
        }
        #expect(values[0] == .float64(.infinity))
        #expect(try values[1].decode(Double.self).sign == .minus)
        #expect(try values[2].decode(Double.self).isNaN)
    }
}
