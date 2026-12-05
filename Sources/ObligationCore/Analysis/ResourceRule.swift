import ControlFlow
import Primitives
import ProjectModel
import SwiftSyntax

/// `leak-on-exit`: a handle acquired in a function is closed, handed on or returned on every path out of it.
///
/// The paths are those of the control-flow graph: normal ends, `return`, `throw`, a `try` that throws, and the
/// `defer`s each of them runs. A handle is *held* from its acquisition until a release (`close(v)`, `v.close()`),
/// a hand-on (passed to a call that is not a plain system call on it, stored, returned) or, for a descriptor
/// that is only valid when non-negative, a check that shows it failed.
struct ResourceRule {
    /// A kind of handle.
    struct Kind {
        let label: String
        /// Callee texts that acquire, matched whole.
        let acquire: Set<String>
        /// Corpus functions that return a handle they acquired, by simple name.
        let acquireByName: [String: [Acquirer]]
        let release: Set<String>
        let releaseMethods: Set<String>
        /// Method names that release a handle passed as an argument (`application.endBackgroundTask(task)`).
        var releaseArgumentMethods: Set<String> = []
        let holds: Configuration.Resource.Holds
        /// Methods that acquire, with the catalog types whose values they acquire on: a call matches only on a receiver
        /// whose type the source states and the catalog lists. Empty for a configured resource, matched by name.
        var methodAcquires: [String: Set<String>] = [:]
        /// Static members that acquire, as `Type.name`, matched on the type the call names.
        var staticAcquires: Set<String> = []
        /// Reported only when the held value is a local the function creates (``Lifetime/Scope/localValue``).
        var requiresLocalHolder = false
    }

    /// A corpus function that returns a handle it acquired, from its ``FunctionUnit/acquirerKey``.
    struct Acquirer: Equatable {
        /// The enclosing type, nil outside a type or when the key gave none.
        let type: String?
        let arity: ClosedRange<Int>

        /// `Type.name#required-total`, `name#required-total`, or a bare name, which matches any call of that name.
        static func parse(_ key: String) -> (name: String, acquirer: Acquirer) {
            guard let hash = key.lastIndex(of: "#") else { return (key, Acquirer(type: nil, arity: 0...Int.max)) }
            let qualified = key[..<hash]
            let bounds = key[key.index(after: hash)...].split(separator: "-").compactMap { Int($0) }
            let arity = bounds.count == 2 && bounds[0] <= bounds[1] ? bounds[0]...bounds[1] : 0...Int.max
            guard let dot = qualified.lastIndex(of: ".") else {
                return (String(qualified), Acquirer(type: "", arity: arity))
            }
            return (
                String(qualified[qualified.index(after: dot)...]),
                Acquirer(type: String(qualified[..<dot]), arity: arity)
            )
        }

        /// Whether a bare call with `count` arguments, made in a method of `enclosing` (nil outside a type), can be this
        /// function: a free function, or a method of that same type, called on `self` implicitly.
        func acceptsBare(count: Int, enclosing: String?) -> Bool {
            guard arity.contains(count) else { return false }
            guard let type, !type.isEmpty else { return true }
            guard let enclosing else { return false }
            return TypeScope.lastComponent(type) == TypeScope.lastComponent(enclosing)
        }

        /// Whether a call with `count` arguments on a base of type `base` (nil when unknown) can be this function.
        /// A type is required to match only when both are known; a free function (`type == ""`) is never a method.
        func accepts(count: Int, base: String?) -> Bool {
            guard arity.contains(count) else { return false }
            guard let base, let type else { return true }
            return !type.isEmpty && TypeScope.lastComponent(type) == TypeScope.lastComponent(base)
        }
    }

    /// A held handle: where it was acquired, under what name.
    struct Held: Hashable {
        let name: String
        let site: Int
        let kind: Int
    }

    /// Compact bitvector-backed held-handle domain (`UInt64` fast path for up to 64 distinct acquisition sites per
    /// function — 99.9%+ of Swift functions — with exact `Set<Held>` fallback for unusually large functions).
    ///
    /// Replaces heap-allocated `Set<Held>` copying and hashing at every CFG join/transfer step with 1-cycle bitwise
    /// `|`, `& ~`, and `==` operations while preserving identical fixpoint semantics.
    struct HeldBitSet: Equatable {
        var bits: UInt64 = 0
        var overflow: Set<Held> = []

        @inline(__always)
        var isEmpty: Bool { bits == 0 && overflow.isEmpty }

        @inline(__always)
        func union(_ other: HeldBitSet) -> HeldBitSet {
            HeldBitSet(
                bits: bits | other.bits,
                overflow: overflow.isEmpty
                    ? other.overflow : (other.overflow.isEmpty ? overflow : overflow.union(other.overflow))
            )
        }

        @inline(__always)
        func contains(_ index: Int, held: Held) -> Bool {
            index < 64 ? bits & (1 &<< UInt64(index)) != 0 : overflow.contains(held)
        }

        @inline(__always)
        mutating func insertIndex(_ index: Int, held: Held) {
            if index < 64 {
                bits |= (1 &<< UInt64(index))
            } else {
                overflow.insert(held)
            }
        }

        func materialize(table: [Held]) -> [Held] {
            var result: [Held] = []
            var rem = bits
            while rem != 0 {
                let idx = rem.trailingZeroBitCount
                if idx < table.count { result.append(table[idx]) }
                rem &= rem &- 1
            }
            if !overflow.isEmpty { result.append(contentsOf: overflow) }
            return result
        }
    }

    /// Per-function dense table mapping every possible `(site, name, kind)` acquisition in a function to a bit index
    /// plus precomputed name-kill masks so `transfer` runs in O(1) bitwise ops.
    private struct FunctionHeldUniverse {
        let table: [Held]
        /// Bitmask of all inline (`< 64`) `Held` entries whose variable name equals the key.
        let maskByName: [String: UInt64]
        /// Bitmask of all inline (`< 64`) `.result`-held entries whose variable name equals the key.
        let resultMaskByName: [String: UInt64]
        /// Dense bit index for each `(nodeID, acquisitionIdx)` pair in `infos`.
        let siteIndices: [[Int]]
        let hasOverflow: Bool

        init(infos: [NodeInfo], kinds: [Kind]) {
            var list: [Held] = []
            var byName: [String: UInt64] = [:]
            var resultByName: [String: UInt64] = [:]
            var indices = [[Int]](repeating: [], count: infos.count)
            for nodeID in 0..<infos.count {
                let acqs = infos[nodeID].acquisitions
                guard !acqs.isEmpty else { continue }
                var nodeIdxs: [Int] = []
                nodeIdxs.reserveCapacity(acqs.count)
                for acq in acqs {
                    let h = Held(name: acq.name, site: nodeID, kind: acq.kind)
                    let idx = list.count
                    list.append(h)
                    nodeIdxs.append(idx)
                    if idx < 64 {
                        let bit: UInt64 = 1 &<< UInt64(idx)
                        byName[acq.name, default: 0] |= bit
                        if kinds[acq.kind].holds == .result {
                            resultByName[acq.name, default: 0] |= bit
                        }
                    }
                }
                indices[nodeID] = nodeIdxs
            }
            self.table = list
            self.maskByName = byName
            self.resultMaskByName = resultByName
            self.siteIndices = indices
            self.hasOverflow = list.count > 64
        }
    }

    /// System calls and helpers that use a descriptor and do not take it over.
    static let nonOwning: Set<String> = [
        "read", "write", "pread", "pwrite", "readv", "writev", "fstat", "fcntl", "flock", "lseek", "fsync", "fdatasync",
        "ftruncate", "fchmod", "fchown", "mmap", "ioctl", "poll", "seek", "writeAll", "sync", "preallocate", "isatty",
        "print", "String", "describing", "dump", "kevent", "readdir", "rewinddir", "fileno", "fputs", "fprintf",
        "fread",
        "fwrite", "fflush", "fseek", "ftell", "feof", "ferror", "getc", "putc", "send", "recv", "bind", "listen",
        "setsockopt", "getsockopt", "shutdown", "connect", "fstatfs", "futimens", "fcntl",
    ]

    /// A call named like this uses a handle without taking it over.
    static let nonOwningPrefixes = [
        "flush", "sync", "read", "write", "pread", "pwrite", "seek", "stat", "fstat", "check", "validate", "assert",
        "log", "print", "dump", "describe", "trace", "debug", "is", "has", "lock", "unlock",
    ]

    /// The name is in ``nonOwning`` or starts with a prefix at a camel-case boundary: `logState` and `isValid` do, `login`
    /// and `issue` do not (roadmap 0025, F3).
    static func isNonOwning(_ name: String) -> Bool {
        if nonOwning.contains(name) { return true }
        return nonOwningPrefixes.contains { prefix in
            guard name.hasPrefix(prefix) else { return false }
            guard let next = name.dropFirst(prefix.count).first else { return true }
            return next.isUppercase || next.isNumber || next == "_"
        }
    }

    /// The kinds the platform defines, from analyzerkit's catalog of primitives: every lifetime but those the
    /// deinitialization of the value ends (`FileHandle`), which are no obligation.
    static let catalogKinds: [Kind] = Catalog.lifetimes.filter { !$0.endsOnDeinit }.compactMap(kind(of:))

    /// Labels the reports used before the catalog, kept so messages do not change.
    static let labels: [String: String] = [
        "pixel-buffer-base-address": "pixel-buffer base-address lock",
        "capture-device-configuration-lock": "capture-device configuration lock",
        "capture-session-configuration": "capture-session configuration",
        "lock-held": "NSLock held",
        "unfair-lock-held": "os_unfair_lock held",
        "pthread-mutex-held": "pthread mutex held",
        "objc-sync-held": "objc_sync lock held",
    ]

    /// A catalog lifetime as a kind, nil for a shape this rule does not follow (a lifetime held by a labelled argument).
    static func kind(of lifetime: Lifetime) -> Kind? {
        let holds: Configuration.Resource.Holds
        switch lifetime.held {
        case .result: holds = .result
        case .receiver: holds = .receiver
        case .argument(0): holds = .firstArgument
        default: return nil
        }
        func spellings(_ name: String) -> [String] { [name, "Darwin." + name, "Glibc." + name] }
        var acquire: Set<String> = []
        var methods: [String: Set<String>] = [:]
        var statics: Set<String> = []
        for symbol in lifetime.acquire {
            switch (symbol.type, symbol.isStatic) {
            case (nil, _): acquire.formUnion(spellings(symbol.name))
            case (let type?, true): statics.insert(type + "." + symbol.name)
            case (let type?, false): methods[symbol.name, default: []].insert(type)
            }
        }
        var release: Set<String> = []
        var releaseMethods: Set<String> = []
        var releaseArgumentMethods: Set<String> = []
        for symbol in lifetime.release {
            if symbol.type == nil {
                release.formUnion(spellings(symbol.name))
                releaseMethods.insert(symbol.name)
            } else if symbol.isStatic {
                release.insert(symbol.type! + "." + symbol.name)
            } else if case .argument = lifetime.released, symbol.labels != [] {
                // Only methods that actually take an argument (e.g. `UIApplication.endBackgroundTask(_:)`); a zero-arg
                // method like `FileDescriptor.close()` releases its receiver even when the lifetime's primary release
                // (`close(fd)`) releases argument 0.
                releaseArgumentMethods.insert(symbol.name)
            } else {
                releaseMethods.insert(symbol.name)
            }
        }
        var kind = Kind(
            label: labels[lifetime.id] ?? String(lifetime.id.map { $0 == "-" ? " " : $0 }),
            acquire: acquire,
            acquireByName: [:],
            release: release,
            releaseMethods: releaseMethods,
            releaseArgumentMethods: releaseArgumentMethods,
            holds: holds
        )
        kind.methodAcquires = methods
        kind.staticAcquires = statics
        kind.requiresLocalHolder = lifetime.scope == .localValue
        return kind
    }

    /// A configured resource as a kind, matched by name.
    static func kind(of resource: Configuration.Resource) -> Kind {
        Kind(
            label: resource.label,
            acquire: Set(resource.acquire),
            acquireByName: [:],
            release: Set(resource.release),
            releaseMethods: Set(resource.release.map { $0.split(separator: ".").last.map(String.init) ?? $0 }),
            holds: resource.holds
        )
    }

    /// What the analysis found in one function.
    struct Outcome {
        var findings: [Finding] = []
        /// Whether the function returns a handle it acquired, which makes its callers acquirers.
        var returnsHandle = false
        /// Non-nil when the CFG dataflow fixpoint hit the step budget without converging.
        var degraded: String?
    }

    /// The fewest arguments a call needs to be the C function of that name, so `open(&state)` in a type that
    /// declares its own `open` is not taken for `open(2)`.
    static let minimumArguments: [String: Int] = [
        "open": 2, "openat": 3, "dup": 1, "dup2": 2, "socket": 3, "accept": 3, "mkstemp": 1, "shm_open": 3, "creat": 2,
        "opendir": 1, "fdopendir": 1, "fopen": 2, "fdopen": 2, "popen": 2, "tmpfile": 0, "mmap": 6,
        "CVPixelBufferLockBaseAddress": 2, "os_unfair_lock_lock": 1, "pthread_mutex_lock": 1, "objc_sync_enter": 1,
    ]

    let kinds: [Kind]
    let declared: Set<String>
    /// The stored properties the file declares: a bare call of one calls the closure it holds.
    let properties: Set<String>
    /// The types of the names in the function being analysed.
    private var scope = TypeScope()
    let severity: Severity
    let negativeIsInvalid: Set<String>
    /// The `#if` clause a compile reads, when the run states its conditions.
    let activeClauses: ((IfConfigDeclSyntax) -> IfConfigClauseSyntax?)?
    /// The last name of every call that can acquire, of any kind: a call named otherwise is rejected at once.
    private let acquiringNames: Set<String>

    init(configuration: Configuration, acquirers: Set<String>, declared: Set<String> = [], properties: Set<String> = [])
    {
        self.declared = declared
        self.properties = properties
        var all = Self.catalogKinds + configuration.resources.map(Self.kind(of:))
        var negative: Set<String> = []
        // A descriptor is valid only when non-negative; a configured resource says so itself.
        for kind in Self.catalogKinds where kind.label == "file descriptor" { negative.formUnion(kind.acquire) }
        for resource in configuration.resources where resource.negativeIsInvalid {
            negative.formUnion(resource.acquire)
        }
        // Functions of the corpus that return a handle acquire like the system calls do, and release like a descriptor.
        if !acquirers.isEmpty {
            var byName: [String: [Acquirer]] = [:]
            for key in acquirers.sorted() {
                let (name, acquirer) = Acquirer.parse(key)
                byName[name, default: []].append(acquirer)
            }
            all.append(
                Kind(
                    label: "handle",
                    acquire: [],
                    acquireByName: byName,
                    release: ["close", "Darwin.close", "Glibc.close"],
                    releaseMethods: ["close"],
                    holds: .result
                )
            )
        }
        kinds = all
        var names: Set<String> = []
        for kind in all {
            for callee in kind.acquire { names.insert(callee.split(separator: ".").last.map(String.init) ?? callee) }
            names.formUnion(kind.methodAcquires.keys)
            names.formUnion(kind.acquireByName.keys)
            for named in kind.staticAcquires {
                names.insert(named.split(separator: ".").last.map(String.init) ?? named)
            }
        }
        acquiringNames = names
        severity = configuration.severity(of: .leakOnExit)
        negativeIsInvalid = negative
        activeClauses = configuration.conditions.activeClauses
    }

    // MARK: - Analysis

    func analyze(_ unit: FunctionUnit) -> Outcome {
        var scoped = self
        scoped.locals = VariableNames.declared(in: unit.statements)
        scoped.scope = TypeScope(unit, locals: scoped.locals)
        return scoped.analyzeInScope(unit)
    }

    /// The variables the function declares: an assignment to any other bare name writes a member or a global, which stores
    /// the handle, not a handle of this function.
    private var locals: Set<String> = []

    private func analyzeInScope(_ unit: FunctionUnit) -> Outcome {
        guard
            CallFinder.calls(in: unit.statements).contains(where: {
                acquiredKind(of: $0) != nil || pairedAcquisition(of: $0) != nil
            })
        else {
            return Outcome()
        }
        let graph = ControlFlowGraph.build(
            statements: unit.statements,
            converter: unit.converter,
            activeClause: activeClauses
        )
        let infos = graph.nodes.map { info(for: $0) }
        let universe = FunctionHeldUniverse(infos: infos, kinds: kinds)
        let precomputedKills = infos.map {
            nodeInfo -> (killMask: UInt64, whenTrueKill: UInt64, whenFalseKill: UInt64) in
            var kill: UInt64 = 0
            for name in nodeInfo.released { kill |= universe.maskByName[name] ?? 0 }
            for name in nodeInfo.transferred { kill |= universe.resultMaskByName[name] ?? 0 }
            var trueKill: UInt64 = 0
            var falseKill: UInt64 = 0
            for check in nodeInfo.checks {
                let m = universe.maskByName[check.name] ?? 0
                if check.validWhenTrue { falseKill |= m } else { trueKill |= m }
            }
            return (kill, trueKill, falseKill)
        }
        let transfer: (ControlFlowGraph.Node, ControlFlowGraph.Edge, HeldBitSet) -> HeldBitSet = { node, edge, state in
            transferFast(node, edge, state, infos[node.id], kills: precomputedKills[node.id], universe: universe)
        }
        let solved = graph.solveWithConvergence(initial: HeldBitSet(), join: { $0.union($1) }, transfer: transfer)
        let bitStates = solved.states

        var outcome = Outcome()
        if !solved.converged {
            outcome.degraded = "resource dataflow did not converge in \(unit.name); skipped"
            return outcome
        }
        var reported: Set<Int> = []
        let releases = ReleaseSites(kinds: kinds, statements: unit.statements)
        // Built for the first candidate leak only: most functions have none.
        var built: BranchCorrelation?
        func correlation() -> BranchCorrelation {
            if let built { return built }
            let correlation = BranchCorrelation(
                graph: graph,
                statements: unit.statements,
                parameters: unit.parameters.filter { !$0.type.hasPrefix("inout") }.map(\.name)
            )
            built = correlation
            return correlation
        }
        for exit in preferredExits(graph) {
            guard let held = bitStates[exit], !held.isEmpty else { continue }
            for leaked in held.materialize(table: universe.table).sorted(by: { $0.site < $1.site })
            where owns(leaked, releases: releases, graph: graph) && !reported.contains(leaked.site) {
                let found = finding(
                    for: leaked,
                    exit: exit,
                    graph: graph,
                    transfer: transfer,
                    universe: universe,
                    unit: unit,
                    correlation: correlation()
                )
                if let found {
                    reported.insert(leaked.site)
                    outcome.findings.append(found)
                }
            }
        }
        // Acquiring into a name that still holds a handle loses the first one (F2); a path to an exit was reported
        // above. When the same acquisition site re-enters itself along a natural loop back-edge (`fd = open(...)`
        // inside a `for`/`while` without closing `fd` before the next iteration), `DominatorTree.naturalLoops`
        // identifies that loop-carried overwrite too.
        let loopBodies = DominatorTree(graph).naturalLoops(in: graph).values
        for node in graph.nodes where !infos[node.id].acquisitions.isEmpty {
            guard let entry = bitStates[node.id], !entry.isEmpty else { continue }
            let gone = infos[node.id].released.union(infos[node.id].transferred)
            let inLoop = loopBodies.contains { $0.contains(node.id) }
            let entryHeld = entry.materialize(table: universe.table).sorted(by: { $0.site < $1.site })
            for acquisition in infos[node.id].acquisitions
            where !acquisition.viaBinding && kinds[acquisition.kind].holds == .result {
                for lost in entryHeld
                where lost.name == acquisition.name
                    && (lost.site != node.id || inLoop)
                    && !gone.contains(lost.name)
                    && !reported.contains(lost.site)
                {
                    let found = finding(
                        for: lost,
                        exit: node.id,
                        graph: graph,
                        transfer: transfer,
                        universe: universe,
                        unit: unit,
                        correlation: correlation(),
                        reassigned: true
                    )
                    if let found {
                        reported.insert(lost.site)
                        outcome.findings.append(found)
                    }
                }
            }
        }
        outcome.returnsHandle = returnsHandle(graph, states: bitStates, universe: universe, unit: unit)
        return outcome
    }

    /// Whether ending a paired acquisition is this function's own job, which a lock helper's or a semaphore's by design
    /// is not. A handle returned by the call is always its caller's. A pair (`lock()`, `unlock()`) is when the function
    /// itself ends it on some path: one that never does hands it to another method. A lifetime scoped to a local value
    /// is not, either, when a closure ends it (a completion handler signalling a semaphore runs at a time the paths do
    /// not show) or a release comes before the acquisition (`signal()` then `wait()` on a semaphore created at 0).
    private func owns(_ held: Held, releases: ReleaseSites, graph: ControlFlowGraph) -> Bool {
        let kind = kinds[held.kind]
        guard kind.holds != .result else { return true }
        let sites = releases.sites[held.name] ?? []
        guard !sites.isEmpty else { return false }
        guard kind.requiresLocalHolder else { return true }
        let acquired = graph.nodes[held.site].syntax?.positionAfterSkippingLeadingTrivia.utf8Offset ?? 0
        return !sites.contains { $0.inClosure || $0.offset < acquired }
    }

    /// A `return` of a held name or of an acquiring call, or a body that is one acquiring expression (F1b).
    private func returnsHandle(
        _ graph: ControlFlowGraph,
        states: [HeldBitSet?],
        universe: FunctionHeldUniverse,
        unit: FunctionUnit
    ) -> Bool {
        if unit.statements.count == 1, case .expr(let value)? = unit.statements.first?.item,
            let call = SyntaxFacts.stripped(value).as(FunctionCallExprSyntax.self),
            acquiredKind(of: CallSite(node: call)) != nil
        {
            return true
        }
        return graph.nodes.contains { node in
            guard let value = (node.syntax?.as(ReturnStmtSyntax.self))?.expression else { return false }
            if let name = SyntaxFacts.bareName(value) {
                guard let st = states[node.id] else { return false }
                if let mask = universe.resultMaskByName[name], (st.bits & mask) != 0 { return true }
                return st.overflow.contains(where: { $0.name == name && kinds[$0.kind].holds == .result })
            }
            guard let call = SyntaxFacts.stripped(value).as(FunctionCallExprSyntax.self) else { return false }
            return acquiredKind(of: CallSite(node: call)) != nil
        }
    }

    /// Exits in the order a leak is reported by: a throw first, since it is the path nobody wrote a close on.
    private func preferredExits(_ graph: ControlFlowGraph) -> [Int] {
        let order: [ControlFlowGraph.ExitKind] = [.threw, .returned, .fellOff]
        return order.compactMap { kind in
            graph.nodes.first { if case .exit(let found) = $0.kind { found == kind } else { false } }?.id
        }
    }

    // MARK: - Events

    fileprivate struct Acquisition {
        let name: String
        let kind: Int
        /// Acquired only when an `if let` or `guard let` binding succeeds.
        let viaBinding: Bool
    }

    private struct NodeInfo {
        var acquisitions: [Acquisition] = []
        var released: Set<String> = []
        var transferred: Set<String> = []
        /// `(name, validWhenTrue)` for comparisons of a descriptor with 0 or -1.
        var checks: [(name: String, validWhenTrue: Bool)] = []
    }

    private func info(for node: ControlFlowGraph.Node) -> NodeInfo {
        guard let syntax = node.syntax else { return NodeInfo() }
        var info = NodeInfo()
        let uses = UseClassifier(kinds: kinds)
        uses.walk(syntax)
        info.released = uses.released
        info.transferred = uses.transferred
        if node.kind == .condition, let conditions = syntax.as(ConditionElementListSyntax.self) {
            for element in conditions {
                switch element.condition {
                case .optionalBinding(let binding):
                    if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
                        let value = binding.initializer?.value, let kind = acquiredKindOfExpression(value)
                    {
                        info.acquisitions.append(Acquisition(name: name, kind: kind, viaBinding: true))
                    } else if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
                        binding.initializer.map({ SyntaxFacts.bareName($0.value) == name }) ?? true
                    {
                        // `if let handle` of a held optional: where it fails, the optional is nil and holds nothing.
                        info.checks.append((name, true))
                    }
                case .expression(let expression):
                    info.checks += Self.checks(in: expression)
                default:
                    break
                }
            }
        } else {
            let finder = AcquisitionFinder(rule: self)
            finder.walk(syntax)
            info.acquisitions = finder.found
        }
        return info
    }

    private func transferFast(
        _ node: ControlFlowGraph.Node,
        _ edge: ControlFlowGraph.Edge,
        _ state: HeldBitSet,
        _ info: NodeInfo,
        kills: (killMask: UInt64, whenTrueKill: UInt64, whenFalseKill: UInt64),
        universe: FunctionHeldUniverse
    ) -> HeldBitSet {
        var next = state
        next.bits &= ~kills.killMask
        if !next.overflow.isEmpty && (!info.released.isEmpty || !info.transferred.isEmpty) {
            next.overflow = next.overflow.filter { held in
                !info.released.contains(held.name)
                    && !(kinds[held.kind].holds == .result && info.transferred.contains(held.name))
            }
        }
        if edge.kind != .thrown && !info.acquisitions.isEmpty {
            let indices = universe.siteIndices[node.id]
            for (i, acquisition) in info.acquisitions.enumerated()
            where !acquisition.viaBinding || edge.kind == .whenTrue {
                if let nameMask = universe.maskByName[acquisition.name] {
                    next.bits &= ~nameMask
                }
                if !next.overflow.isEmpty {
                    next.overflow = next.overflow.filter { $0.name != acquisition.name }
                }
                let idx = indices[i]
                next.insertIndex(idx, held: universe.table[idx])
            }
        }
        if edge.kind == .whenTrue {
            next.bits &= ~kills.whenTrueKill
            if !next.overflow.isEmpty {
                for check in info.checks where !check.validWhenTrue {
                    next.overflow = next.overflow.filter { $0.name != check.name }
                }
            }
        } else if edge.kind == .whenFalse {
            next.bits &= ~kills.whenFalseKill
            if !next.overflow.isEmpty {
                for check in info.checks where check.validWhenTrue {
                    next.overflow = next.overflow.filter { $0.name != check.name }
                }
            }
        }
        return next
    }

    /// The checks a condition makes. Of `a && b`, only those that fail the handle hold for sure, where it is true; of
    /// `a || b`, only those that pass it, where it is false. A mix of the two is left alone.
    private static func checks(in expression: ExprSyntax) -> [(name: String, validWhenTrue: Bool)] {
        guard let sequence = expression.as(SequenceExprSyntax.self) else { return [] }
        let elements = Array(sequence.elements)
        let operators = elements.compactMap { $0.as(BinaryOperatorExprSyntax.self)?.operator.text }
        let joiner = operators.contains("&&") ? "&&" : operators.contains("||") ? "||" : nil
        guard let joiner else { return check(in: expression).map { [$0] } ?? [] }
        guard !(operators.contains("&&") && operators.contains("||")) else { return [] }
        var parts: [[ExprSyntax]] = [[]]
        for element in elements {
            if element.as(BinaryOperatorExprSyntax.self)?.operator.text == joiner {
                parts.append([])
            } else {
                parts[parts.count - 1].append(element)
            }
        }
        return parts.compactMap { part in
            guard part.count == 3 else { return nil }
            let single = SequenceExprSyntax(elements: ExprListSyntax(part.map { $0.detached }))
            guard let found = check(in: ExprSyntax(single)) else { return nil }
            return found.validWhenTrue == (joiner == "||") ? found : nil
        }
    }

    /// `name >= 0` and the like.
    private static func check(in expression: ExprSyntax) -> (name: String, validWhenTrue: Bool)? {
        guard let sequence = expression.as(SequenceExprSyntax.self) else { return nil }
        let elements = Array(sequence.elements)
        guard elements.count == 3, let name = SyntaxFacts.bareName(elements[0]),
            let op = elements[1].as(BinaryOperatorExprSyntax.self)?.operator.text
        else { return nil }
        // A `FILE *` or `DIR *` that fopen or opendir could not give is nil.
        if elements[2].is(NilLiteralExprSyntax.self) {
            switch op {
            case "!=": return (name, true)
            case "==": return (name, false)
            default: return nil
            }
        }
        // A mapping mmap could not make is `MAP_FAILED`, `(void *)-1`.
        if Self.mapFailed.contains(elements[2].trimmedDescription) {
            switch op {
            case "!=": return (name, true)
            case "==": return (name, false)
            default: return nil
            }
        }
        guard let value = literal(elements[2]) else { return nil }
        switch (op, value) {
        case (">=", 0), (">", -1), ("!=", -1): return (name, true)
        case ("<", 0), ("==", -1), ("<=", -1): return (name, false)
        default: return nil
        }
    }

    /// Whether `statements` tests `name > 0` or `name <= 0` (the POSIX pitfall where fd 0 is treated as invalid).
    static func checksStrictlyPositive(_ name: String, in statements: CodeBlockItemListSyntax) -> Bool {
        final class Finder: SyntaxVisitor {
            let name: String
            var found = false
            init(name: String) {
                self.name = name
                super.init(viewMode: .sourceAccurate)
            }
            override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
                guard !found else { return .skipChildren }
                let elements = Array(node.elements)
                if elements.count == 3, SyntaxFacts.bareName(elements[0]) == name,
                    let op = elements[1].as(BinaryOperatorExprSyntax.self)?.operator.text,
                    (op == ">" || op == "<="), ResourceRule.literal(elements[2]) == 0
                {
                    found = true
                }
                return .visitChildren
            }
        }
        let finder = Finder(name: name)
        finder.walk(statements)
        return finder.found
    }

    /// How Swift code writes mmap's failure result.
    static let mapFailed: Set<String> = [
        "MAP_FAILED", "UnsafeMutableRawPointer(bitPattern: -1)", "UnsafeMutableRawPointer(bitPattern: -1)!",
    ]

    private static func literal(_ expression: ExprSyntax) -> Int? {
        if let integer = expression.as(IntegerLiteralExprSyntax.self) { return Int(integer.literal.text) }
        if let prefix = expression.as(PrefixOperatorExprSyntax.self), prefix.operator.text == "-",
            let integer = prefix.expression.as(IntegerLiteralExprSyntax.self), let value = Int(integer.literal.text)
        {
            return -value
        }
        return nil
    }

    // MARK: - Acquisition

    fileprivate func acquiredKind(of call: CallSite) -> Int? {
        guard acquiringNames.contains(call.last) else { return nil }
        for (index, kind) in kinds.enumerated() {
            if let candidates = kind.acquireByName[call.last] {
                let count =
                    call.arguments.count + (call.node.trailingClosure == nil ? 0 : 1)
                    + call.node.additionalTrailingClosures.count
                if call.base.isEmpty {
                    // A closure or a local of that name is called, not a function.
                    if !properties.contains(call.callee), !locals.contains(call.callee),
                        candidates.contains(where: { $0.acceptsBare(count: count, enclosing: scope.type(of: "self")) })
                    {
                        return index
                    }
                } else {
                    let base = scope.type(of: call.base)
                    if candidates.contains(where: { $0.accepts(count: count, base: base) }) { return index }
                }
            }
            guard kind.holds == .result else { continue }
            if !kind.staticAcquires.isEmpty, let named = Self.staticCallee(call, locals: locals),
                kind.staticAcquires.contains(named)
            {
                return index
            }
            if let types = kind.methodAcquires[call.last], let receiver = Self.simpleName(call.base),
                isCatalogType(receiver, types)
            {
                return index
            }
            guard kind.acquire.contains(call.callee) else { continue }
            if isLocalMethod(call)
                || (call.base.isEmpty && (locals.contains(call.callee) || properties.contains(call.callee)))
                || call.arguments.count < (Self.minimumArguments[call.last] ?? 0)
            {
                continue
            }
            return index
        }
        return nil
    }

    /// The name a paired call makes held and its kind: the receiver of `x.begin()`, or the first argument of
    /// `lock(x, …)`, when it is a simple name (`self.` dropped). Nil for anything else, which no release could match.
    fileprivate func pairedAcquisition(of call: CallSite) -> (name: String, kind: Int)? {
        guard acquiringNames.contains(call.last) else { return nil }
        for (index, kind) in kinds.enumerated() {
            switch kind.holds {
            case .result:
                continue
            case .receiver where !kind.methodAcquires.isEmpty:
                // A catalog member: the receiver's type must be the one the catalog names.
                guard let types = kind.methodAcquires[call.last], let receiver = Self.simpleName(call.base),
                    isCatalogType(receiver, types)
                else { continue }
                if kind.requiresLocalHolder, !scope.typedLocals.contains(receiver) { continue }
                return (receiver, index)
            case .receiver:
                guard kind.acquire.contains(call.last), !call.base.isEmpty else { continue }
                let receiver = Self.simpleName(call.base)
                guard let receiver else { return nil }
                return (receiver, index)
            case .firstArgument:
                guard kind.acquire.contains(call.callee), let first = call.arguments.first,
                    call.arguments.count >= (Self.minimumArguments[call.last] ?? 0), !isLocalMethod(call),
                    let name = SyntaxFacts.bareName(Self.unwrapped(first.expression))
                else { continue }
                return (name, index)
            }
        }
        return nil
    }

    /// Whether the source states `name`'s type, and it is one of `types` or conforms to one the catalog lists.
    private func isCatalogType(_ name: String, _ types: Set<String>) -> Bool {
        guard let type = scope.type(of: name) else { return false }
        let simple = String(TypeScope.lastComponent(type))
        return types.contains { Catalog.type(simple, matches: $0) }
    }

    /// `Type.name` for a call of a static member on a type the call names (`UnsafeMutableBufferPointer<UInt8>.allocate`
    /// as `UnsafeMutableBufferPointer.allocate`), nil for anything else.
    static func staticCallee(_ call: CallSite, locals: Set<String>) -> String? {
        guard let member = call.node.calledExpression.as(MemberAccessExprSyntax.self), let base = member.base
        else { return nil }
        // A type is named by a reference, a generic one, or a module-qualified one: anything else (a call of a chain)
        // is a value, and is not read as text, which would cost the chain's length for every link.
        let named = base.as(GenericSpecializationExprSyntax.self)?.expression ?? base
        guard
            named.is(DeclReferenceExprSyntax.self)
                || named.as(MemberAccessExprSyntax.self)?.base?.is(DeclReferenceExprSyntax.self) == true,
            let type = TypeScope.normalized(base.trimmedDescription)
        else { return nil }
        let simple = TypeScope.lastComponent(type)
        guard simple.first?.isUppercase == true, !locals.contains(String(simple)) else { return nil }
        return simple + "." + member.declName.baseName.text
    }

    /// `x`, or `self.x` as `x`; nil for a dotted path through another value.
    static func simpleName(_ base: String) -> String? {
        var name = base.hasPrefix("self.") ? String(base.dropFirst(5)) : base
        // `device?.lockForConfiguration()` and `device!.unlock…()` name the same receiver as `device.…()`.
        while name.last == "?" || name.last == "!" { name.removeLast() }
        return name.isEmpty || name.contains(".") ? nil : name
    }

    static func unwrapped(_ expression: ExprSyntax) -> ExprSyntax {
        if let forced = expression.as(ForceUnwrapExprSyntax.self) { return forced.expression }
        return expression
    }

    /// A bare call to a name the file declares is that method, not the system call of the same name; a stored property's
    /// name (`open(url, fields)` on a `let open: (URL, HTTPFields) -> …`) is checked apart, in ``properties``.
    private func isLocalMethod(_ call: CallSite) -> Bool {
        call.base.isEmpty && declared.contains(call.callee)
    }

    /// The kind of handle `expression` produces, when it is, or contains in a closure it runs, an acquiring call.
    fileprivate func acquiredKindOfExpression(_ expression: ExprSyntax) -> Int? {
        for call in CallFinder.calls(in: expression) where Self.isValue(call.node, of: expression) {
            if let kind = acquiredKind(of: call) { return kind }
        }
        return nil
    }

    /// Whether a `let` or `var` of `name` is in scope at `node`: declared earlier in a block that encloses it. A
    /// declaration in another clause of an `#if` is not, so there the name is the member of the same name.
    static func declaresLocal(_ name: String, before node: Syntax) -> Bool {
        var current = node
        while let parent = current.parent {
            if let list = parent.as(CodeBlockItemListSyntax.self) {
                for item in list {
                    if item.position >= current.position { break }
                    guard case .decl(let declaration) = item.item,
                        let variable = declaration.as(VariableDeclSyntax.self)
                    else { continue }
                    if variable.bindings.contains(where: {
                        $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name
                    }) {
                        return true
                    }
                }
            }
            if parent.is(FunctionDeclSyntax.self) || parent.is(ClosureExprSyntax.self)
                || parent.is(InitializerDeclSyntax.self) || parent.is(AccessorDeclSyntax.self)
            {
                return false
            }
            current = parent
        }
        return false
    }

    /// Whether the call's result is the value `root` produces: `root` itself behind `try`, `await`, `!` or a branch of
    /// a ternary, or what a closure `root` runs returns (`try path.withCString { open($0, O_RDONLY) }`). A call whose
    /// result is an argument, a local of a closure or a statement of its own is not (`let manager = Manager(begin: {
    /// let id = app.beginBackgroundTask(…) … })` binds a manager).
    static func isValue(_ call: FunctionCallExprSyntax, of root: ExprSyntax) -> Bool {
        var current = Syntax(call)
        while current.id != root.id {
            guard let parent = current.parent else { return false }
            if parent.is(TryExprSyntax.self) || parent.is(AwaitExprSyntax.self) || parent.is(ForceUnwrapExprSyntax.self)
                || parent.is(TernaryExprSyntax.self)
            {
                current = parent
            } else if let list = parent.as(ExprListSyntax.self),
                let sequence = list.parent?.as(SequenceExprSyntax.self),
                list.contains(where: { $0.is(UnresolvedTernaryExprSyntax.self) }),
                list.first?.id != current.id
            {
                // `watch ? open(path, O_RDONLY) : -1`, as parsed: a branch, not the condition.
                current = Syntax(sequence)
            } else if parent.is(ReturnStmtSyntax.self) {
                guard let closure = enclosingClosure(of: parent) else { return false }
                current = Syntax(closure)
            } else if let item = parent.as(CodeBlockItemSyntax.self),
                let list = item.parent?.as(CodeBlockItemListSyntax.self),
                list.count == 1, let closure = list.parent?.as(ClosureExprSyntax.self)
            {
                // A closure of one expression returns it.
                current = Syntax(closure)
            } else if current.is(ClosureExprSyntax.self), let ran = parent.as(FunctionCallExprSyntax.self) {
                current = Syntax(ran)
            } else if current.is(ClosureExprSyntax.self), parent.is(LabeledExprSyntax.self),
                let ran = parent.parent?.parent?.as(FunctionCallExprSyntax.self)
            {
                current = Syntax(ran)
            } else {
                return false
            }
        }
        return true
    }

    /// The closure a `return` leaves, nil when it leaves a function.
    private static func enclosingClosure(of node: Syntax) -> ClosureExprSyntax? {
        var current = node.parent
        while let candidate = current {
            if let closure = candidate.as(ClosureExprSyntax.self) { return closure }
            if candidate.is(FunctionDeclSyntax.self) || candidate.is(AccessorDeclSyntax.self)
                || candidate.is(InitializerDeclSyntax.self)
            {
                return nil
            }
            current = candidate.parent
        }
        return nil
    }

    fileprivate final class AcquisitionFinder: SyntaxVisitor {
        private let rule: ResourceRule
        private(set) var found: [Acquisition] = []

        init(rule: ResourceRule) {
            self.rule = rule
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            for binding in node.bindings {
                guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
                    let value = binding.initializer?.value, !Self.isOptionalTry(value),
                    let kind = rule.acquiredKindOfExpression(value)
                else { continue }
                found.append(Acquisition(name: name, kind: kind, viaBinding: false))
            }
            return .skipChildren
        }

        override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
            let elements = Array(node.elements)
            if elements.count >= 3, elements[1].is(AssignmentExprSyntax.self),
                let name = SyntaxFacts.bareName(elements[0]), rule.locals.contains(name),
                ResourceRule.declaresLocal(name, before: Syntax(node)),
                !Self.isOptionalTry(elements[2]),
                let kind = rule.acquiredKindOfExpression(elements[2])
            {
                found.append(Acquisition(name: name, kind: kind, viaBinding: false))
            }
            // `_ = x.begin()` discards the result of a pair's acquisition: visited, as a statement call would be.
            return elements.first?.is(DiscardAssignmentExprSyntax.self) == true ? .visitChildren : .skipChildren
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            // Only a pair whose result is discarded: code that checks the result handles a failure the rule cannot
            // correlate with the release, so it is left alone.
            if Self.isStatement(node), let paired = rule.pairedAcquisition(of: CallSite(node: node)) {
                found.append(Acquisition(name: paired.name, kind: paired.kind, viaBinding: false))
            }
            return .visitChildren
        }

        /// A call that is a statement of its own, behind `try` or `await` at most.
        private static func isStatement(_ node: FunctionCallExprSyntax) -> Bool {
            var current = Syntax(node)
            while let parent = current.parent, parent.is(TryExprSyntax.self) || parent.is(AwaitExprSyntax.self) {
                current = parent
            }
            if current.parent?.is(CodeBlockItemSyntax.self) == true
                || current.parent?.is(ExpressionStmtSyntax.self) == true
            {
                return true
            }
            // `_ = url.startAccessingSecurityScopedResource()`: the result is discarded as plainly.
            guard let list = current.parent?.as(ExprListSyntax.self),
                let sequence = list.parent?.as(SequenceExprSyntax.self),
                list.count == 3, list.first?.is(DiscardAssignmentExprSyntax.self) == true,
                list.last.map(Syntax.init) == current
            else { return false }
            return sequence.parent?.is(CodeBlockItemSyntax.self) == true
        }

        /// `try?` makes the result optional, which this rule follows only through a binding.
        private static func isOptionalTry(_ expression: ExprSyntax) -> Bool {
            expression.as(TryExprSyntax.self)?.questionOrExclamationMark?.text == "?"
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    }

    // MARK: - Reporting

    private func finding(
        for leaked: Held,
        exit: Int,
        graph: ControlFlowGraph,
        transfer: (ControlFlowGraph.Node, ControlFlowGraph.Edge, HeldBitSet) -> HeldBitSet,
        universe: FunctionHeldUniverse,
        unit: FunctionUnit,
        correlation: BranchCorrelation,
        reassigned: Bool = false
    ) -> Finding? {
        let site = graph.nodes[leaked.site]
        let index = universe.siteIndices[leaked.site].first { universe.table[$0] == leaked }
        var route = [leaked.site, exit]
        if let index, Self.route(holding: leaked, index: index, to: exit, graph: graph, transfer: transfer) != nil {
            // Held there only along routes that take a branch against what the route has fixed: no run leaks there.
            guard
                let correlated = Self.route(
                    holding: leaked,
                    index: index,
                    to: exit,
                    graph: graph,
                    transfer: transfer,
                    correlation: correlation
                )
            else { return nil }
            route = correlated
        }
        // A condition on the route says which way it went, so the witness reads as the run that leaks.
        let steps = route.indices.compactMap { index -> Finding.Step? in
            let node = graph.nodes[route[index]]
            guard node.line > 0, !node.isDeferred else { return nil }
            var text = node.syntax.map { Self.firstLine(of: $0) } ?? ""
            if index + 1 < route.count, let taken = Self.direction(of: node, toward: route[index + 1]) {
                // A `for` loop's node is its sequence: true takes the next element, false leaves the loop.
                let isSequence = node.syntax?.parent?.as(ForStmtSyntax.self)?.sequence.id == node.syntax?.id
                text += isSequence ? (taken ? " (next element)" : " (loop ends)") : (taken ? " (true)" : " (false)")
            }
            return Finding.Step(line: node.line, text: text)
        }
        let lastNode = route.dropLast().last.map { graph.nodes[$0] }
        let how: String
        switch graph.nodes[exit].kind {
        case _ where reassigned: how = "is reassigned at line \(graph.nodes[exit].line)"
        case .exit(.threw): how = "throws at line \(lastNode?.line ?? 0)"
        case .exit(.returned): how = "returns at line \(lastNode?.line ?? 0)"
        default: how = "reaches its end"
        }
        let label = kinds[leaked.kind].label
        var message: String
        if kinds[leaked.kind].holds != .result {
            message = "the \(label) on `\(leaked.name)` begun here is not ended when the function \(how)"
        } else {
            message =
                "the \(label) `\(leaked.name)` acquired here is not closed, handed on or returned when "
                + (reassigned ? "it \(how)" : "the function \(how)")
            if label == "file descriptor", Self.checksStrictlyPositive(leaked.name, in: unit.statements) {
                message +=
                    " (note: `\(leaked.name) > 0` misses fd 0, which is a valid POSIX descriptor; check `\(leaked.name) >= 0`)"
            }
        }
        return Finding(
            rule: .leakOnExit,
            severity: severity,
            path: unit.path,
            line: site.line,
            column: site.syntax.map(unit.column(of:)) ?? 1,
            function: unit.name,
            message: message,
            witness: steps
        )
    }

    /// The shortest route from the acquisition of `leaked` to `exit` on which it stays held: an edge is taken only if
    /// the transfer along it, from a state holding `leaked` alone, still holds it. The merged state at a node is not
    /// enough: it holds the handle at a release that only another path reaches with the handle open.
    static func route(
        holding leaked: Held,
        index: Int,
        to exit: Int,
        graph: ControlFlowGraph,
        transfer: (ControlFlowGraph.Node, ControlFlowGraph.Edge, HeldBitSet) -> HeldBitSet
    ) -> [Int]? {
        var alone = HeldBitSet()
        alone.insertIndex(index, held: leaked)
        let site = graph.nodes[leaked.site]
        var parent: [Int: Int] = [:]
        var queue: [Int] = []
        // Leave the acquiring statement by an edge that completes it: on its own throw edge nothing was acquired.
        for edge in site.successors
        where parent[edge.target] == nil && transfer(site, edge, HeldBitSet()).contains(index, held: leaked) {
            parent[edge.target] = site.id
            queue.append(edge.target)
        }
        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            if current == exit {
                var path = [exit]
                while let previous = parent[path[path.count - 1]] {
                    path.append(previous)
                    if previous == site.id { break }
                }
                return path.reversed()
            }
            let node = graph.nodes[current]
            for edge in node.successors
            where (edge.target == exit || edge.target != site.id) && parent[edge.target] == nil
                && transfer(node, edge, alone).contains(index, held: leaked)
            {
                parent[edge.target] = current
                queue.append(edge.target)
            }
        }
        return nil
    }

    /// The shortest route of ``route(holding:index:to:graph:transfer:)`` that the facts of ``BranchCorrelation``
    /// allow, from the function's entry: `nil` when every route takes a branch its facts contradict. A search
    /// over (node, facts) pairs, before and after the acquisition; past `limit` pairs it gives up and returns the route
    /// without facts.
    static func route(
        holding leaked: Held,
        index: Int,
        to exit: Int,
        graph: ControlFlowGraph,
        transfer: (ControlFlowGraph.Node, ControlFlowGraph.Edge, HeldBitSet) -> HeldBitSet,
        correlation: BranchCorrelation,
        limit: Int = 10_000
    ) -> [Int]? {
        let plain = route(holding: leaked, index: index, to: exit, graph: graph, transfer: transfer)
        guard let plain, !correlation.isEmpty else { return plain }
        struct State: Hashable {
            var node: Int
            var facts: BranchCorrelation.Facts
            var holding: Bool
        }
        var alone = HeldBitSet()
        alone.insertIndex(index, held: leaked)
        let site = leaked.site
        let start = State(node: graph.entry, facts: .init(), holding: false)
        // Most leaks are real: the plain route, after the shortest run to the acquisition, is already one the facts
        // allow, and the search below is not needed.
        if let facts = firstFacts(at: site, from: start.facts, graph: graph, correlation: correlation, limit: limit) {
            var walked: BranchCorrelation.Facts? = facts
            for (from, to) in zip(plain, plain.dropFirst()) {
                guard let current = walked else { break }
                let node = graph.nodes[from]
                walked = nil
                for edge in node.successors
                where edge.target == to
                    && transfer(node, edge, from == site ? HeldBitSet() : alone).contains(index, held: leaked)
                {
                    walked = correlation.step(current, from: from, along: edge)
                    if walked != nil { break }
                }
            }
            if walked != nil { return plain }
        }
        var parent: [State: State] = [start: start]
        var queue = [start]
        var head = 0
        while head < queue.count {
            if parent.count > limit { return plain }
            let current = queue[head]
            head += 1
            if current.holding && current.node == exit {
                var path = [current.node]
                var state = current
                while let previous = parent[state], previous != state, previous.holding || previous.node == site {
                    path.append(previous.node)
                    if !previous.holding { break }
                    state = previous
                }
                return path.reversed()
            }
            let node = graph.nodes[current.node]
            for edge in node.successors {
                guard let facts = correlation.step(current.facts, from: current.node, along: edge) else { continue }
                var nexts: [State] = []
                if current.holding {
                    // As in the plain route: the handle stays held, and the route does not run the acquisition again.
                    if edge.target == exit || edge.target != site,
                        transfer(node, edge, alone).contains(index, held: leaked)
                    {
                        nexts.append(State(node: edge.target, facts: facts, holding: true))
                    }
                } else {
                    // Before the route, a run may pass the acquisition and release it any number of times (a loop
                    // whose later iteration leaks): it goes on without the handle as well as with it.
                    nexts.append(State(node: edge.target, facts: facts, holding: false))
                    if current.node == site, transfer(node, edge, HeldBitSet()).contains(index, held: leaked) {
                        nexts.append(State(node: edge.target, facts: facts, holding: true))
                    }
                }
                for next in nexts where parent[next] == nil {
                    parent[next] = current
                    queue.append(next)
                }
            }
        }
        return nil
    }

    /// The facts of the shortest run from the entry to `site`, or `nil` past `limit` states.
    private static func firstFacts(
        at site: Int,
        from start: BranchCorrelation.Facts,
        graph: ControlFlowGraph,
        correlation: BranchCorrelation,
        limit: Int
    ) -> BranchCorrelation.Facts? {
        struct State: Hashable {
            var node: Int
            var facts: BranchCorrelation.Facts
        }
        var seen: Set<State> = [State(node: graph.entry, facts: start)]
        var queue = [State(node: graph.entry, facts: start)]
        var head = 0
        while head < queue.count, seen.count <= limit {
            let current = queue[head]
            head += 1
            if current.node == site { return current.facts }
            for edge in graph.nodes[current.node].successors {
                guard let facts = correlation.step(current.facts, from: current.node, along: edge) else { continue }
                let next = State(node: edge.target, facts: facts)
                if seen.insert(next).inserted { queue.append(next) }
            }
        }
        return nil
    }

    /// Which way a condition went from `node` to `next`: `nil` when `node` is not a two-way branch, or both of its
    /// edges lead to `next`.
    static func direction(of node: ControlFlowGraph.Node, toward next: Int) -> Bool? {
        let kinds = Set(node.successors.filter { $0.target == next }.map(\.kind))
        if kinds == [.whenTrue] { return true }
        if kinds == [.whenFalse] { return false }
        return nil
    }

    private static func firstLine(of syntax: Syntax) -> String {
        let line = syntax.trimmedDescription.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        return line.count > 100 ? String(line.prefix(100)) + "…" : line
    }
}

/// Which identifiers a syntax subtree releases and which it hands on.
final class UseClassifier: SyntaxVisitor {
    private let releaseCallees: Set<String>
    private let releaseMethods: Set<String>
    private let releaseArgumentMethods: Set<String>
    private(set) var released: Set<String> = []
    private(set) var transferred: Set<String> = []

    fileprivate init(kinds: [ResourceRule.Kind]) {
        releaseCallees = Set(kinds.flatMap(\.release))
        releaseMethods = Set(kinds.flatMap(\.releaseMethods))
        releaseArgumentMethods = Set(kinds.flatMap(\.releaseArgumentMethods))
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let call = CallSite(node: node)
        if releaseCallees.contains(call.callee) || releaseArgumentMethods.contains(call.last) {
            for argument in call.arguments {
                if let name = SyntaxFacts.bareName(ResourceRule.unwrapped(argument.expression)) {
                    released.insert(name)
                }
            }
        } else if releaseMethods.contains(call.last), let receiver = ResourceRule.simpleName(call.base) {
            released.insert(receiver)
        } else {
            // A method called on what was acquired: a descriptor or a stream has none, so this is an object that wraps the
            // handle and lets go of it itself (`lock.release()`), and what it does is not this rule's to follow.
            if let receiver = ResourceRule.simpleName(call.base) { transferred.insert(receiver) }
            if !ResourceRule.isNonOwning(call.last) {
                for argument in call.arguments {
                    if let name = SyntaxFacts.bareName(argument.expression) ?? Self.projected(argument.expression) {
                        transferred.insert(name)
                    }
                }
            }
        }
        return .visitChildren
    }

    override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
        if let value = node.expression { handOn(value) }
        return .visitChildren
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for binding in node.bindings { if let value = binding.initializer?.value { handOn(value) } }
        return .visitChildren
    }

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        if elements.count == 3, elements[1].is(AssignmentExprSyntax.self) { handOn(elements[2]) }
        return .visitChildren
    }

    /// The value a projection is read from: `buffer` of `buffer.baseAddress!` passed to `Data(bytesNoCopy:…)`.
    // @dl:accept -- intentional expression-unwrapping loop distinct from SyntaxFacts.stripped
    static func projected(_ expression: ExprSyntax) -> String? {
        var current = expression
        while true {
            if let forced = current.as(ForceUnwrapExprSyntax.self) {
                current = forced.expression
            } else if let optional = current.as(OptionalChainingExprSyntax.self) {
                current = optional.expression
            } else if let member = current.as(MemberAccessExprSyntax.self), let base = member.base {
                guard let name = SyntaxFacts.bareName(base) else { current = base; continue }
                return name
            } else {
                return nil
            }
        }
    }

    /// A bare identifier, or a tuple of them, stored or returned.
    private func handOn(_ expression: ExprSyntax) {
        var value = SyntaxFacts.stripped(expression)
        // `return bytes!` hands on what `bytes` holds.
        while let forced = value.as(ForceUnwrapExprSyntax.self) { value = SyntaxFacts.stripped(forced.expression) }
        if let name = SyntaxFacts.bareName(value) {
            transferred.insert(name)
        } else if let tuple = value.as(TupleExprSyntax.self) {
            for element in tuple.elements { handOn(element.expression) }
        }
    }
}

/// The names `let` and `var` declare in a function, closures and nested functions left out.
private final class VariableNames: SyntaxVisitor {
    private var names: Set<String> = []

    // @dl:accept -- minimal local-variable collector distinct from AssignmentFinder
    static func declared(in syntax: some SyntaxProtocol) -> Set<String> {
        let visitor = VariableNames(viewMode: .sourceAccurate)
        visitor.walk(syntax)
        return visitor.names
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for binding in node.bindings {
            if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text { names.insert(name) }
        }
        return .skipChildren
    }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

/// Where a function's body ends a pair, by the name it ends it on, closures included.
struct ReleaseSites {
    struct Site {
        let offset: Int
        let inClosure: Bool
    }

    private(set) var sites: [String: [Site]] = [:]

    init(kinds: [ResourceRule.Kind], statements: CodeBlockItemListSyntax) {
        let callees = Set(kinds.flatMap(\.release))
        let methods = Set(kinds.flatMap(\.releaseMethods))
        for call in CallFinder.calls(in: statements) {
            var names: [String] = []
            if callees.contains(call.callee), let first = call.arguments.first,
                let name = SyntaxFacts.bareName(ResourceRule.unwrapped(first.expression))
            {
                names.append(name)
            } else if methods.contains(call.last), let receiver = ResourceRule.simpleName(call.base) {
                names.append(receiver)
            }
            guard !names.isEmpty else { continue }
            var inClosure = false
            var current = call.node.parent
            while let node = current, node.id != statements.id {
                if node.is(ClosureExprSyntax.self) { inClosure = true; break }
                current = node.parent
            }
            let site = Site(offset: call.node.positionAfterSkippingLeadingTrivia.utf8Offset, inClosure: inClosure)
            for name in names { sites[name, default: []].append(site) }
        }
    }
}
