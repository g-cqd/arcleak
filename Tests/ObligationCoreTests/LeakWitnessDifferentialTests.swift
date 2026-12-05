import Foundation
import ObligationCore
import Testing

/// `leak-on-exit` against a concrete interpreter: random functions that open a descriptor and close it on some paths,
/// with nested `if`, `guard`, `return` and `throw` over conditions that are parameters (at most 8, so that every input
/// is run). In the first test each is read once. In the second they are read again, negated, and mixed with an optional
/// `p` and a flag `b` that the function sets, so that branches are correlated and some routes the dataflow merges are
/// no run.
@Suite struct LeakWitnessDifferentialTests {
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

    /// `c3`, `!c3`, `p != nil`, `p == nil`, `b` or `!b`.
    private enum Atom {
        case parameter(Int, negated: Bool)
        case optional(set: Bool)
        case flag(negated: Bool)

        var text: String {
            switch self {
            case .parameter(let index, let negated): (negated ? "!" : "") + "c\(index)"
            case .optional(let set): set ? "p != nil" : "p == nil"
            case .flag(let negated): negated ? "!b" : "b"
            }
        }
    }

    private indirect enum Statement {
        case work
        case close
        case exit(throws: Bool)
        case setOptional(isNil: Bool)
        case setFlag
        case branch(condition: Atom, then: [Statement], otherwise: [Statement]?)
        case guarded(condition: Atom, otherwise: [Statement])
    }

    private enum End: Equatable {
        case returned(line: Int)
        case threw(line: Int)
        case fellOff
    }

    /// One function per seed; `lines[i]` is the source line of statement `i` in pre-order.
    private struct Program {
        var source = ""
        var body: [Statement] = []
        var conditionCount = 0
        var line: [String: Int] = [:]
    }

    /// A fresh parameter, or in a correlated program one read before, negated, or a test of `p` or `b`.
    private static func atom(correlated: Bool, conditions: inout Int, random: inout Generator) -> Atom {
        guard correlated else {
            conditions += 1
            return .parameter(conditions - 1, negated: false)
        }
        switch Int.random(in: 0..<6, using: &random) {
        case 0...2:
            let reuse = conditions > 0 && (conditions == 8 || Bool.random(using: &random))
            let index = reuse ? Int.random(in: 0..<conditions, using: &random) : conditions
            if !reuse { conditions += 1 }
            return .parameter(index, negated: Int.random(in: 0..<3, using: &random) == 0)
        case 3...4: return .optional(set: Bool.random(using: &random))
        default: return .flag(negated: Bool.random(using: &random))
        }
    }

    private static func block(depth: Int, correlated: Bool, conditions: inout Int, random: inout Generator)
        -> [Statement]
    {
        var statements: [Statement] = []
        for _ in 0..<Int.random(in: 1...3, using: &random) {
            switch Int.random(in: 0..<(correlated ? 13 : 10), using: &random) {
            case 0...1: statements.append(.work)
            case 2...3: statements.append(.close)
            case 4: statements.append(.exit(throws: Bool.random(using: &random)))
            case 5...7 where depth < 3 && conditions < 8:
                let condition = atom(correlated: correlated, conditions: &conditions, random: &random)
                let then = block(depth: depth + 1, correlated: correlated, conditions: &conditions, random: &random)
                let otherwise =
                    Bool.random(using: &random)
                    ? block(depth: depth + 1, correlated: correlated, conditions: &conditions, random: &random) : nil
                statements.append(.branch(condition: condition, then: then, otherwise: otherwise))
            case 8...9 where depth < 3 && conditions < 8:
                let condition = atom(correlated: correlated, conditions: &conditions, random: &random)
                var otherwise = block(
                    depth: depth + 1,
                    correlated: correlated,
                    conditions: &conditions,
                    random: &random
                )
                if case .exit = otherwise.last {} else { otherwise.append(.exit(throws: Bool.random(using: &random))) }
                statements.append(.guarded(condition: condition, otherwise: otherwise))
            case 10: statements.append(.setOptional(isNil: false))
            case 11: statements.append(.setOptional(isNil: true))
            case 12: statements.append(.setFlag)
            default: statements.append(.work)
            }
            if case .exit = statements.last { break }
        }
        return statements
    }

    private static func render(_ statements: [Statement], indent: String, into lines: inout [String]) {
        for statement in statements {
            switch statement {
            case .work: lines.append("\(indent)n += 1")
            case .close: lines.append("\(indent)close(fd)")
            case .exit(let throwing): lines.append(indent + (throwing ? "throw E()" : "return n"))
            case .setOptional(let isNil): lines.append(indent + (isNil ? "p = nil" : "p = 1"))
            case .setFlag: lines.append("\(indent)b = true")
            case .branch(let condition, let then, let otherwise):
                lines.append("\(indent)if \(condition.text) {")
                render(then, indent: indent + "    ", into: &lines)
                if let otherwise {
                    lines.append("\(indent)} else {")
                    render(otherwise, indent: indent + "    ", into: &lines)
                }
                lines.append("\(indent)}")
            case .guarded(let condition, let otherwise):
                lines.append("\(indent)guard \(condition.text) else {")
                render(otherwise, indent: indent + "    ", into: &lines)
                lines.append("\(indent)}")
            }
        }
    }

    /// The first statement of the body is on line 4, or 6 in a correlated program, which declares `p` and `b` first.
    private static func program(
        seed: UInt64,
        correlated: Bool = false
    ) -> (source: String, body: [Statement], conditions: Int) {
        var random = Generator(state: seed)
        var conditions = 0
        let body = block(depth: 0, correlated: correlated, conditions: &conditions, random: &random)
        let parameters = (0..<conditions).map { "c\($0): Bool" }.joined(separator: ", ")
        var lines = ["func f(\(parameters)) throws -> Int {", "    var n = 0"]
        if correlated { lines += ["    var p: Int? = nil", "    var b = false"] }
        lines.append("    let fd = open(\"p\", O_RDONLY)")
        render(body, indent: "    ", into: &lines)
        lines.append("    return n")
        lines.append("}")
        return (lines.joined(separator: "\n"), body, conditions)
    }

    /// Runs `statements` from `line` (the line of their first statement) and returns where the run ends, whether the
    /// descriptor is still open there, and the conditions it read with their values.
    private struct Run {
        var open = true
        var read: [Int: Bool] = [:]
        var end: End?
        var optionalIsSet = false
        var flag = false

        mutating func evaluate(_ atom: Atom, values: [Bool]) -> Bool {
            switch atom {
            case .parameter(let index, let negated):
                read[index] = values[index]
                return values[index] != negated
            case .optional(let set): return optionalIsSet == set
            case .flag(let negated): return flag != negated
            }
        }
    }

    @discardableResult
    private static func execute(
        _ statements: [Statement],
        line: inout Int,
        values: [Bool],
        run: inout Run
    ) -> Bool {
        for statement in statements {
            switch statement {
            case .work: line += 1
            case .close:
                run.open = false
                line += 1
            case .exit(let throwing):
                run.end = throwing ? .threw(line: line) : .returned(line: line)
                return true
            case .setOptional(let isNil):
                run.optionalIsSet = !isNil
                line += 1
            case .setFlag:
                run.flag = true
                line += 1
            case .branch(let condition, let then, let otherwise):
                let start = line
                line += 1
                let holds = run.evaluate(condition, values: values)
                var thenLine = line
                let thenEnd = lineCount(then)
                if holds {
                    if execute(then, line: &thenLine, values: values, run: &run) { return true }
                } else if let otherwise {
                    var elseLine = start + 1 + thenEnd + 1
                    if execute(otherwise, line: &elseLine, values: values, run: &run) { return true }
                }
                line = start + 1 + thenEnd + (otherwise.map { 1 + lineCount($0) } ?? 0) + 1
            case .guarded(let condition, let otherwise):
                let start = line
                line += 1
                if !run.evaluate(condition, values: values) {
                    var elseLine = line
                    if execute(otherwise, line: &elseLine, values: values, run: &run) { return true }
                }
                line = start + 1 + lineCount(otherwise) + 1
            }
        }
        return false
    }

    private static func lineCount(_ statements: [Statement]) -> Int {
        statements.reduce(0) { total, statement in
            switch statement {
            case .work, .close, .exit, .setOptional, .setFlag: total + 1
            case .branch(_, let then, let otherwise):
                total + 2 + lineCount(then) + (otherwise.map { 1 + lineCount($0) } ?? 0)
            case .guarded(_, let otherwise): total + 2 + lineCount(otherwise)
            }
        }
    }

    private static func run(_ body: [Statement], values: [Bool], correlated: Bool = false) -> Run {
        var run = Run()
        var line = correlated ? 6 : 4
        if !execute(body, line: &line, values: values, run: &run) { run.end = .returned(line: line) }
        return run
    }

    private static func end(of finding: Finding) -> End? {
        let message = finding.message
        for (marker, make) in [("returns at line ", End.returned(line:)), ("throws at line ", End.threw(line:))] {
            if let range = message.range(of: marker) {
                return Int(message[range.upperBound...].prefix { $0.isNumber }).map(make)
            }
        }
        return message.contains("reaches its end") ? .fellOff : nil
    }

    /// Over `seeds`: a function is reported exactly when some input leaks, and each witness, its parameters forced as
    /// labeled and the others either way, is a run that leaks at the reported exit. Returns how many were reported.
    private static func check(seeds: ClosedRange<UInt64>, correlated: Bool) -> Int {
        var reported = 0
        for seed in seeds {
            let (source, body, conditions) = Self.program(seed: seed, correlated: correlated)
            let findings = analyze(source, rules: [.leakOnExit])
            let leaks = (0..<(1 << conditions)).contains { bits in
                let run = Self.run(body, values: (0..<conditions).map { bits >> $0 & 1 == 1 }, correlated: correlated)
                return run.open
            }
            #expect(findings.isEmpty == !leaks, "seed \(seed):\n\(source)")
            for finding in findings {
                reported += 1
                var forced: [Int: Bool] = [:]
                for step in finding.witness {
                    let words = step.text.split(separator: " ")
                    guard words.count == 2 else { continue }
                    let negated = words[0].hasPrefix("!c")
                    guard words[0].hasPrefix("c") || negated, let index = Int(words[0].dropFirst(negated ? 2 : 1))
                    else { continue }
                    let value = (words[1] == "(true)") != negated
                    #expect(forced[index] ?? value == value, "seed \(seed): c\(index) both ways\n\(source)")
                    forced[index] = value
                }
                // Every other condition either way: the labels alone must decide the run.
                let free = (0..<conditions).filter { forced[$0] == nil }
                for bits in 0..<(1 << free.count) {
                    var values = [Bool](repeating: false, count: conditions)
                    for (index, value) in forced { values[index] = value }
                    for (position, index) in free.enumerated() { values[index] = bits >> position & 1 == 1 }
                    let run = Self.run(body, values: values, correlated: correlated)
                    #expect(run.open, "seed \(seed): the witness runs with the descriptor closed\n\(source)")
                    #expect(run.end == Self.end(of: finding), "seed \(seed): \(finding.message)\n\(source)")
                    #expect(Set(run.read.keys) == Set(forced.keys), "seed \(seed): labels \(forced)\n\(source)")
                }
            }
        }
        return reported
    }

    @Test(
        "Each leak's witness, its conditions forced as labeled, is a run that leaks there; each leaking function is reported"
    )
    func witnessesAreRuns() {
        #expect(Self.check(seeds: 1...1_500, correlated: false) > 500)
    }

    @Test("With correlated branches, a function is reported exactly when some input leaks, along a run that does")
    func correlatedBranches() {
        let reported = Self.check(seeds: 1...1_500, correlated: true)
        print("correlated: \(reported) reported")
        #expect(reported > 300)
    }
}
