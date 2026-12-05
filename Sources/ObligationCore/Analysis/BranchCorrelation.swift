import ControlFlow
import SwiftSyntax

/// What a path has fixed about the names the function's conditions test, so that a route to a leak can be checked
/// against the branches it takes.
///
/// It applies ESP (Das, Lerner & Seigle 2002, "ESP: Path-Sensitive Program Verification in Polynomial Time", PLDI) to
/// the one property `leak-on-exit` tracks, a handle held. ESP keeps the property state exactly and adds the execution
/// facts that decide branches. The facts here are the values of the conditions' atoms:
///
/// - a flag, tested as `c` or `!c`: a parameter, a `let`, or a `var` given only `true` or `false`;
/// - whether an optional is set, tested as `p != nil`, `p == nil`, `let p` or `let q = p`. A `var p: T?` is `nil` until
///   it is given a value, and after `p = nil`; it is set after `p = 1`, `p = "s"` and the like.
///
/// The dataflow merges every path, so it holds a handle at an exit even when the only route that keeps it held takes
/// `if c` one way to acquire and the other way past the release (`if c { fd = open(…) } … if c { close(fd) }`). That
/// route is no run. ``ResourceRule/route(holding:index:to:graph:transfer:correlation:limit:)`` reports a leak only
/// along a route the facts allow.
///
/// A name is tracked only when its facts are sure on every run: a parameter not passed `inout`, or a `let` or `var` in
/// the body's own statements; bound once in the body; never named in a closure or nested function, never passed
/// `inout`, never the base of a member (`p.take()` sets `p` to `nil`); and tested only as a flag or only against
/// `nil` (inside `if let c`, `c` is the unwrapped value). Any other assignment of it, or one nested in a statement
/// whose parts are steps of their own, makes it unknown, and an unknown name prunes nothing.
struct BranchCorrelation {
    /// What a route knows: for each tracked name, by its bit, whether it is true (set), false (`nil`), or unknown.
    struct Facts: Hashable {
        var isTrue: UInt64 = 0
        var isFalse: UInt64 = 0
    }

    private enum Kind { case flag, optional }

    /// The tracked names, by bit.
    let names: [String]
    /// Per node: the names it declares or assigns, and the value they take (`nil`: unknown).
    private let effects: [[(bit: UInt64, value: Bool?)]]
    /// Per condition node: the names it tests, and their value when the condition holds.
    private let tests: [[(bit: UInt64, whenTrue: Bool)]]
    /// Per condition node: whether its false edge decides its one test (a list of several says nothing there).
    private let decidesWhenFalse: [Bool]

    /// At most this many names are tracked; the others are unknown.
    static let maximumNames = 16

    var isEmpty: Bool { names.isEmpty }

    init(graph: ControlFlowGraph, statements: CodeBlockItemListSyntax, parameters: [String]) {
        let survey = Survey(body: statements.id)
        survey.walk(statements)
        var kinds: [String: Set<Kind>] = [:]
        for node in graph.nodes where node.kind == .condition {
            if let list = node.syntax?.as(ConditionElementListSyntax.self) {
                for element in list {
                    if let test = Self.test(element) { kinds[test.name, default: []].insert(test.kind) }
                }
            }
        }
        let parameters = Set(parameters)
        let candidates = kinds.filter { name, kinds in
            guard kinds.count == 1, !survey.excluded.contains(name) else { return false }
            let bindings = survey.patterns[name, default: 0]
            if parameters.contains(name) { return bindings == 0 }
            return bindings == 1 && survey.topLevel.contains(name)
        }
        names = Array(candidates.keys.sorted().prefix(Self.maximumNames))
        let tracked = Dictionary(
            uniqueKeysWithValues: names.enumerated().map {
                ($1, (bit: UInt64(1) << UInt64($0), kind: kinds[$1]!.first!))
            }
        )
        guard !tracked.isEmpty else {
            effects = []
            tests = []
            decidesWhenFalse = []
            return
        }
        effects = graph.nodes.map { node in
            guard node.kind != .condition, let syntax = node.syntax else { return [] }
            let finder = AssignmentFinder(viewMode: .sourceAccurate)
            finder.walk(syntax)
            return finder.found.compactMap { found in
                guard let (bit, kind) = tracked[found.name] else { return nil }
                return (bit, found.nested ? nil : Self.value(of: found.value, declared: found.declared, kind: kind))
            }
        }
        var tests: [[(bit: UInt64, whenTrue: Bool)]] = []
        var decides: [Bool] = []
        for node in graph.nodes {
            guard node.kind == .condition, let list = node.syntax?.as(ConditionElementListSyntax.self) else {
                tests.append([])
                decides.append(false)
                continue
            }
            tests.append(
                list.compactMap { Self.test($0) }.compactMap { test in
                    tracked[test.name].map { ($0.bit, test.whenTrue) }
                }
            )
            decides.append(list.count == 1)
        }
        self.tests = tests
        decidesWhenFalse = decides
    }

    /// What `facts` become along `edge` out of `node`: `nil` when the edge contradicts them.
    func step(_ facts: Facts, from node: Int, along edge: ControlFlowGraph.Edge) -> Facts? {
        guard !names.isEmpty else { return facts }
        var facts = facts
        for (bit, value) in effects[node] {
            facts.isTrue = value == true ? facts.isTrue | bit : facts.isTrue & ~bit
            facts.isFalse = value == false ? facts.isFalse | bit : facts.isFalse & ~bit
        }
        for (bit, whenTrue) in tests[node] {
            let held: Bool
            switch edge.kind {
            case .whenTrue: held = true
            case .whenFalse where decidesWhenFalse[node]: held = false
            default: continue
            }
            if held == whenTrue {
                if facts.isFalse & bit != 0 { return nil }
                facts.isTrue |= bit
            } else {
                if facts.isTrue & bit != 0 { return nil }
                facts.isFalse |= bit
            }
        }
        return facts
    }

    /// The value a declaration or an assignment gives a name of `kind`: `nil` when it is not sure.
    private static func value(of expression: ExprSyntax?, declared: Bool, kind: Kind) -> Bool? {
        switch kind {
        case .flag:
            return expression?.as(BooleanLiteralExprSyntax.self).map { $0.literal.tokenKind == .keyword(.true) }
        case .optional:
            // `var p: T?` is `nil`; a `let` or a non-optional `var` without a value is read only once assigned.
            guard let expression else { return declared ? false : nil }
            if expression.is(NilLiteralExprSyntax.self) { return false }
            let literal =
                expression.is(IntegerLiteralExprSyntax.self) || expression.is(FloatLiteralExprSyntax.self)
                || expression.is(StringLiteralExprSyntax.self) || expression.is(BooleanLiteralExprSyntax.self)
                || expression.is(ArrayExprSyntax.self) || expression.is(DictionaryExprSyntax.self)
            return literal ? true : nil
        }
    }

    /// `c`, `!c`, `p != nil`, `p == nil`, `nil != p`, `let p` and `let q = p`: the name, its value when the condition
    /// holds (true for set), and what it is.
    private static func test(_ element: ConditionElementSyntax) -> (name: String, whenTrue: Bool, kind: Kind)? {
        switch element.condition {
        case .expression(let expression):
            var expression = expression
            while let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1,
                let only = tuple.elements.first, only.label == nil
            {
                expression = only.expression
            }
            if let name = expression.as(DeclReferenceExprSyntax.self), name.argumentNames == nil {
                return (name.baseName.text, true, .flag)
            }
            if let not = expression.as(PrefixOperatorExprSyntax.self), not.operator.text == "!",
                let name = not.expression.as(DeclReferenceExprSyntax.self), name.argumentNames == nil
            {
                return (name.baseName.text, false, .flag)
            }
            guard let sequence = expression.as(SequenceExprSyntax.self) else { return nil }
            let parts = Array(sequence.elements)
            guard parts.count == 3, let op = parts[1].as(BinaryOperatorExprSyntax.self)?.operator.text,
                op == "!=" || op == "=="
            else { return nil }
            let name: String?
            if parts[2].is(NilLiteralExprSyntax.self) {
                name = parts[0].as(DeclReferenceExprSyntax.self)?.baseName.text
            } else if parts[0].is(NilLiteralExprSyntax.self) {
                name = parts[2].as(DeclReferenceExprSyntax.self)?.baseName.text
            } else {
                name = nil
            }
            return name.map { ($0, op == "!=", .optional) }
        case .optionalBinding(let binding):
            guard binding.bindingSpecifier.tokenKind == .keyword(.let) else { return nil }
            if let value = binding.initializer?.value {
                return value.as(DeclReferenceExprSyntax.self).map { ($0.baseName.text, true, .optional) }
            }
            return binding.pattern.as(IdentifierPatternSyntax.self).map { ($0.identifier.text, true, .optional) }
        default:
            return nil
        }
    }

    /// The candidates in a body, and what rules them out.
    private final class Survey: SyntaxVisitor {
        /// A `let` with a value or a `var`, with no attribute, in the body's own statements.
        var topLevel: Set<String> = []
        /// How many patterns bind each name, other than an `if let p`, `guard let p` or `if let p = p` that unwraps it.
        var patterns: [String: Int] = [:]
        /// Names a closure or nested function mentions, that are passed `inout`, or that a member is named on.
        var excluded: Set<String> = []
        private var depth = 0
        private let body: SyntaxIdentifier

        init(body: SyntaxIdentifier) {
            self.body = body
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            // In the body's own statement list: in scope from here to the end, and declared once per run.
            guard depth == 0, node.parent?.parent?.id == body, node.attributes.isEmpty else { return .visitChildren }
            let isVar = node.bindingSpecifier.tokenKind == .keyword(.var)
            for binding in node.bindings where binding.accessorBlock == nil && (isVar || binding.initializer != nil) {
                if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text {
                    topLevel.insert(name)
                }
            }
            return .visitChildren
        }

        override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
            // `if let p` and `if let p = p` unwrap `p`; `if let p = other` binds a new `p` over it.
            if let binding = node.parent?.as(OptionalBindingConditionSyntax.self),
                binding.bindingSpecifier.tokenKind == .keyword(.let),
                binding.initializer.map({
                    $0.value.as(DeclReferenceExprSyntax.self)?.baseName.text == node.identifier.text
                }) ?? true
            {
                return .visitChildren
            }
            patterns[node.identifier.text, default: 0] += 1
            return .visitChildren
        }

        /// `p.take()` sets `p` to `nil`, `c.toggle()` flips `c`: a member named on the name itself may change it.
        override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
            if let name = node.base?.as(DeclReferenceExprSyntax.self)?.baseName.text { excluded.insert(name) }
            return .visitChildren
        }

        override func visit(_ node: InOutExprSyntax) -> SyntaxVisitorContinueKind {
            if let name = node.expression.as(DeclReferenceExprSyntax.self)?.baseName.text { excluded.insert(name) }
            return .visitChildren
        }

        override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
            if depth > 0 { excluded.insert(node.baseName.text) }
            return .visitChildren
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
            depth += 1
            return .visitChildren
        }
        override func visitPost(_ node: ClosureExprSyntax) { depth -= 1 }
        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            depth += 1
            return .visitChildren
        }
        override func visitPost(_ node: FunctionDeclSyntax) { depth -= 1 }
        override func visit(_ node: AccessorBlockSyntax) -> SyntaxVisitorContinueKind {
            depth += 1
            return .visitChildren
        }
        override func visitPost(_ node: AccessorBlockSyntax) { depth -= 1 }
    }

    /// The names a step declares or assigns, with the value written; `nested` when the write is inside a block of the
    /// step, which may or may not run.
    private final class AssignmentFinder: SyntaxVisitor {
        var found: [(name: String, value: ExprSyntax?, declared: Bool, nested: Bool)] = []
        private var depth = 0

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            for binding in node.bindings {
                guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
                let optional =
                    binding.typeAnnotation.map {
                        $0.type.is(OptionalTypeSyntax.self) || $0.type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self)
                    } ?? false
                let implicitNil = node.bindingSpecifier.tokenKind == .keyword(.var) && optional
                found.append((name, binding.initializer?.value, binding.initializer == nil && implicitNil, depth > 0))
            }
            return .visitChildren
        }

        override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
            let parts = Array(node.elements)
            guard parts.count >= 3 else { return .visitChildren }
            let assigns = parts[1].is(AssignmentExprSyntax.self)
            // `x += 1`, `x <<= 1`, and any operator of that shape: it takes `x` inout.
            let compound =
                parts[1].as(BinaryOperatorExprSyntax.self).map {
                    let op = $0.operator.text
                    return op.hasSuffix("=") && !["==", "!=", "<=", ">=", "===", "!=="].contains(op)
                } ?? false
            guard assigns || compound else { return .visitChildren }
            if assigns, parts.count == 3, let name = parts[0].as(DeclReferenceExprSyntax.self)?.baseName.text {
                found.append((name, parts[2], false, depth > 0))
            } else {
                // `(p, q) = …`, `p = a ?? b`, `x += 1`: whatever the left side names is unknown.
                let names = NameCollector(viewMode: .sourceAccurate)
                names.walk(parts[0])
                found += names.names.map { ($0, nil, false, true) }
            }
            return .visitChildren
        }

        override func visit(_ node: CodeBlockSyntax) -> SyntaxVisitorContinueKind {
            depth += 1
            return .visitChildren
        }
        override func visitPost(_ node: CodeBlockSyntax) { depth -= 1 }
        override func visit(_ node: SwitchCaseSyntax) -> SyntaxVisitorContinueKind {
            depth += 1
            return .visitChildren
        }
        override func visitPost(_ node: SwitchCaseSyntax) { depth -= 1 }
        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    }

    private final class NameCollector: SyntaxVisitor {
        var names: [String] = []
        override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
            names.append(node.baseName.text)
            return .visitChildren
        }
    }
}
