# Obligations

`arcleak obligations` checks that a function keeps its obligations on every path out of it, including the paths a `try`
and a `defer` take: a handle it opens is closed, a pair it begins is ended, a file it replaces is replaced durably, and
text it cuts is not cut inside a character. These checks were the fcheck tool's until arcleak 0.18.

```sh
arcleak obligations Sources                          # Xcode-format diagnostics, the breaking path as notes
arcleak obligations Sources --format sarif --strict  # for code scanning; a warning fails the run
arcleak obligations Sources --rules leak-on-exit     # one rule only
arcleak obligations rules                            # the rules, with shape, evidence and default severity
arcleak obligations explain replace-not-durable      # the obligation and the usual fix
```

The options, baselines, exit codes and reports are those of `arcleak analyze` and the other analyzers
([the shared contract](https://github.com/g-cqd/AnalyzerKit/blob/main/docs/analyzer-contract.md)). `arcleak analyze`
does not run these checks: run `arcleak obligations` beside it.

## Rules

Each finding carries the path that breaks the obligation, as the lines it passes (SARIF carries it as a code flow), and
its evidence level. `L0` means path analysis on the function's control-flow graph: exact for the paths it models,
silent about the rest.

### `leak-on-exit`

A descriptor or handle is closed, handed on or returned on every path out. Handles are the lifetimes of analyzerkit's
catalog of primitives (`open`, `socket`, `dup`, `mkstemp`, `FileDescriptor.open`, `fopen`, `popen`, `opendir`, `mmap`,
`UnsafeMutablePointer.allocate`, `beginBackgroundTask`), any function in the analyzed files that returns one, and the
functions you declare under `resources`. A pair begun on a receiver or an argument (`session.beginConfiguration()`,
`device.lockForConfiguration()`, `url.startAccessingSecurityScopedResource()`, `lock.lock()` on an `NSLock`,
`os_unfair_lock_lock(&l)`, `CVPixelBufferLockBaseAddress(b, …)`) is ended on every path out.

A method acquires only on a receiver whose type the source states (a parameter, a local, or a stored property declared
in the same file) and the catalog names: `session.beginConfiguration()` on an untyped name is not matched. A pair is
reported only in a function that ends it on some path itself; a helper that only takes a lock hands it to another
method. A semaphore's `wait()` and a group's `enter()` are reported only on one the function creates, and not when a
closure (a completion handler) or a call before the acquisition ends it. A `FileHandle` closes its descriptor when it is
deinitialized, so it is no obligation.

A leak is reported with a route to it that some run takes. The notes under the finding list its steps, and each branch
on the way is labelled with the direction taken: `(true)` or `(false)`, and for a `for` loop `(next element)` or
`(loop ends)`. A route that takes a branch against what it has already fixed is no run, and is not reported. For
example, `if c` may be taken one way to acquire and the other way to skip the release, or `p != nil` may be tested
while `p` is still the `nil` it was declared with. What a route fixes is the value of a `Bool` parameter, a `let`, or a
`var` given only `true` or `false`, and whether an optional `var` is `nil`. A name a closure or nested function uses,
that is passed `inout`, or that has a method called on it is not tracked. Such a name prunes nothing.

```swift
func size(of path: String) throws -> Int {
    let fd = open(path, O_RDONLY)
    try check(path)  // leak-on-exit: if this throws, `fd` is never closed
    var info = stat()
    fstat(fd, &info)
    close(fd)
    return Int(info.st_size)
}
```

The usual fix is a `defer { close(fd) }` right after the handle is checked.

### Extra checks

Two checks of the same kind, about durability and text rather than leaks. They run with the others and can be turned
off with `disable`.

- **`replace-not-durable`**: a `rename` over a file comes after a flush of the bytes written (`fsync`,
  `fdatasync`, `fcntl(_, F_FULLFSYNC)`, a `sync` method, any call whose name contains `flush`, or a name under `flush`), and before a flush of the
  directory. Otherwise a crash can leave the new name pointing at
  nothing, or at an empty file.
- **`cut-then-decode`**: bytes cut at a count are not decoded in a way that splits a character.
  `String(decoding: bytes.prefix(n), as: UTF8.self)` turns a split character into U+FFFD;
  `String(data:encoding: .utf8)`, `String(bytes:encoding: .utf8)` and `String(s.utf16.prefix(n))` return `nil` on a
  split character, losing the whole text. Move the cut to a character boundary before decoding.

## Configuration

The obligation checks read arcleak's file, `.arcleak.json`, or an `"arcleak"` section of the shared
`.swift-analyzers.json` ([how files are found and merged](https://github.com/g-cqd/AnalyzerKit/blob/main/docs/analyzer-contract.md#configuration)).
Their keys are under `obligations`; the shared keys (`exclude`, `includeRegions`, `excludeRegions`, `defines`) are at
the top level and apply to `arcleak analyze` too.

```json
{
  "exclude": ["/Generated/"],
  "obligations": {
    "disable": ["cut-then-decode"],
    "severity": { "leak-on-exit": "error" },
    "resources": [
      { "label": "socket", "acquire": ["makeSocket"], "release": ["destroy"] }
    ],
    "flush": ["persist"]
  }
}
```

An unknown key, a rule name no rule has, or JSON that does not parse fails the run with exit 78: a typo never quietly
turns a rule off.

| Key under `obligations` | What it does |
| --- | --- |
| `disable` | Rules to turn off. |
| `severity` | A severity (`note`, `warning`, `error`) per rule. |
| `resources` | Your own acquire and release functions, for `leak-on-exit`. |
| `flush` | Names of your own flush functions, for `replace-not-durable`. |
| `includeTests` | Deprecated: use the shared `includeRegions`. |

### Your own resources

`holds` says what the acquiring call makes held:

| `holds` | The held thing is | Released by |
| --- | --- | --- |
| `result` (default) | the value the call returns | a release call or method on it, or handing it on by passing, storing or returning it |
| `receiver` | the name the call is made on (`x.begin()` … `x.end()`); give `acquire` and `release` as method names | its release only |
| `firstArgument` | the first argument (`lock(x, …)` … `unlock(x, …)`) | its release only |

`negativeIsInvalid: true` says a negative result means the acquisition failed, so a path that checked for it holds
nothing. A pair is followed only when its opening call is a statement of its own: code that checks the result handles a
failure the rule cannot tie to the release. A receiver reached through another value (`camera.session`) is not followed.

## Suppression

```swift
// @arcleak:accept leak-on-exit -- the caller closes it   (this line and the next)
// @arcleak:accept:this
// @arcleak:accept:next
// @arcleak:disable leak-on-exit
// @arcleak:enable
```

`@al:` is the short form. `@fc:` and `@fcheck:`, from when these checks were fcheck, are still read. A directive that
names only rules these checks do not know suppresses nothing.

## Limits

- A function whose every `rename` is returned to its caller (`return rename(old, new)`, a system-call shim) leaves the
  flushes to that caller, and is not checked.
- A slice that ends at a delimiter the function searched for (`slice[..<index]`, `index` from `firstIndex(of: 0)`) ends
  on an ASCII byte, and is not a cut, whatever bounded the bytes it was sliced from.
- A bare call of a stored property or a local (`open(url, fields)` on a closure property named `open`) is not the
  system call of that name, and a bare call in a type matches only a free function or that type's own method.

The checks are syntactic and have no types.

- A handle is recognised by the name of the call that acquires it. A project's own acquirer is found when a function in
  the analyzed files returns what it acquired, or when it is declared under `resources`.
- Handing a handle to any call that is not a plain system call on it counts as handing it on: silence is favoured over
  noise.
- A value that went through another call before it was decoded is not followed.
- Closures and nested functions are not entered as part of the function that contains them.
- `try?` results are followed only through `if let` and `guard let`.

## Moving from fcheck

| fcheck | arcleak |
| --- | --- |
| `fcheck analyze Sources` | `arcleak obligations Sources` |
| `fcheck rules`, `fcheck explain <rule>` | `arcleak obligations rules`, `arcleak obligations explain <rule>` |
| `.fcheck.json` | the same keys under `obligations` in `.arcleak.json` |
| an `"fcheck"` section of `.swift-analyzers.json` | under `obligations` in its `"arcleak"` section |
| `@fc:accept …` | read as before; `@arcleak:accept …` is the new spelling |
| reports' `tool: "fcheck"`, SARIF `fcheck/v1` fingerprints | `tool: "arcleak-obligations"`, `arcleak-obligations/v1` |

Baselines written by fcheck keep working: the fingerprints are the same. Code scanning sees the findings as new once,
because the SARIF fingerprint key changed.
