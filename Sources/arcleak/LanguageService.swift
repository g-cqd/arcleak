import AemiJSON
import AemiLSP
import ArcLeakCore
import ProjectModel
import Synchronization

/// arcleak as a language server (`arcleak lsp`): each open document is analysed alone (a corpus of one, so two types in it
/// can still close a cycle), its findings published as diagnostics, and a finding under the cursor offers to accept it with
/// an `@al:accept` comment. AemiLSP does the protocol: lifecycle, position encodings, incremental changes, cancellation, and
/// analysis once per pause in typing rather than once per keystroke.
final class ArcLeakLanguageService: LanguageService {
    private let analyzer = Analyzer()
    /// Each open document's findings, with the text they are of: a client need not number its versions.
    private let findings = Mutex<[DocumentURI: (text: [UInt8], findings: [Finding])]>([:])

    var capabilities: [String: JSONValue] { ["codeActionProvider": true] }

    static func server() -> LanguageServer {
        LanguageServer(name: ToolInfo.name, version: ToolInfo.version, service: ArcLeakLanguageService())
    }

    func documentChanged(_ document: TextDocument, client: LanguageClient) async {
        let found = analyze(document)
        let diagnostics = found.compactMap { diagnostic(for: $0, in: document) }
        await client.publishDiagnostics(diagnostics, for: document.uri, version: document.version)
    }

    func documentClosed(_ uri: DocumentURI, client: LanguageClient) async {
        _ = findings.withLock { $0.removeValue(forKey: uri) }
        await client.publishDiagnostics([], for: uri)
    }

    func respond(to request: LanguageRequest, client: LanguageClient) async throws(LanguageServerError) -> JSONValue {
        guard request.method == "textDocument/codeAction" else { throw .methodNotFound(request.method) }
        let document = try request.document()
        let selection = try request.decode(CodeActionParams.self).range
        guard selection.start <= selection.end, selection.start.line >= 0, selection.start.character >= 0 else {
            return []
        }
        let actions = analyze(document).compactMap { finding -> CodeAction? in
            guard let position = document.position(line: finding.line, utf8Column: finding.column),
                selection.contains(position)
            else { return nil }
            // After a byte-order mark on the first line: the comment goes at the start of the text.
            let bom = finding.line == 1 && document.bytes.starts(with: [0xEF, 0xBB, 0xBF])
            let start = document.position(line: finding.line, utf8Column: bom ? 4 : 1) ?? position
            let insertion = TextEdit(
                range: Range(at: start),
                newText: "// @al:accept -- reviewed: \(finding.rule.rawValue)\n"
            )
            return CodeAction(
                title: "Suppress with @al:accept",
                diagnostics: [],
                edit: WorkspaceEdit(changes: [document.uri: [insertion]])
            )
        }
        do {
            return try LanguageClient.jsonValue(actions)
        } catch {
            throw .failed("the code actions could not be written: \(error)")
        }
    }

    /// The findings of `document`, from the last analysis when it is of this text.
    private func analyze(_ document: TextDocument) -> [Finding] {
        findings.withLock { cache in
            if let known = cache[document.uri], known.text == document.bytes {
                return known.findings
            }
            let path = document.uri.filePath ?? document.uri.rawValue
            let found = analyzer.analyze(source: document.text, path: path).findings
            cache[document.uri] = (document.bytes, found)
            return found
        }
    }

    private func diagnostic(for finding: Finding, in document: TextDocument) -> Diagnostic? {
        guard let position = document.position(line: finding.line, utf8Column: finding.column) else { return nil }
        return Diagnostic(
            range: Range(at: position),
            severity: finding.severity == .error ? .error : finding.severity == .warning ? .warning : .information,
            code: finding.rule.rawValue,
            source: ToolInfo.name,
            message: finding.note.map { "\(finding.message) — \($0)" } ?? finding.message
        )
    }
}
