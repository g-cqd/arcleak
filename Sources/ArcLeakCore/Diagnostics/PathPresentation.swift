public import ReportSupport
internal import SourceCorpus

extension Finding: PathPresentableFinding {
    public func relativized(using presenter: PathPresenter) -> Finding {
        Finding(
            rule: rule,
            severity: severity,
            path: presenter.path(path),
            line: line,
            column: column,
            message: presenter.text(message),
            note: note.map(presenter.text),
            related: related.map {
                RelatedLocation(path: presenter.path($0.path), line: $0.line, column: $0.column)
            },
            fingerprintPath: presenter.updatedFingerprintPath(from: path, preserving: fingerprintPath)
        )
    }

    public func fingerprintAnchored(to root: String) -> Finding {
        Finding(
            rule: rule,
            severity: severity,
            path: path,
            line: line,
            column: column,
            message: message,
            note: note,
            related: related,
            fingerprintPath: RepositoryRoot.relativize(path, to: root)
        )
    }
}

extension AnalysisReport.SuppressedFinding: SuppressedFindingContainer {}

extension AnalysisReport.DegradedFile: PathPresentableDegradedFile {
    public func relativized(using presenter: PathPresenter) -> AnalysisReport.DegradedFile {
        AnalysisReport.DegradedFile(path: presenter.path(path), detail: detail)
    }
}

extension AnalysisReport: PathPresentableReport {}
