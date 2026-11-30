import SwiftSyntax

/// The types the names of one function have where the source says so: its parameters, `let x: T`, `let x = T(...)`,
/// `self` as the enclosing type, and a capitalised name as the type it names (roadmap 0025, F4).
struct TypeScope {
    private var types: [String: String] = [:]
    private var selfType: String?
    /// The names the function declares itself (parameters and locals, typed or not): they hide members.
    private var own: Set<String> = []
    private var members: [String: String] = [:]
    /// The locals whose type the source states, parameters left out.
    private(set) var typedLocals: Set<String> = []

    init() {}

    init(_ unit: FunctionUnit, locals: Set<String> = []) {
        selfType = unit.typeName
        members = unit.memberTypes
        own = locals.union(unit.parameters.map(\.name))
        for parameter in unit.parameters {
            if let type = Self.normalized(parameter.type) { types[parameter.name] = type }
        }
        for (name, type) in Collector.locals(in: unit.statements) where types[name] == nil {
            types[name] = type
            typedLocals.insert(name)
        }
    }

    /// The type of a call's base (`door`, `self`, `Store`), or nil when it is not known.
    func type(of base: String) -> String? {
        if base.hasPrefix("self."), !base.dropFirst(5).contains(".") { return members[String(base.dropFirst(5))] }
        guard !base.isEmpty, !base.contains(".") else { return nil }
        if base == "self" { return selfType }
        if let known = types[base] { return known }
        if !own.contains(base), let member = members[base] { return member }
        return base.first?.isUppercase == true ? base : nil
    }

    /// The type a binding states: its annotation, or the type it constructs (`= NSLock()`).
    static func declaredType(_ binding: PatternBindingSyntax) -> String? {
        if let annotation = binding.typeAnnotation { return normalized(annotation.type.trimmedDescription) }
        guard let value = binding.initializer?.value,
            let call = SyntaxFacts.stripped(value).as(FunctionCallExprSyntax.self),
            let reference = call.calledExpression.as(DeclReferenceExprSyntax.self),
            reference.baseName.text.first?.isUppercase == true
        else { return nil }
        return reference.baseName.text
    }

    static func lastComponent(_ type: String) -> Substring {
        type.split(separator: ".").last ?? Substring(type)
    }

    /// A nominal type's name without optionality, `some`/`any` or generic arguments; nil for tuples, functions,
    /// collections and other shapes.
    static func normalized(_ written: String) -> String? {
        var type = Substring(written)
        for prefix in ["inout ", "some ", "any ", "borrowing ", "consuming "] where type.hasPrefix(prefix) {
            type = type.dropFirst(prefix.count)
        }
        while let last = type.last, last == "?" || last == "!" { type = type.dropLast() }
        if let angle = type.firstIndex(of: "<") { type = type[..<angle] }
        guard let first = type.first, first.isLetter || first == "_",
            type.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
        else { return nil }
        return String(type)
    }

    /// `let x: T` and `let x = T(...)` in a body, nested functions and closures left out.
    private final class Collector: SyntaxVisitor {
        private(set) var found: [(String, String)] = []

        static func locals(in body: some SyntaxProtocol) -> [(String, String)] {
            let collector = Collector(viewMode: .sourceAccurate)
            collector.walk(body)
            return collector.found
        }

        override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
            guard let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else {
                return .visitChildren
            }
            if let type = TypeScope.declaredType(node) { found.append((name, type)) }
            return .visitChildren
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    }
}
