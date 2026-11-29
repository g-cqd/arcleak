import Testing

@testable import ArcLeakCore

/// Nested types are named in full, so two of one bare name never merge (Vapor's `MemorySessions.Storage`, an actor,
/// beside `Session.Storage` and `SessionCache.Storage`, structs).
@Suite struct QualifiedTypeNameTests {
    private static let session = """
        final class Session {
            struct Storage { var id: String? }
            let storage: Mutex<Storage>
            init() { storage = Mutex(Storage(id: nil)) }
        }
        """
    private static let cache = """
        final class SessionCache {
            struct Storage { var session: Session? = nil }
            let storage: Mutex<Storage>
            init() { storage = Mutex(Storage()) }
        }
        """
    private static let memory = """
        final class MemorySessions {
            actor Storage { var sessions: [String: Int] = [:] }
            let storage = Storage()
        }
        """

    @Test func `nested types are named with their enclosing types`() {
        let facts = FactsExtraction.extract(path: "Session.swift", source: Self.session)
        #expect(Set(facts.types.map(\.name)).isSuperset(of: ["Session", "Session.Storage"]))
        let extended = FactsExtraction.extract(
            path: "E.swift",
            source: "extension Session.Storage { struct Inner {} }"
        )
        #expect(Set(extended.types.map(\.name)).contains("Session.Storage") || extended.types.isEmpty)
    }

    @Test func `same-named nested types make no cycle between them`() {
        let corpus = [
            FactsExtraction.extract(path: "Session.swift", source: Self.session),
            FactsExtraction.extract(path: "SessionCache.swift", source: Self.cache),
            FactsExtraction.extract(path: "MemorySessions.swift", source: Self.memory),
        ]
        let graph = OwnershipGraph.build(from: corpus)
        #expect(graph.nodeNames.contains("MemorySessions.Storage"))
        #expect(!graph.nodeNames.contains("Storage"))
        let findings = MutualStrongPropertiesRule.check(corpus: corpus, configuration: Configuration(), index: nil)
        #expect(findings.isEmpty)
    }

    @Test func `a property's type resolves from the innermost scope outward`() {
        let declared: Set<String> = ["Outer", "Outer.Node", "Node", "Other"]
        #expect(OwnershipGraph.resolve("Node", in: "Outer", declared: declared) == "Outer.Node")
        #expect(OwnershipGraph.resolve("Node", in: "Other", declared: declared) == "Node")
        #expect(OwnershipGraph.resolve("Node", in: "Outer.Inner", declared: declared) == "Outer.Node")
        #expect(OwnershipGraph.resolve("Missing", in: "Outer", declared: declared) == "Missing")
    }

    @Test func `a cycle between nested reference types is still found, by their full names`() {
        let source = """
            enum Model {
                final class Parent { var child: Child? }
                final class Child { var parent: Parent? }
            }
            """
        let corpus = [FactsExtraction.extract(path: "Model.swift", source: source)]
        let findings = MutualStrongPropertiesRule.check(corpus: corpus, configuration: Configuration(), index: nil)
        #expect(findings.count == 1)
        #expect(findings.first?.message.contains("Model.Parent") == true)
    }
}
