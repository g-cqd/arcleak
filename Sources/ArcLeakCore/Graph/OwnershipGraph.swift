/// Type-level ownership graph over a whole analyzed corpus.
///
/// Nodes are the corpus's known reference types (class/actor declared in the
/// analyzed files). Edges are strong stored-property references whose declared
/// type resolves to another corpus node. Weak/unowned properties and
/// unresolved names produce no edge; self-edges (`var next: Node?`) are
/// excluded — a strong self-type link models chains, not certain cycles.
/// SwiftData `@Model` types contribute only their `@Transient` strong edges:
/// the macro rewrites every other stored property into accessors over managed
/// backing storage (a `@Relationship` pair is not an ARC cycle), but
/// `@Transient` opts a property OUT of management, so it is real ARC
/// storage and still cycles.
///
/// A property holds what its declared type admits (type-based alias analysis,
/// Diwan, McKinley & Moss 1998): a property of type `T` links to `T` and to
/// every corpus reference type below it — a subclass, or a class conforming to
/// the protocol `T` directly, through a refined protocol, a superclass or an
/// extension in any file. A subclass has its superclasses' stored properties.
/// Only supertypes declared in the corpus are expanded: an `NSView?` or
/// `AnyObject?` property keeps its single, unresolved edge. The chain exemption extends to subtypes: a property only links to a
/// subtype of its type, or through a subclass, when the owner is not itself a
/// `T` (`children: [Coordinator]` in a `Coordinator` is a tree, not a cycle).
///
/// Construction is deterministic regardless of input order: the corpus is
/// sorted by path, nodes by name, edges by (from, to, line).
struct OwnershipGraph {
    struct Edge: Equatable {
        let from: Int
        let to: Int
        let property: String
        let path: String
        let position: SourcePosition
    }

    let nodeNames: [String]
    /// Deduplicated, sorted successor lists.
    let adjacency: [[Int]]
    /// First (lowest-line) edge per (from, to) pair, for path labeling.
    private let edgeByPair: [Pair: Edge]

    private struct Pair: Hashable {
        let from: Int
        let to: Int
    }

    func edge(from: Int, to: Int) -> Edge? {
        edgeByPair[Pair(from: from, to: to)]
    }

    /// A resolved edge before node indices are assigned (endpoints are still
    /// type *names*, so corpus and index-resolved external edges compose).
    private struct NamedEdge {
        let from: String
        let to: String
        let property: String
        let path: String
        let position: SourcePosition
    }

    /// Builds the graph. When `index` is non-nil, a strong stored property whose
    /// referenced type is *not* in the corpus is resolved through the index: if
    /// the index CONFIRMS the type is a class/actor it is added as an external
    /// node carrying its own strong references, so a cross-module back-reference
    /// can close a cycle. When `index` is nil (or resolves nothing) the result
    /// is byte-identical to corpus-only construction — never a guess.
    static func build(from corpus: [FileFacts], index: (any IndexReading)? = nil) -> OwnershipGraph {
        let files = corpus.sorted { $0.path < $1.path }

        var referenceTypes: Set<String> = []
        for file in files {
            for type in file.types where type.isReferenceType == true {
                referenceTypes.insert(type.name)
            }
        }

        // Every type the corpus declares or extends, by fully qualified name: a property's type is resolved
        // against them as Swift resolves it, from the innermost enclosing type outward.
        var declared: Set<String> = []
        for file in files {
            for type in file.types { declared.insert(type.name) }
        }

        let subtypes = Self.subtypes(in: files, referenceTypes: referenceTypes, declared: declared)

        // Corpus strong edges, endpoints kept as names. Targets not resolvable
        // within the corpus are queued for index resolution.
        var namedEdges: [NamedEdge] = []
        var unresolved: Set<String> = []
        for file in files {
            for type in file.types where referenceTypes.contains(type.name) {
                let isModel = type.attributeNames.contains("Model")
                let owners = [type.name] + (subtypes[type.name] ?? []).sorted()
                for property in type.storedProperties
                where property.strength == .strong && (!isModel || property.hasTransientAttribute) {
                    let targets = property.referencedTypeNames.map {
                        Self.resolve($0, in: type.name, declared: declared)
                    }
                    for target in targets {
                        let below = subtypes[target] ?? []
                        for owner in owners {
                            // Only the declared link itself when the owner is a `T`: the rest is a chain.
                            let isChain = owner == target || below.contains(owner)
                            let candidates = isChain ? [target] : [target] + below.sorted()
                            for candidate in candidates
                            where candidate != owner && (owner == type.name && candidate == target || !isChain) {
                                namedEdges.append(
                                    NamedEdge(
                                        from: owner,
                                        to: candidate,
                                        property: property.name,
                                        path: file.path,
                                        position: property.position
                                    )
                                )
                            }
                        }
                        if target != type.name, !referenceTypes.contains(target) {
                            unresolved.insert(target)
                        }
                    }
                }
            }
        }

        // Bounded, deterministic BFS: pull in index-confirmed external reference
        // types and their outgoing strong edges. New external targets are queued
        // so a chain (A→B→C→A across modules) can still close.
        var externalNodes: Set<String> = []
        if let index {
            var frontier = unresolved.sorted()
            var visited: Set<String> = []
            var budget = 256
            while !frontier.isEmpty, budget > 0 {
                let name = frontier.removeFirst()
                if visited.contains(name) { continue }
                visited.insert(name)
                budget -= 1
                guard referenceTypes.contains(name) == false,
                    let external = index.externalTypeFacts(name: name),
                    external.isReferenceType
                else { continue }
                externalNodes.insert(name)
                let path = external.declaringPath ?? "<external>"
                for reference in external.strongReferences {
                    for target in reference.referencedTypeNames where target != name {
                        namedEdges.append(
                            NamedEdge(
                                from: name,
                                to: target,
                                property: reference.property,
                                path: path,
                                position: reference.position
                            )
                        )
                        if !referenceTypes.contains(target), !visited.contains(target) {
                            frontier.append(target)
                            frontier.sort()
                        }
                    }
                }
            }
        }

        let names = referenceTypes.union(externalNodes).sorted()
        let indexByName = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })

        var edges: [Edge] = []
        for edge in namedEdges {
            guard let from = indexByName[edge.from], let to = indexByName[edge.to], to != from
            else { continue }
            edges.append(
                Edge(from: from, to: to, property: edge.property, path: edge.path, position: edge.position)
            )
        }
        edges.sort {
            ($0.from, $0.to, $0.position.line, $0.position.column)
                < ($1.from, $1.to, $1.position.line, $1.position.column)
        }

        var adjacency = [[Int]](repeating: [], count: names.count)
        var edgeByPair: [Pair: Edge] = [:]
        for edge in edges {
            let pair = Pair(from: edge.from, to: edge.to)
            if edgeByPair[pair] == nil {
                edgeByPair[pair] = edge
                adjacency[edge.from].append(edge.to)
            }
        }
        return OwnershipGraph(nodeNames: names, adjacency: adjacency, edgeByPair: edgeByPair)
    }

    private init(nodeNames: [String], adjacency: [[Int]], edgeByPair: [Pair: Edge]) {
        self.nodeNames = nodeNames
        self.adjacency = adjacency
        self.edgeByPair = edgeByPair
    }

    /// The corpus reference types below each type: the transitive closure of
    /// every declared superclass and conformance, unioned by type name across
    /// files (declarations, extensions, refined protocols).
    static func subtypes(
        in files: [FileFacts],
        referenceTypes: Set<String>,
        declared: Set<String>
    ) -> [String: Set<String>] {
        var corpusSupertypes = referenceTypes
        for file in files {
            for type in file.types where type.isProtocol { corpusSupertypes.insert(type.name) }
        }
        var supertypes: [String: Set<String>] = [:]
        for file in files {
            for type in file.types {
                for inherited in type.inheritedTypeNames {
                    let resolved = Self.resolve(inherited, in: type.name, declared: declared)
                    // An external supertype (`NSObject`, `UIView`, `AnyObject`) admits far more than the corpus
                    // types below it: linking to all of them would call every such property a cycle.
                    if resolved != type.name, corpusSupertypes.contains(resolved) {
                        supertypes[type.name, default: []].insert(resolved)
                    }
                }
            }
        }
        var subtypes: [String: Set<String>] = [:]
        for type in referenceTypes {
            var visited: Set<String> = []
            var stack = Array(supertypes[type] ?? [])
            while let next = stack.popLast() {
                guard visited.insert(next).inserted else { continue }
                stack.append(contentsOf: supertypes[next] ?? [])
            }
            for supertype in visited where supertype != type {
                subtypes[supertype, default: []].insert(type)
            }
        }
        return subtypes
    }

    /// Shortest cycle through `component` starting (and ending) at its smallest
    /// node index — BFS over component-internal edges, deterministic.
    func shortestCycle(in component: [Int]) -> [Edge] {
        let members = Set(component)
        guard let start = component.min() else { return [] }

        var predecessor = [Int: Int]()
        var distance = [start: 0]
        var queue = [start]
        var head = 0
        while head < queue.count {
            let node = queue[head]
            head += 1
            for next in adjacency[node] where members.contains(next) {
                if next == start {
                    // Close the loop: start … node → start.
                    var reversed: [Int] = [node]
                    var current = node
                    while current != start, let previous = predecessor[current] {
                        reversed.append(previous)
                        current = previous
                    }
                    let order = reversed.reversed() + [start]
                    var path: [Edge] = []
                    var previous = start
                    for hop in order.dropFirst() {
                        guard let edge = edge(from: previous, to: hop) else { return [] }
                        path.append(edge)
                        previous = hop
                    }
                    return path
                }
                if distance[next] == nil {
                    distance[next] = distance[node, default: 0] + 1
                    predecessor[next] = node
                    queue.append(next)
                }
            }
        }
        return []
    }

    /// The type `spelled` names inside `scope` (fully qualified): `Storage` in `Session` is `Session.Storage` when the
    /// corpus has it, else `Storage` from the next scope out, as Swift resolves it. A name no scope has is kept as
    /// spelled, for the index.
    static func resolve(_ spelled: String, in scope: String, declared: Set<String>) -> String {
        var prefix = scope.split(separator: ".").map(String.init)
        while !prefix.isEmpty {
            let candidate = (prefix + [spelled]).joined(separator: ".")
            if declared.contains(candidate) { return candidate }
            prefix.removeLast()
        }
        return spelled
    }

}
