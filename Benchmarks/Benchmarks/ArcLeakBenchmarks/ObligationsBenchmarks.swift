import ObligationCore

/// `functions` functions that open a descriptor, test each of `flags` parameters twice, and close it unless an early
/// return leaks it: `leak-on-exit`'s worst case for the route search over correlated branches, which explores every
/// combination of the flags it has fixed until its bound.
func correlatedFlagsSource(functions: Int, flags: Int) -> [UInt8] {
    let parameters = (0..<flags).map { "c\($0): Bool" }.joined(separator: ", ")
    var source = "import Darwin\n"
    for function in 0..<functions {
        source +=
            "func f\(function)(\(parameters)) throws -> Int {\n    var n = 0\n    let fd = open(\"p\", O_RDONLY)\n"
        for flag in 0..<flags { source += "    if c\(flag) { n += \(flag) }\n" }
        for flag in 0..<flags { source += "    if c\(flag) { n -= 1 }\n" }
        source += "    if n > 3 { return n }\n    close(fd)\n    return 0\n}\n"
    }
    return Array(source.utf8)
}

/// `functions` functions that open a descriptor when `c` holds and close it unless `c` does not, past `flags`
/// parameters tested twice: no run leaks, and only the full route search over the flags' combinations shows it.
func correlatedNoRunSource(functions: Int, flags: Int) -> [UInt8] {
    let parameters = (["c: Bool"] + (0..<flags).map { "c\($0): Bool" }).joined(separator: ", ")
    var source = "import Darwin\n"
    for function in 0..<functions {
        source += "func g\(function)(\(parameters)) throws -> Int {\n    var n = 0\n    var fd: Int32 = -1\n"
        source += "    if c { fd = open(\"p\", O_RDONLY) }\n"
        for flag in 0..<flags { source += "    if c\(flag) { n += \(flag) }\n" }
        for flag in 0..<flags { source += "    if c\(flag) { n -= 1 }\n" }
        source += "    if !c { return n }\n    close(fd)\n    return 0\n}\n"
    }
    return Array(source.utf8)
}

/// How many findings `arcleak obligations` reports in one file.
func obligationFindings(_ bytes: [UInt8]) -> Int {
    Analyzer().analyze(bytes: bytes, path: "F.swift", acquirers: []).findings.count
}
