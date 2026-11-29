# Recipes

What to run for a given goal. Every option is described in [options](options.md); the rules in [rules](rules.md).

## Look for retain cycles while you work

```sh
arcleak analyze Sources
```

Findings come as Xcode-format diagnostics, each with the retention path (who holds the closure, what it captures) as
notes. Errors are cycles that leak on every run; warnings depend on how the code is used; notes never fail a run.
`arcleak rules <id>` explains one rule and its fix.

## Fix what can be fixed mechanically

```sh
arcleak analyze Sources --fix-dry-run   # what would change
arcleak analyze Sources --fix           # rewrite the captures to [weak self]
```

Run the tests afterwards: with a weak capture, the closure no longer keeps `self` alive.

## Gate pull requests

```sh
git diff --name-only origin/main... -- '*.swift' > changed.txt
arcleak analyze . --only-from changed.txt --strict --format sarif --relative-to . > arcleak.sarif
```

The whole repository is analyzed (a cycle can cross files); only findings in the changed files are reported. Upload the
SARIF to code scanning. With swift-ci, `arcleak` is in the default `quality.analyzers`.

## Adopt the gate on a codebase with findings

```sh
arcleak analyze . --write-baseline .ci/baselines/arcleak.json   # once, committed
arcleak analyze . --baseline .ci/baselines/arcleak.json --strict
```

Only findings not in the baseline fail. To adopt one rule at a time instead, start with `--rules` naming the rules you
are ready for.

## Show diagnostics in every build

Add the build-tool plugin to a target (see [integration](integration.md)): diagnostics appear inline, and an error fails
the build. The plugin sees one target at a time; keep the repository-wide CI run as the authority.

## Follow types from other modules

```sh
arcleak analyze . --index-store            # macOS; uses the index store of the last build
arcleak analyze . --index-store-build      # builds one first when there is none
```

A closure stored by a type declared in a dependency is followed only with the index store ([index store](index-store.md)).

## In the editor

`arcleak lsp` serves diagnostics over stdio, and an "accept" quick fix that writes the suppression comment.

## Check that handles are closed

```sh
arcleak obligations Sources --strict
```

A separate pass: descriptors and paired calls released on every path out of a function, including when a `try` throws
([obligations](obligations.md)). With swift-ci, list `arcleak-obligations` under `quality.analyzers`.
