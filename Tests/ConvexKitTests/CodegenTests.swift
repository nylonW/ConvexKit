import ConvexKitCodegen
import Foundation
import Testing

@Suite struct CodegenTests {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    func generate(_ functions: String) throws -> String {
        Generator().generate(try FunctionSpec(json: Data(#"{"functions": [\#(functions)]}"#.utf8)))
    }

    /// Generated/API.swift is compiled into these tests, and GeneratedAPITests
    /// uses it against the test backend. This makes sure it's what the
    /// generator writes for the spec of that backend. If it fails, run:
    ///
    ///     swift run convexkit-codegen --spec Tests/ConvexKitTests/Fixtures/function-spec.json \
    ///         --output Tests/ConvexKitTests/Generated/API.swift
    @Test func theCheckedInCodeIsUpToDate() throws {
        let spec = try Data(contentsOf: Self.directory.appendingPathComponent("Fixtures/function-spec.json"))
        let expected = try String(
            contentsOf: Self.directory.appendingPathComponent("Generated/API.swift"), encoding: .utf8)
        #expect(Generator().generate(try FunctionSpec(json: spec)) == expected)
    }

    @Test func modulesInDirectoriesNest() throws {
        let code = try generate(
            #"""
            {"identifier": "chat/rooms/admin.js:kick", "functionType": "Mutation", "visibility": {"kind": "public"},
             "args": {"type": "object", "value": {}}, "returns": {"type": "null"}}
            """#)
        #expect(code.contains("public enum chat {"))
        #expect(code.contains("public enum rooms {"))
        #expect(code.contains("public enum admin {"))
        #expect(code.contains(#"public static let kick = MutationReference<NoArgs, ConvexNull>("chat/rooms/admin:kick")"#))
    }

    @Test func internalFunctionsAndHTTPActionsAreLeftOut() throws {
        let code = try generate(
            #"""
            {"identifier": "jobs.js:cleanup", "functionType": "Mutation", "visibility": {"kind": "internal"},
             "args": {"type": "object", "value": {}}, "returns": null},
            {"identifier": "http.js:webhook", "functionType": "HttpAction", "method": "POST", "path": "/hook"}
            """#)
        #expect(!code.contains("cleanup"))
        #expect(!code.contains("webhook"))
    }

    @Test func namesThatArentSwiftIdentifiersAreAdapted() throws {
        let code = try generate(
            #"""
            {"identifier": "my-module.js:default", "functionType": "Query", "visibility": {"kind": "public"},
             "args": {"type": "object", "value": {
                "class": {"fieldType": {"type": "string"}, "optional": false},
                "state": {"fieldType": {"type": "union", "value": [
                    {"type": "literal", "value": "in-progress"}, {"type": "literal", "value": "2fa"},
                    {"type": "literal", "value": "default"}, {"type": "literal", "value": ""}
                ]}, "optional": false},
                "string": {"fieldType": {"type": "object", "value": {}}, "optional": false}
             }},
             "returns": null}
            """#)
        #expect(code.contains("public enum myModule {"))
        #expect(code.contains(#"public static let `default` = QueryReference<DefaultArgs, ConvexValue>("my-module:default")"#))
        #expect(code.contains("public var `class`: String"))
        #expect(code.contains(#"case inProgress = "in-progress""#))
        #expect(code.contains(#"case _2fa = "2fa""#))
        #expect(code.contains(#"case `default` = "default""#))
        #expect(code.contains(#"case empty = """#))
        // A type named String would hide Swift's.
        #expect(code.contains("public var string: StringValue"))
        #expect(code.contains("public struct StringValue: Codable, Hashable, Sendable {"))
    }

    @Test func unionsWithoutACommonShapeAreConvexValues() throws {
        let code = try generate(
            #"""
            {"identifier": "things.js:get", "functionType": "Query", "visibility": {"kind": "public"},
             "args": {"type": "any"},
             "returns": {"type": "union", "value": [{"type": "string"}, {"type": "number"}, {"type": "null"}]}}
            """#)
        #expect(code.contains(#"public static let get = QueryReference<[String: ConvexValue], ConvexValue>("things:get")"#))
    }

    @Test func aTableGetsOneDocumentTypeAndOtherShapesTheirOwn() throws {
        let document = #"""
            {"type": "object", "value": {
                "_id": {"fieldType": {"type": "id", "tableName": "users"}, "optional": false},
                "_creationTime": {"fieldType": {"type": "number"}, "optional": false},
                "name": {"fieldType": {"type": "string"}, "optional": false}}}
            """#
        let partial = #"""
            {"type": "object", "value": {
                "_id": {"fieldType": {"type": "id", "tableName": "users"}, "optional": false},
                "_creationTime": {"fieldType": {"type": "number"}, "optional": false}}}
            """#
        let code = try generate(
            #"""
            {"identifier": "users.js:get", "functionType": "Query", "visibility": {"kind": "public"},
             "args": {"type": "object", "value": {}}, "returns": {"type": "union", "value": [\#(document), {"type": "null"}]}},
            {"identifier": "users.js:list", "functionType": "Query", "visibility": {"kind": "public"},
             "args": {"type": "object", "value": {}}, "returns": {"type": "array", "value": \#(document)}},
            {"identifier": "users.js:refs", "functionType": "Query", "visibility": {"kind": "public"},
             "args": {"type": "object", "value": {}}, "returns": {"type": "array", "value": \#(partial)}}
            """#)
        #expect(code.contains(#"public static let get = QueryReference<NoArgs, API.Doc.users?>("users:get")"#))
        #expect(code.contains(#"public static let list = QueryReference<NoArgs, [API.Doc.users]>("users:list")"#))
        #expect(code.contains(#"public static let refs = QueryReference<NoArgs, [RefsResultItem]>("users:refs")"#))
        #expect(code.components(separatedBy: "public struct users:").count == 2)
    }

    @Test func somethingThatIsntASpecIsRejected() {
        #expect(throws: (any Error).self) { try FunctionSpec(json: Data("[]".utf8)) }
    }
}
