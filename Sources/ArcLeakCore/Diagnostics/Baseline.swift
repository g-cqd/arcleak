public import ReportSupport

public typealias Baseline = FindingBaseline<Finding>

extension Finding: Fingerprinted {}

extension FindingBaseline where Finding == ArcLeakCore.Finding {
    public static func load(path: String) throws(ArcLeakError) -> Self {
        try load(path: path, as: ArcLeakError.self)
    }

    public func write(path: String) throws(ArcLeakError) {
        try write(path: path, tool: ToolInfo.name, as: ArcLeakError.self)
    }
}

extension Finding {
    /// Stable identity for baselines and SARIF `partialFingerprints`.
    public var fingerprint: String {
        Fingerprint.make(
            rule: rule.rawValue,
            path: fingerprintPath ?? path,
            line: line,
            column: column,
            message: message
        )
    }
}
