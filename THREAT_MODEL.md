# Threat model

arcleak reads a Swift checkout, optionally with the compiler's index store, and reports retain cycles and leaks. It runs
in CI on pull requests and on developers' machines. Everything a pull request can change is untrusted: the sources,
`.arcleak.json`, suppression comments, baselines, and any file a link in the checkout leads to. The runner, its
environment, the toolchain and arcleak's own binary are trusted. `libIndexStore`, which arcleak loads into its own
process, is trusted only once it passes an ownership check.

## Inputs

| Input | Source | Trust | Limit | Tests |
|---|---|---|---|---|
| Swift sources of the checkout | pull request | untrusted | per file by AnalyzerKit's `BoundedFileReader`; per run by `JobLimits` (`ANALYZER_MAX_FILES`, `ANALYZER_MAX_BYTES`, `ANALYZER_TIME_LIMIT`) once arcleak's AnalyzerKit pin reaches 7fb5d5b; deep files are analysed or listed as degraded | `a deep file is analysed or listed as degraded, and the corpus still reports` |
| Command-line paths and options | CI | untrusted | unknown options, missing paths and an input with no Swift file are usage errors (64) | `usage errors are 64: an unknown option, a missing path, no Swift file` |
| `.arcleak.json`, baselines and rule selection | pull request | untrusted | an unreadable or invalid configuration or baseline is 78; unknown keys name the file and key; unknown regions and rules fail rather than silently narrowing | `an unreadable or invalid configuration or baseline is 78`, `an unknown key fails with 78 and names the file and the key`, `an unknown region name fails the config, not silently`, `rules chooses the rules that run, and an unknown one is a usage error` |
| Suppression directives | pull request | untrusted | duplicates and unknown rules in directives are reported; swift-ci's coverage-drift report lists those a change adds or removes | `directives retain their cache shape reasons duplicates and unknown rule behavior` |
| The index store | build output | partly trusted | a path that is not an index store is refused and nothing is created in it | `a path that is not an index store is refused, and nothing is created in it` |
| `libIndexStore` loaded into the process | toolchain | trusted after a check | loaded only when its owner and permissions pass, links resolved, its directory too | `tool trust resolves links and rejects a writable immediate parent`, `explicit untrusted library is rejected before opening the store` |
| The runner environment and toolchain | CI image | trusted | — | |

## Trust boundaries

- **Checkout → arcleak.** Reads are bounded per file and per run, and deep trees are listed rather than walked.
- **Index store → arcleak.** The store is data, refused when it is not one; the library that reads it is code, loaded
  only after its ownership and permissions pass.
- **Configuration → analysis.** Unknown or invalid configuration fails the run; what a change suppresses is reported.

## Residual risks

- Until arcleak's AnalyzerKit pin moves to 7fb5d5b, the whole-job limits and link-escape filtering are not in its
  release; per-file caps are.
