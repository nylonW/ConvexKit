import ConvexKit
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
    ///
    /// Generated/AwkwardAPI.swift comes from a spec written by hand, with
    /// field names the test backend can't have:
    ///
    ///     swift run convexkit-codegen --spec Tests/ConvexKitTests/Fixtures/awkward-names-spec.json \
    ///         --output Tests/ConvexKitTests/Generated/AwkwardAPI.swift --namespace AwkwardAPI
    @Test(arguments: [("function-spec", "API"), ("awkward-names-spec", "AwkwardAPI")])
    func theCheckedInCodeIsUpToDate(spec: String, namespace: String) throws {
        let spec = try Data(contentsOf: Self.directory.appendingPathComponent("Fixtures/\(spec).json"))
        let expected = try String(
            contentsOf: Self.directory.appendingPathComponent("Generated/\(namespace).swift"), encoding: .utf8)
        var generator = Generator()
        generator.namespace = namespace
        #expect(generator.generate(try FunctionSpec(json: spec)) == expected)
    }

    /// Convex only allows field names that are identifiers, which Swift
    /// takes as they are. Should a spec have another kind, the property gets
    /// a name Swift allows, and the field keeps its own.
    @Test func renamedPropertiesAreCodedWithTheirFieldNames() throws {
        typealias Value = AwkwardAPI.people.EchoResult
        let value = Value(_2nd: "second", default: true, displayName: "Ada", fooBar: 1, fooBar2: 2, maybeNull: nil)
        let encoded = try ConvexValue(encoding: value)
        #expect(
            encoded == [
                "2nd": "second", "default": true, "display-name": "Ada", "foo-bar": 1, "fooBar": 2,
                "maybe-null": nil,
            ])
        #expect(try encoded.decode(Value.self) == value)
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
            {"functionType": "HttpAction", "method": "POST", "path": "/hook"},
            {"functionType": "HttpAction", "method": "GET", "path": "/health"},
            {"identifier": "http.js:legacyWebhook", "functionType": "HttpAction", "method": "POST", "path": "/legacy"}
            """#)
        #expect(!code.contains("cleanup"))
        #expect(!code.contains("hook"))
        #expect(!code.contains("health"))
        #expect(!code.contains("legacyWebhook"))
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

    @Test func numberLiteralsAreEnumsWithTheirValues() throws {
        let code = try generate(
            #"""
            {"identifier": "scan.js:identify", "functionType": "Action", "visibility": {"kind": "public"},
             "args": {"type": "object", "value": {
                "contract": {"fieldType": {"type": "literal", "value": 2}, "optional": false},
                "level": {"fieldType": {"type": "union", "value": [
                    {"type": "literal", "value": 1}, {"type": "literal", "value": 0.5}, {"type": "literal", "value": -3}
                ]}, "optional": true},
                "since": {"fieldType": {"type": "literal", "value": 1}, "optional": true}
             }},
             "returns": {"type": "null"}}
            """#)
        // Like a string literal: the only value there is, so callers leave it out.
        #expect(code.contains("public init(contract: Contract = ._2, level: Level? = nil, since: Since? = nil)"))
        #expect(code.contains("public enum Contract: Double, Codable, Hashable, Sendable, CaseIterable {"))
        #expect(code.contains("case _2 = 2"))
        #expect(code.contains("public enum Level: Double, Codable, Hashable, Sendable, CaseIterable {"))
        #expect(code.contains("case _1 = 1"))
        #expect(code.contains("case _0_5 = 0.5"))
        #expect(code.contains("case minus3 = -3"))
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

    @Test func paginatedStreamArgsQueryGeneratesAgentMessageQueryReference() throws {
        let code = try generate(
            #"""
            {"identifier": "chat.js:listMessages", "functionType": "Query", "visibility": {"kind": "public"},
             "args": {"type": "object", "value": {
                "threadId": {"fieldType": {"type": "string"}, "optional": false},
                "paginationOpts": {"fieldType": {"type": "object", "value": {
                    "numItems": {"fieldType": {"type": "number"}, "optional": false},
                    "cursor": {"fieldType": {"type": "union", "value": [{"type": "string"}, {"type": "null"}]}, "optional": false}
                }}, "optional": false},
                "streamArgs": {"fieldType": {"type": "any"}, "optional": true}
             }},
             "returns": {"type": "any"}}
            """#)
        #expect(code.contains("import ConvexKitAgent"))
        #expect(code.contains(#"public static let listMessages = AgentMessageQueryReference<ListMessagesArgs>("chat:listMessages")"#))
        #expect(code.contains("public var threadId: String"))
        #expect(!code.contains("paginationOpts"))
        #expect(!code.contains("streamArgs"))
    }

    @Test func codegenConfigAppliesReturnTypeOverridesAndExtraImports() throws {
        let configJSON = Data(#"""
        {
          "namespace": "CustomAPI",
          "accessLevel": "internal",
          "extraImports": ["MyDomain"],
          "returnTypeOverrides": {
            "chat:listMessages": "CustomMessage",
            "profile:get": "UserProfile"
          }
        }
        """#.utf8)
        let config = try CodegenConfig(json: configJSON)
        var generator = Generator()
        generator.apply(config)

        let spec = try FunctionSpec(json: Data(#"""
        {"functions": [
          {"identifier": "chat.js:listMessages", "functionType": "Query", "visibility": {"kind": "public"},
           "args": {"type": "object", "value": {
              "threadId": {"fieldType": {"type": "string"}, "optional": false},
              "paginationOpts": {"fieldType": {"type": "object", "value": {
                  "numItems": {"fieldType": {"type": "number"}, "optional": false},
                  "cursor": {"fieldType": {"type": "union", "value": [{"type": "string"}, {"type": "null"}]}, "optional": false}
              }}, "optional": false},
              "streamArgs": {"fieldType": {"type": "any"}, "optional": true}
           }},
           "returns": {"type": "any"}},
          {"identifier": "profile.js:get", "functionType": "Query", "visibility": {"kind": "public"},
           "args": {"type": "object", "value": {}},
           "returns": {"type": "any"}}
        ]}
        """#.utf8))

        let code = generator.generate(spec)
        #expect(code.contains("import MyDomain"))
        #expect(code.contains("internal enum CustomAPI"))
        #expect(code.contains(#"internal static let listMessages = PaginatedQueryReference<ListMessagesArgs, CustomMessage>("chat:listMessages")"#))
        #expect(code.contains(#"internal static let get = QueryReference<NoArgs, UserProfile>("profile:get")"#))
    }
}
