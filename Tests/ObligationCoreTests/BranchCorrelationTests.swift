import ObligationCore
import Testing

/// What the leak's route may assume about the names its conditions test, case by case: each of these leaks on some run,
/// and a correlation that assumed too much would drop it. ``LeakWitnessDifferentialTests`` checks the rest against an
/// interpreter.
@Suite struct BranchCorrelationTests {
    private static func leaks(_ body: String, parameters: String = "") -> [Int] {
        let source = "func f(\(parameters)) throws {\n" + body + "\n}"
        return analyze(source, rules: [.leakOnExit]).map(\.line)
    }

    @Test func `a branch taken one way to acquire and the other way past the release is no run`() {
        let body = """
                var fd: Int32 = -1
                if c { fd = open("p", O_RDONLY) }
                if !c { return }
                close(fd)
            """
        #expect(Self.leaks(body, parameters: "c: Bool").isEmpty)
    }

    @Test func `an optional set on one path and tested on another is no run`() {
        let body = """
                var p: Int? = nil
                let fd = open("p", O_RDONLY)
                if p != nil { return }
                p = 1
                close(fd)
            """
        #expect(Self.leaks(body).isEmpty)
    }

    @Test func `a later iteration of a loop leaks with what the first one set`() {
        let body = """
                var p: Int? = nil
                for _ in xs {
                    let fd = open("p", O_RDONLY)
                    if p != nil { return }
                    close(fd)
                    p = 1
                }
            """
        #expect(Self.leaks(body, parameters: "xs: [Int]") == [4])
    }

    @Test func `the false edge of a condition list decides none of its parts`() {
        let body = """
                let fd = open("p", O_RDONLY)
                if c, d {
                    close(fd)
                    return
                }
                if c { return }
                close(fd)
            """
        #expect(Self.leaks(body, parameters: "c: Bool, d: Bool") == [2])
    }

    @Test func `a name bound again over the one tested is not the one tested`() {
        let body = """
                var p: Int? = nil
                let fd = open("p", O_RDONLY)
                if let p = other {
                    if p != nil { return }
                }
                close(fd)
            """
        #expect(Self.leaks(body, parameters: "other: Int?") == [3])
    }

    @Test(arguments: [
        "b.toggle()",
        "let set = { b = true }\n    set()",
        "flip(&b)",
        "func set() { b = true }\n    set()",
        "(b, n) = (true, 1)",
        "b = !b",
    ])
    func `a flag changed other than by a literal is unknown`(change: String) {
        let body = """
                var b = false
                var n = 0
                let fd = open("p", O_RDONLY)
                \(change)
                if b { return }
                close(fd)
            """
        let acquisition = 2 + body.split(separator: "\n").firstIndex { $0.contains("open(") }!
        #expect(Self.leaks(body) == [acquisition], "\(change)")
    }
}
