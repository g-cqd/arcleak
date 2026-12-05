import Testing

@testable import ArcLeakCore

/// The ownership graph against a brute-force model of what each stored property can hold: random hierarchies of
/// classes and protocols (refinements, subclasses, conformances in the declaration or in an extension in another file)
/// with strong and weak properties typed by a class or a protocol, plain, optional, in an array or a dictionary.
@Suite struct OwnershipSubtypingTests {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private enum Target: Hashable {
        case type(Int)
        case proto(Int)

        var name: String {
            switch self {
            case .type(let index): "C\(index)"
            case .proto(let index): "P\(index)"
            }
        }
    }

    private struct Property {
        let target: Target
        let strong: Bool
    }

    private struct Program {
        var refines: [Set<Int>] = []
        var superclass: [Int?] = []
        var conformances: [Set<Int>] = []
        var properties: [[Property]] = []
        var files: [(path: String, source: String)] = []
    }

    private static func program(seed: UInt64) -> Program {
        var random = Generator(state: seed)
        var program = Program()
        let protocolCount = Int.random(in: 0...3, using: &random)
        let classCount = Int.random(in: 2...6, using: &random)
        var protocols = ""
        for index in 0..<protocolCount {
            var refined: Set<Int> = []
            if index > 0, Bool.random(using: &random) { refined.insert(Int.random(in: 0..<index, using: &random)) }
            program.refines.append(refined)
            let clause = (["AnyObject"] + refined.sorted().map { "P\($0)" }).joined(separator: ", ")
            protocols += "protocol P\(index): \(clause) {}\n"
        }
        program.files.append(("Protocols.swift", protocols))
        var extensions = ""
        for index in 0..<classCount {
            let superclass =
                index > 0 && Int.random(in: 0..<10, using: &random) < 3
                ? Int.random(in: 0..<index, using: &random) : nil
            program.superclass.append(superclass)
            var declared: [String] = superclass.map { ["C\($0)"] } ?? []
            var conformances: Set<Int> = []
            for proto in 0..<protocolCount where Int.random(in: 0..<4, using: &random) == 0 {
                conformances.insert(proto)
                if Bool.random(using: &random) {
                    declared.append("P\(proto)")
                } else {
                    extensions += "extension C\(index): P\(proto) {}\n"
                }
            }
            program.conformances.append(conformances)
            var properties: [Property] = []
            var body = ""
            // A class with no property and no inheritance clause has no facts and is no node; it cannot be on a cycle.
            let fewest = declared.isEmpty ? 1 : 0
            for slot in 0..<Int.random(in: fewest...2, using: &random) {
                let target: Target =
                    protocolCount > 0 && Bool.random(using: &random)
                    ? .proto(Int.random(in: 0..<protocolCount, using: &random))
                    : .type(Int.random(in: 0..<classCount, using: &random))
                let strong = Int.random(in: 0..<5, using: &random) > 0
                properties.append(Property(target: target, strong: strong))
                let name = target.name
                let spelled =
                    strong
                    ? ["\(name)? = nil", "[\(name)] = []", "(any \(name))? = nil", "[String: \(name)] = [:]"][
                        Int.random(in: 0..<4, using: &random)
                    ]
                    : "\(name)? = nil"
                body += "    \(strong ? "" : "weak ")var f\(slot): \(spelled)\n"
            }
            program.properties.append(properties)
            let clause = declared.isEmpty ? "" : ": " + declared.joined(separator: ", ")
            program.files.append(("C\(index).swift", "class C\(index)\(clause) {\n\(body)}\n"))
        }
        program.files.append(("Extensions.swift", extensions))
        return program
    }

    /// Whether class `type` is a `target`: its own superclass chain, and the protocols any class on it conforms to,
    /// through refinements.
    private static func isSubtype(_ type: Int, of target: Target, in program: Program) -> Bool {
        var chain: [Int] = []
        var current: Int? = type
        while let next = current {
            chain.append(next)
            current = program.superclass[next]
        }
        switch target {
        case .type(let other):
            return chain.contains(other)
        case .proto(let proto):
            func refinesOrIs(_ candidate: Int) -> Bool {
                candidate == proto || program.refines[candidate].contains(where: refinesOrIs)
            }
            return chain.contains { program.conformances[$0].contains(where: refinesOrIs) }
        }
    }

    /// Every edge the model allows: an owner's strong properties, its own and its superclasses', link to each class
    /// the property's type admits; when the owner is itself of that type, only the declared class, from its declarer.
    private static func expectedEdges(_ program: Program) -> Set<String> {
        let count = program.superclass.count
        var edges: Set<String> = []
        for owner in 0..<count {
            var declarer: Int? = owner
            while let current = declarer {
                for property in program.properties[current] where property.strong {
                    let isChain = isSubtype(owner, of: property.target, in: program)
                    for candidate in 0..<count where candidate != owner {
                        let admitted =
                            isChain
                            ? owner == current && property.target == .type(candidate)
                            : isSubtype(candidate, of: property.target, in: program)
                        if admitted { edges.insert("C\(owner)→C\(candidate)") }
                    }
                }
                declarer = program.superclass[current]
            }
        }
        return edges
    }

    private static func reachable(from start: String, in edges: Set<String>) -> Set<String> {
        var seen: Set<String> = [start]
        var stack = [start]
        while let node = stack.popLast() {
            for edge in edges where edge.hasPrefix(node + "→") {
                let next = String(edge.dropFirst(node.count + 1))
                if seen.insert(next).inserted { stack.append(next) }
            }
        }
        return seen
    }

    @Test("Each strong property links its owner to every class its type admits, as a brute-force model says")
    func edgesMatchTheModel() {
        var cycles = 0
        for seed in UInt64(1)...600 {
            let program = Self.program(seed: seed)
            let corpus = program.files.map { FactsExtraction.extract(path: $0.path, source: $0.source) }
            let graph = OwnershipGraph.build(from: corpus)
            var edges: Set<String> = []
            for (from, successors) in graph.adjacency.enumerated() {
                for to in successors { edges.insert("\(graph.nodeNames[from])→\(graph.nodeNames[to])") }
            }
            let expected = Self.expectedEdges(program)
            #expect(edges == expected, "seed \(seed): \(program.files.map(\.source).joined())")

            // One finding per cycle of two types or more.
            let nodes = (0..<program.superclass.count).map { "C\($0)" }
            var components: Set<Set<String>> = []
            for node in nodes {
                let forward = Self.reachable(from: node, in: expected)
                let component = Set(forward.filter { Self.reachable(from: $0, in: expected).contains(node) })
                if component.count >= 2 { components.insert(component) }
            }
            let findings = MutualStrongPropertiesRule.check(corpus: corpus, configuration: Configuration(), index: nil)
            #expect(findings.count == components.count, "seed \(seed)")
            cycles += components.count
        }
        #expect(cycles > 100)
    }

    @Test("A strong delegate typed by a protocol the owner conforms to in another file closes the cycle")
    func delegateCycleThroughAnExtension() {
        let corpus = [
            FactsExtraction.extract(
                path: "A.swift",
                source: """
                    protocol ChildDelegate: AnyObject {}
                    final class Parent { var child: Child? }
                    final class Child { var delegate: ChildDelegate? }
                    """
            ),
            FactsExtraction.extract(path: "B.swift", source: "extension Parent: ChildDelegate {}"),
        ]
        let findings = MutualStrongPropertiesRule.check(corpus: corpus, configuration: Configuration(), index: nil)
        #expect(findings.map(\.message) == ["potential retain cycle across types: Child → Parent → Child"])
    }

    @Test("A tree of one protocol's conformers, or of a class and its subclass, is a chain, not a cycle")
    func treesAreChains() {
        let corpus = [
            FactsExtraction.extract(
                path: "A.swift",
                source: """
                    protocol Coordinator: AnyObject {}
                    final class App: Coordinator { var children: [Coordinator] = [] }
                    final class Login: Coordinator { var children: [Coordinator] = [] }
                    class Node { var next: Node? }
                    final class Leaf: Node {}
                    """
            )
        ]
        let findings = MutualStrongPropertiesRule.check(corpus: corpus, configuration: Configuration(), index: nil)
        #expect(findings.isEmpty)
    }

    @Test("A property typed by an external class or AnyObject links to no corpus subclass of it")
    func externalSupertypesAreNotExpanded() {
        let corpus = [
            FactsExtraction.extract(
                path: "A.swift",
                source: """
                    protocol Pane: AnyObject {}
                    final class Chrome: NSView { let backdrop = Backdrop() }
                    final class Backdrop { var view: NSView?; var target: AnyObject? }
                    final class Content: Pane { var owner: Backdrop? }
                    """
            )
        ]
        let findings = MutualStrongPropertiesRule.check(corpus: corpus, configuration: Configuration(), index: nil)
        #expect(findings.isEmpty)
    }
}
