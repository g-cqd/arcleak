/// Identity of the obligation checks: arcleak's `obligations` command (formerly the fcheck tool).
public enum ToolInfo {
    /// The command as messages name it.
    public static let name = "arcleak obligations"
    /// The SARIF driver: arcleak.
    public static let driver = "arcleak"
    /// The machine name: the `tool` of reports and baselines, and the cache's directory, apart from arcleak's own.
    public static let id = "arcleak-obligations"
    public static let cacheName = id
    public static let version = "0.17.11"
    public static let informationURI = "https://github.com/g-cqd/arcleak/blob/main/docs/obligations.md"
}
