# Options

Every option of every `arcleak` command, from its `--help`. CI checks that this page and `--help` name the same options
(`swift-ci options`). For what to pass in a given situation, see [recipes](recipes.md).

## Shared options

The analyzers of the family (arcleak, deadwood, dolly, fcheck) share these groups, with the same names and meaning
([the shared contract](https://github.com/g-cqd/analyzerkit/blob/main/docs/analyzer-contract.md)).

| Input | Default | What it does |
| --- | --- | --- |
| `<paths>` | `.` | Swift files or directories to analyze. |
| `--config <file>` | `the tool's configuration file in the current directory, when present` | Configuration file. |
| `--exclude-path <pattern>` |  | Leave out the paths matching this pattern (repeatable): a substring, or a glob with *, ? or [. |
| `--include-regions <list>` |  | Regions to treat as first-class code: preview,debug,test,mock,generated,script, or all. |
| `--exclude-regions <list>` |  | Regions to keep out of scope, even under --include-regions all. |
| `--define <name>` |  | An #if condition to treat as set (repeatable; the compiler's -D). |
| `--only <file>` |  | Report only findings in this file (repeatable); the whole corpus is still analyzed. |
| `--only-from <file>` |  | Read --only paths from a file, one per line ('-' reads stdin). |

| Output | Default | What it does |
| --- | --- | --- |
| `--format <format>` | `xcode` | Output format: xcode (build-log diagnostics), json, or sarif. |
| `--relative-to <directory>` |  | Report paths relative to this directory (use `--relative-to .` in CI). |
| `--strict` |  | Fail on warnings as well as errors; notes never fail a run. |
| `--baseline <file>` |  | Baseline file: findings whose fingerprints it holds are left out. |
| `--write-baseline <file>` |  | Write the current findings as a baseline to this file, then exit 0. |
| `--report-new-since <file>` |  | The base branch's baseline file: findings outside --only that it does not hold are reported as new. |
| `--verbose` |  | Say more on stderr: every path of a note, and why a capability was or was not used. |
| `--quiet` |  | Print nothing on stderr but errors. |
| `--timings` |  | Add the time each phase took to the report and to stderr. |

| Rules | Default | What it does |
| --- | --- | --- |
| `--rules <list>` |  | Only these rules, comma-separated (see the `rules` subcommand). |

| Cache | Default | What it does |
| --- | --- | --- |
| `--cache-path <directory>` | `the tool's directory in the user cache directory` | The facts cache's root directory. |
| `--no-cache` |  | Do not read or write the facts cache. |

### Choosing among them

- **Paths.** Pass the source directories (`Sources`), or `.` for a whole repository: project files found there tell the
  tool the platforms and the test targets. Leave out more with `--exclude-path` (`--exclude-path /Generated/`).
- **Regions.** Only production code is in scope by default: previews, debug-only code, tests, mocks, generated files and
  scripts are recognized and kept out. `--include-regions test` brings tests in; `all` brings everything, and
  `--exclude-regions` takes some back.
- **`--define`.** An `#if` condition to treat as set, as the compiler's `-D`. Without it, the tool's own reading of
  `#if` applies (see its documentation); pass your build's conditions to analyze one configuration.
- **Output in CI.** `--format sarif` for code scanning, `--relative-to .` so paths do not carry the runner's checkout,
  `--strict` so warnings fail as well as errors, `--baseline` once a backlog is accepted (`--write-baseline` writes one).
  `--report-new-since` reads the base branch's baseline and marks what is new outside `--only`.
- **`--only` / `--only-from`.** Report findings only in the files a change touched while still analyzing the whole
  corpus, since a finding can depend on another file: `git diff --name-only origin/main | arcleak analyze . --only-from -`.
- **`--rules`.** Run a subset of the rules (`arcleak rules` lists them), to adopt the gate one rule at a time.
- **Cache.** Results are cached per file content in the user cache directory. `--no-cache` where the cache would not
  survive anyway (a fresh CI runner); `--cache-path` to keep it inside a directory your CI caches.
- **Stderr.** `--quiet` for errors only, `--verbose` for every path of a note and why a capability was or was not used,
  `--timings` for the time of each phase.

## Commands

## `arcleak analyze`

Analyze Swift files or directories (default: current directory).

`arcleak analyze [<options>] [<paths> ...]`

Shared groups: Input (`--config`, `--exclude-path`, `--include-regions`, `--exclude-regions`, `--define`, `--only`, `--only-from`), Output (`--format`, `--relative-to`, `--strict`, `--baseline`, `--write-baseline`, `--report-new-since`, `--verbose`, `--quiet`, `--timings`), Rules (`--rules`), Cache (`--cache-path`, `--no-cache`), Index Store (`--index-store`, `--index-store-path`, `--index-store-build`, `--identity`) ([shared options](#shared-options)).

| Index Store | Default | What it does |
| --- | --- | --- |
| `--index-store` |  | Use the compiler's index store (macOS), discovered for the project. |
| `--index-store-path <path>` |  | The index store to use; implies --index-store. |
| `--index-store-build` |  | Build the project for an index store when none is found; implies --index-store. |
| `--identity <mode>` | `syntactic` | How calls and type names are resolved: `syntactic`, only where the source proves it; `index`, from the index store, which is then required (exit 78 without one; implies --index-store). |

| Experimental | Default | What it does |
| --- | --- | --- |
| `--experimental-embeddings <kind>` |  | Use embeddings to rank findings by similarity (rank) or to adjust their confidence (confidence). (values: rank, confidence) |
| `--embedding-bundle <path>` |  | A Core ML model bundle for --experimental-embeddings. |

| Options | Default | What it does |
| --- | --- | --- |
| `--stamp <stamp>` |  | Write an empty stamp file after a successful (non-failing) run. Used by the build-tool plugin so the build system can skip re-analysis when inputs are unchanged. |
| `--fix` |  | Apply mechanical [weak self] fix-its for fixable findings, in place. |
| `--fix-dry-run` |  | Report what --fix would change without writing files. |
| `--experimental-sil-confirm` |  | Verify stored-closure captures against SILGen; positively refuted findings are dropped (single-file, SDK-imports-only; fails open). |


## `arcleak rules`

List every rule, or explain one: `rules <id>` prints its retention contract and fix.

`arcleak rules [<rule>]`

| Arguments | Default | What it does |
| --- | --- | --- |
| `<rule>` |  | Rule id to explain in full; omit to list all rules. |


## `arcleak obligations`

Obligations on every path out of a function: handles closed, files replaced durably, text not cut.

`arcleak obligations <subcommand>`


## `arcleak obligations analyze`

Check Swift files or directories (default: the current directory).

`arcleak obligations analyze [<options>] [<paths> ...]`

Shared groups: Input (`--config`, `--exclude-path`, `--include-regions`, `--exclude-regions`, `--define`, `--only`, `--only-from`), Output (`--format`, `--relative-to`, `--strict`, `--baseline`, `--write-baseline`, `--report-new-since`, `--verbose`, `--quiet`, `--timings`), Rules (`--rules`), Cache (`--cache-path`, `--no-cache`), Index Store (`--index-store`, `--index-store-path`, `--index-store-build`, `--identity`) ([shared options](#shared-options)).


## `arcleak obligations rules`

The obligation rules: id, shape, evidence level, severity, and what each checks; with an id, that rule explained.

`arcleak obligations rules [<rule>]`

| Arguments | Default | What it does |
| --- | --- | --- |
| `<rule>` |  | A rule id: explain that rule, as `arcleak obligations explain <id>` does. |


## `arcleak obligations explain`

What an obligation rule requires and how to satisfy it.

`arcleak obligations explain [<rule>]`

| Arguments | Default | What it does |
| --- | --- | --- |
| `<rule>` |  | A rule id, from `arcleak obligations rules`. |


## `arcleak lsp`

Run as a minimal LSP server over stdio (diagnostics + deliberate-suppression code actions).

`arcleak lsp`



## Choosing the arcleak-specific options

- **`--index-store`** (macOS) reads the compiler's index store, so a type declared in another module is known: a
  closure stored by a type from a dependency is then followed. It needs a build; `--index-store-build` builds when none
  is found, `--index-store-path` names one. See [index store](index-store.md).
- **`--fix` / `--fix-dry-run`** rewrite the captures arcleak can fix mechanically to `[weak self]`. Preview with
  `--fix-dry-run`, then run the tests: a weak capture changes when `self` can go away.
- **`--experimental-sil-confirm`** (macOS) compiles a file to SILGen and drops a stored-closure finding the compiler
  refutes. Slower (one compile per file with findings) and fails open: a file that does not compile alone keeps its
  findings.
- **`--experimental-embeddings rank`** orders the report by similarity; it never changes which findings appear or the
  exit code ([embeddings](embeddings.md)).
- **`--stamp`** is for the build-tool plugin: an empty file written after a passing run, so the build system can skip
  analysis when nothing changed.
- **`arcleak obligations`** is a separate pass with the same shared options ([obligations](obligations.md)).
