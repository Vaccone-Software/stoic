# 13 · Build enforcement

A convention nobody checks is a suggestion. Stoic's rules (bound every wait,
no escape hatch without a reason, no blocking in async code) live in
AGENTS.md and in review comments, and they erode at the speed of a deadline.
This contract moves them into the build: the patterns Stoic exists to replace
fail the build, with a message that names the replacement.

It works in three layers, because no single mechanism can do the whole job.
The order is the order of DESIGN.md principle 8: the compiler first, the
build plugin second, the docs third.

## The three layers

**(a) Stoic builds itself with warnings as errors.** Every Stoic target
carries `.treatAllWarnings(as: .error)`, strict memory safety and the
upcoming-feature flags (`Package.swift`, `strict`). A library that asks apps
to be strict cannot ship code that is not. This binds Stoic's own sources
only: SwiftPM strips warning-control settings from a package built as a
dependency (SE-0480), so a library _cannot_ force them on the app that uses
it. That is the right default for a dependency, and the reason layers (b) and
(c) exist.

**(b) The app turns the compiler up on its own targets.** Swift 6 language
mode makes data races errors; warnings-as-errors makes everything else the
compiler knows into one. This is the cheapest layer and catches the most. It
is the app's manifest that must say so:

```swift
.target(
    name: "App",
    dependencies: [.product(name: "Stoic", package: "stoic")],
    swiftSettings: [
        .swiftLanguageMode(.v6),
        .treatAllWarnings(as: .error),
        .strictMemorySafety(),
        .enableUpcomingFeature("ExistentialAny"),
        .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    ]
)
```

In an Xcode project the same settings are `SWIFT_VERSION = 6` and
`SWIFT_TREAT_WARNINGS_AS_ERRORS = YES`. (For one noisy warning group,
SE-0443's `-Wwarning <group>` keeps it a warning while everything else
errors.)

**(c) The lint plugin catches what the compiler cannot see.** The compiler
accepts `semaphore.wait()` in a wrapper type, `Task.detached`, an
`AsyncStream` with its default unbounded buffer, `try?` on a statement,
`@unchecked Sendable` with no stated reason. They are legal, and the
robustness bugs Stoic exists to prevent. `StoicLint` is a build-tool plugin
that parses the target's sources and fails the build on them.

Where the layers overlap, the compiler's diagnostic wins and the lint stays
quiet only by being syntactic: on a `DispatchSemaphore` the compiler already
rejects `wait()` in async code ("unavailable from asynchronous contexts"),
and the lint rule fires too, because it also covers wrappers the compiler
cannot judge. Two errors for one line is acceptable; a silent miss is not.

## Origin

- **SwiftLint's plugin model.** A build-tool plugin runs a host tool over a
  target's sources and turns its output into build issues, with a baseline for
  adoption. Stoic's differs in scope (rules about robustness, not style, all
  errors, none warnings) and in carrying its own parser, so it needs no
  installed binary.
- **SE-0443, SE-0480 and the warning-control family.** Warning groups and
  `-Werror <group>` (SE-0443), and SwiftPM settings built on them (SE-0480),
  are layer (b). SE-0522 is named in the brief for this work and its text was
  not re-read for this document; nothing here depends on it.
- **Rust's clippy.** Lints that name the replacement ("use `x.is_empty()`")
  and a `#[allow(clippy::x)]` that sits beside the code, rather than a global
  switch. `// stoic:allow(rule): reason` is that, with the reason mandatory.
- **Ratchets.** Record today's violations, fail on any new one, let the count
  fall and never rise (the technique from large-codebase lint migrations, and
  from `cargo clippy` baselines in CI). A rule that cannot be adopted gradually
  is not adopted.

## API

### Enabling it

Consumers opt in with the `Lint` trait, which is what makes swift-syntax a
dependency at all (see [Packaging](#packaging-and-the-lint-trait)):

```swift
// Package.swift of the app
let package = Package(
    name: "App",
    dependencies: [
        .package(url: "https://github.com/Vaccone-Software/stoic", from: "0.1.0", traits: ["Lint"]),
    ],
    targets: [
        .target(
            name: "App",
            dependencies: [.product(name: "Stoic", package: "stoic")],
            swiftSettings: [.swiftLanguageMode(.v6), .treatAllWarnings(as: .error)],
            plugins: [.plugin(name: "StoicLint", package: "stoic")]
        ),
    ]
)
```

In an Xcode project, add the Stoic package with the `Lint` trait, then add
`StoicLint` to the target's "Run Build Tool Plug-ins" phase. (The Xcode entry
point shares the SwiftPM command and is compiled only under
`canImport(XcodeProjectPlugin)`; it has not been exercised against a real
project yet.)

### The tool

```
stoic-lint [--baseline <file>] [--output <stamp>] <path>…
stoic-lint --write-baseline <file> <path>…
swift run --traits Lint stoic-lint Sources        # in a checkout of Stoic
```

Each `<path>` is a Swift file or a directory searched for `*.swift` (hidden
directories are skipped). Exit status: `0` clean, `1` findings that fail the
build, `2` the tool could not run (bad arguments, unreadable file, the
trait-off stub).

### Diagnostics

The format Xcode and SwiftPM both parse out of tool output:

```
/abs/path/File.swift:12:5: error: [stoic.blocking-in-async] `wait()` parks a thread of the cooperative pool inside async code; …
/abs/path/File.swift:12:5: note: use `AsyncSemaphore` / `AsyncMutex`, or `await` the work directly
stoic-lint: 1 error(s) in 1 file(s)
```

Line is one-based, column is one-based in UTF-8 bytes (what Xcode counts).
The `note:` carries the replacement in words. A baselined finding is the same
line with `warning:` and no note.

### Suppression

```swift
// stoic:allow(unchecked-sendable): every access to `value` goes through `lock`
final class Box: @unchecked Sendable { … }

let handle = try! open() // stoic:allow(force-try): created by the build step above
```

The comment goes on the offending line, or alone on the line above it. For a
declaration or statement that spans lines, the comment above its first line
covers the whole of it. `stoic:allow(a, b): reason` names several rules; both
`force-try` and `stoic.force-try` are accepted.

### Baseline

A baseline file lists accepted findings. If `.stoic-lint-baseline.json`
exists at the package root (or the Xcode project's folder), the plugin passes
it as `--baseline` and declares it an input.

```
stoic-lint --write-baseline .stoic-lint-baseline.json Sources
```

```json
{
  "entries": [
    {
      "file": "Sources/App/Legacy.swift",
      "hash": "9ca4c22665d8892f",
      "rule": "stoic.discarded-try"
    }
  ],
  "suppressions": [
    {
      "file": "Sources/App/Box.swift",
      "hash": "1b0c6a3d2f8e4a77",
      "rule": "stoic.unchecked-sendable"
    }
  ],
  "version": 1
}
```

`suppressions` lists the findings a `stoic:allow` comment suppressed: the
escapes. See [The escape budget](#the-escape-budget).

## Semantics

**Syntactic, on purpose.** The linter parses; it does not type-check. It sees
`semaphore.wait()` and `Task.detached`, not that `semaphore` is a
`DispatchSemaphore`. So rules match the shape a pattern takes in practice and
prefer a missed finding to a false one: a finding is a build error, and an
error the author cannot trust trains people to suppress without reading. A
false positive is a bug in the rule; a false negative is a known limit,
written in the rule's row below.

**Every rule is an error.** There is no warning severity for a rule. The one
`warning:` is a finding the baseline accepted, which is "an error we agreed
to postpone", and it is reported so the debt stays visible.

**Rule identifiers are API.** Every baseline and every `stoic:allow` comment in
an app names them, so a rule is never renamed, only retired.

**Suppression needs a reason.** A `stoic:allow` comment without a reason
(`// stoic:allow(force-try)`, or an empty one after the colon) suppresses
nothing and is itself a finding, `stoic.allow-without-reason`, which is not
suppressible. So the original finding and the missing reason both show until
a reason is written. A comment on the line above covers the next line only if
it stands alone on its line; a trailing comment after code speaks for its own
line, so it cannot silently excuse whatever happens to follow. Only a comment
that _starts_ with the marker counts, so documentation that mentions the
syntax is left alone, and a string literal containing it is not a comment.

**What "inside async code" means.** For `blocking-in-async` a body is async
when it is an `async` function, initializer or accessor; a method or computed
property of an `actor` (a blocked synchronous actor method blocks the actor's
executor; `nonisolated` and `static` members are exempt); a closure marked
`async`; or a closure passed to something that runs it as a task (`Task`,
`Task.detached`, `group.addTask`, `withTaskGroup` and its siblings,
`MainActor.run`, and Stoic's `withTimeout`, `withDeadline`, `retry`, `recur`,
`withScope`, `withTaskScope`, `race`, `hedge`, `mapConcurrent`,
`withContext`, `withPermit`). Any other closure is synchronous, even inside
an async function. That misses `items.map { sleep(1) }` in an async function,
and it is deliberate: `DispatchQueue.global().async { semaphore.wait() }`
blocks a Dispatch thread, not the cooperative pool, and is the sanctioned way
to bridge blocking code. The rule must not call the bridge a bug.

**What "discarded" means.** `discarded-try` flags `try?` as a statement
(`try? save()`, `try? await sync()`) and `_ = try? f()`. It does not flag a
used result (`let x = try? f()`, `return try? f()`, `if let x = try? f()`,
`try? f() ?? d`). A lone `try? f()` that is a body's value is also not
flagged: a closure, a function with a non-`Void` return, a getter, or an
`if`/`switch` expression in value position. The exception to the exception is
a `Task { try? await f() }` that is itself a statement, because nobody can
read that task's result.

**Test code.** A file whose path contains `/Tests/` or whose name ends in
`Tests.swift` is test code, and five rules skip it: `force-try` (a crash in a
test is a failing test), `discarded-try` and `swallowed-error` (tests discard
the errors of work they have just torn down), `swallowed-cancellation` (a
test catches cancellation to assert that it happened) and `bare-task-sleep`
(a test of real-time behaviour has to wait for real time). Every other rule
applies to tests too. (A project that lives under a directory named `Tests`
is not linted by those five at all; keep sources out of it.)

**What "swallowed" means.** `swallowed-error` flags a catch-all (`catch`,
`catch let error`, `catch _`) whose body is empty or only calls `print`,
`debugPrint`, `dump` or `NSLog`. A clause that names its error
(`catch CocoaError.fileNoSuchFile {}`) is handling it, and is not flagged.
Two catch-alls are not swallowing: one whose `do` only sleeps (a sleep throws
nothing but cancellation, so that is `swallowed-cancellation`'s business), and
one nested inside another `catch` that goes on to `throw` (a secondary failure
while the original error propagates). `swallowed-cancellation` flags a clause
that names `CancellationError`, or a catch-all over a `do` that only sleeps,
when the clause neither leaves (`throw`, `return`, `break`, `fatalError`) nor
ends its function, closure or accessor body by falling off the end of it:
the `do` is the body's last statement, or last in an `if`, `switch`, `do` or
`catch` that is itself last, outwards. A loop in between is not the end,
because its next turn runs.

**What a hand-written loop looks like.** The loop rules look inside a
`for`, `while` or `repeat` body, not inside closures, functions or inner
loops it contains (each inner loop is judged on its own). A loop _backs off_
when a `do` in its body has a `catch` that calls something named `sleep` or
`usleep`; it _leaves on success_ when that `do`'s body `return`s or `break`s
(an unlabeled `break` inside a `switch` ends the `switch`, not the loop).
`hand-rolled-retry` is a loop that backs off and leaves on success, whatever
its condition: `while true { do { return try await f() } catch { … sleep } }`
is a retry. `keep-alive-loop` is `while true`, `repeat { } while true`, or a
loop whose condition asks `isCancelled`, that backs off and does not leave on
success. A loop that sleeps every turn outside a `catch` is pacing, and
neither rule's business. `unbounded-task-group` flags `addTask` directly in
the body of a `for … in` over something other than a numeric range
(`0..<n`, `a...b`, `stride`, the bounded-workers pattern) whose body does not
wait on `group.next()` (the sliding-window pattern); `for await` is left
alone.

**Build integration.** The plugin creates one `.buildCommand` per target over
its Swift sources. The inputs are the sources (and the baseline); the one
declared output is a stamp file `<Target>.stoic-lint-stamp` in the plugin work
directory, which the tool writes **only when the run passes**. The build
system reruns the command when an input changes, and a failing run leaves no
stamp, so it reruns on every build until the findings are fixed; a failure
cannot go quiet by being cached. The command ordering relative to compilation
is the build system's: in the end-to-end run below both the compiler's and the
linter's errors appear in one build.

**Baseline identity.** An entry is `(file path relative to the baseline's
directory, rule, FNV-1a hash of the trimmed offending line)`. No line numbers:
adding a function above a baselined line moves it without changing its
identity, so the baseline does not churn on unrelated commits. Changing the
offending line itself makes it a new finding, which is the right moment to
look at it again. Identical lines are separate entries and each accepts one
finding: a copy-pasted third occurrence is new.

**The count may only fall.** Findings in the baseline are warnings; findings
not in it are errors. Fix one and its entry no longer matches: the build
passes and warns that the baseline has stale entries
(`[stoic.baseline]`, attached to the baseline file). Regenerate with
`--write-baseline` and the ratchet turns down. Nothing turns it up except
doing that regeneration on purpose, in a diff a reviewer sees. Entries for
files outside a run (another target's) are not reported as stale. The hash is
FNV-1a, not Swift's `Hasher`, which is seeded per process and would make a
baseline unreadable tomorrow.

### The escape budget

A `stoic:allow` comment with a reason is the
cheapest way past any rule, and an agent that has learned a rule's message
learns that first. A reason requirement alone does not stop it: a
reason-shaped sentence costs nothing to write. So escapes are counted. Every
run reports how many findings were suppressed (`stoic-lint: 0 error(s), 14
suppressed in 202 file(s)`), and `--write-baseline` records each suppressed
finding under `suppressions`, identified exactly as entries are. With a
baseline that has the list, a suppression it does not record is
`stoic.unrecorded-suppression`, an error at the finding it suppresses. An
escape therefore cannot appear without a change to the baseline, in a diff a
reviewer sees; moving one is a new escape and a stale one, since the budget
is per escape, not a number. A recorded suppression that no longer occurs
is stale and warned about, so the count only falls. The error is decided
after every file is read, so no comment can suppress it. A baseline written
before suppressions were recorded has no list, and no budget is enforced
until it is regenerated; a project that wants the budget and has no
findings to baseline commits one anyway. Stoic holds itself to it: its
self-lint runs against `.stoic-lint-baseline.json` at the repository root.

A finding's identity hashes its line with the line's newline, as baselines
always have; the last line of a file without one is given one, so appending
a line after it does not make a baselined finding new.

## Rules

All rules are errors. Fixes are advice in words, never an automatic rewrite:
the right replacement depends on code the linter does not read.

| Id                           | Flags                                                                                                                                                                                         | Why                                                                                                                                                   | Instead                                                                                                    |
| ---------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `stoic.blocking-in-async`    | In async code (above): `x.wait()` / `wait(timeout:)` on a semaphore- or group-looking receiver, `sleep(n)`, `usleep(n)` (also `Darwin.`/`Glibc.`-qualified), `Thread.sleep`, `queue.sync { }`, and Stoic's own `runBlocking(timeout:…)`, `pollUntil(timeout:…)`, `x.acquireBlocking(…)` (design/35) | Parks a cooperative-pool thread; the pool is about one thread per core, so it starves or deadlocks under load. Not cancellable, not on the test clock | `AsyncSemaphore` / `AsyncMutex`; `try await Ambient.sleep(for:)`; make the work `async` and `await` it     |
| `stoic.unchecked-sendable`   | `@unchecked Sendable` in any conformance, including extensions                                                                                                                                | Switches the data-race check off by assertion                                                                                                         | A real `Sendable` type, an actor, `Mutex`-guarded state; or justify with `stoic:allow`                     |
| `stoic.nonisolated-unsafe`   | `nonisolated(unsafe)` on any declaration                                                                                                                                                      | Exempts the declaration from data-race checking                                                                                                       | `Mutex` or an actor; or justify with `stoic:allow`                                                         |
| `stoic.unbounded-stream`     | `AsyncStream` / `AsyncThrowingStream` created with `init` or `makeStream` without `bufferingPolicy:`, or with `.unbounded`. `unfolding:` streams are exempt (pull-based)                      | The default buffer is unbounded: a fast producer grows memory until the app is killed (principle 2)                                                   | `Channel(capacity:overflow:)`, or `bufferingPolicy: .bufferingNewest(n)`                                   |
| `stoic.discarded-try`        | `try?` whose result is discarded: a statement, or `_ = try? …`                                                                                                                                | The error, its cause and what the code was doing vanish; nothing records that it failed                                                               | Handle the error, or let it propagate through `withContext("what I was doing") { … }`                      |
| `stoic.force-try`            | `try!` outside test code. Exempt: `Regex("literal")` and `NSRegularExpression(pattern: "literal")` (a constant pattern fails every time or never)                                             | A crash with no message and no context is the failure handler                                                                                         | Propagate with `try`, or handle; if it cannot fail, `stoic:allow(force-try): why`                          |
| `stoic.task-detached`        | `Task.detached` (also `Task<A, B>.detached`)                                                                                                                                                  | Loses task-locals: the ambient context, deadlines, cancellation causes. It runs on the wall clock with no bound                                       | `Task {}`, or a structured child (`withTaskGroup`, `withTaskScope`)                                        |
| `stoic.sleep-for-timeout`    | Any `.asyncAfter(` call                                                                                                                                                                       | A timer no scope owns, no deadline bounds, and a test clock cannot advance                                                                            | `withTimeout` to bound work; `Ambient.sleep(for:)` inside a task the caller owns. Justification is allowed |
| `stoic.preconcurrency`       | `@preconcurrency` on an import, a conformance or a declaration                                                                                                                                | Downgrades the Sendable and isolation errors the compiler would report there to warnings, or nothing                                                  | Fix the isolation or Sendable gap; or justify with `stoic:allow`                                           |
| `stoic.swallowed-cancellation` | A `catch` matching `CancellationError` (or a catch-all over a `do` that only sleeps) that neither leaves nor ends its body (above). Not in test code                                        | The work carries on after its owner asked it to stop, and nothing above learns it was cancelled: loops spin, scopes wait                             | Let it propagate; to stop quietly, `return`                                                                |
| `stoic.swallowed-error`      | A catch-all whose body is empty or only prints (above). Not in test code                                                                                                                      | `try?` written longhand: the failure, its cause and what the code was doing vanish; print output goes nowhere in a shipped app                       | Handle it, or `withContext("what I was doing") { … }`; or justify with `stoic:allow`                       |
| `stoic.bare-task-sleep`      | `Task.sleep(…)` without a `clock:` argument, outside test code                                                                                                                               | Waits on the wall clock, ignoring the ambient one: a test cannot advance it, so a thirty-second backoff takes thirty seconds (principle 6)          | `try await Ambient.sleep(for:)`, or the injected clock's `sleep`                                           |
| `stoic.key-inside-retry`     | `IdempotencyKey.random(…)` anywhere inside a closure passed to `retry(…)`                                                                                                                     | A new key per attempt is no key: an attempt whose response was lost is performed again by the next, the double charge the key exists to prevent  | `attempt.idempotencyKey`, or draw the key before `retry`                                                   |
| `stoic.hand-rolled-retry`    | A loop that backs off in a `catch` and leaves on success (above)                                                                                                                              | Retries every error (defects included), ignores the deadline and any budget, sleeps on the wall clock, reports nothing                               | `retry(.exponential(base:).attempts(n))`                                                                   |
| `stoic.keep-alive-loop`      | `while true` / `repeat … while true` / a loop on `isCancelled` that backs off in a `catch` and does not leave on success (above)                                                              | Restarts forever however often it fails, never gives up loudly, and cannot see a hang                                                                | A `Supervisor` child (restart policy, intensity, heartbeat), or `recur` for periodic work                  |
| `stoic.unbounded-task-group` | `group.addTask` / `addTaskUnlessCancelled` directly in a `for … in` over a collection (above)                                                                                                 | One child per element: a thousand inputs are a thousand concurrent requests, sockets and buffers (principle 2)                                        | `mapConcurrent(_:limit:)`, or wait on `group.next()` past a limit; or justify with `stoic:allow`           |
| `stoic.unsafe-continuation`  | `withUnsafeContinuation` / `withUnsafeThrowingContinuation`                                                                                                                                   | A double resume is undefined behaviour instead of a trap; a leaked one hangs its task with no message                                                | `withCheckedContinuation` / `withCheckedThrowingContinuation`; or justify with `stoic:allow`               |
| `stoic.wall-clock-read`      | `Date()`, `NSDate()`, `Date.init()`, `Date.now`, `Calendar.current`, `TimeZone.current` and their `autoupdatingCurrent` twins (also `Foundation.`-qualified). Not in `Sources/StoicTime/Foundation`, the one place Stoic reads the system's zone. Test code is not exempt. Syntactic: `let d: Date = .now` is not seen | A hidden input: a test cannot control the device's clock or zone, so the code does something different on every run and machine; and it answers "when" or "which day" without saying which question or which place (design/26) | `Moment.now` (the ambient wall clock), `PlainDate.today(in:)`, `TimeZoneID.device`; or justify with `stoic:allow` |
| `stoic.unverified-claim`     | A call `.unverified()` with no arguments, outside test code. Syntactic: a method reference (`let f = claim.unverified`) is not seen | A claim used as a fact without a verifier: the bug provenance exists to make visible (design/28) | A verifier, which reads the claim through its `Minter`; or `stoic:allow(unverified-claim): why this claim may be taken as it is` |
| `stoic.evidence-mint-access` | In a type or extension whose inheritance clause names `Evidence`, `PrincipalEvidence` or `ContentEvidence`: a nested `struct`/`class`/`actor` `Mint` with no initialiser, or with one that is not `private`/`fileprivate`; an `enum Mint` with a case; `typealias Mint =` anything. Syntactic: a conformance added in another extension, or a `Mint` declared outside the type, is not seen | A `Mint` anyone can make lets anyone mint that evidence (design/28) | `struct Mint { fileprivate init() {} }` in the verifier's file; or justify with `stoic:allow` |
| `stoic.derivation-ignores-input` | A closure passed to `.deriving` whose parameters are all `_`, or that names no parameter and uses no `$0`. Syntactic: a closure that reads its parameter and returns something else is not seen, nor a `$0` of a nested closure | A value with real evidence and invented content (design/28) | Compute from the input; for a new value, verify it |
| `stoic.error-text-shown`     | A member access `.localizedDescription`, outside test code and `Sources/StoicFoundation`. Syntactic: `"\(error)"` in a view and `String(describing: error)` are not seen | Raw error text reaching a person: it can hold private data (an email, a token, a path), and it says nothing they can act on (design/31) | `error.presented()` (the words, the recovery and a reference); or justify with `stoic:allow` |
| `stoic.unrecorded-suppression` | A finding suppressed by `stoic:allow` that a baseline with a `suppressions` list does not record. Not suppressible                                                                         | An escape added since the baseline was written: the cheapest way past a rule, taken without anyone seeing                                             | Fix the code; if the escape is right, record it with `--write-baseline` in a reviewed change               |
| `stoic.allow-without-reason` | A `stoic:allow(…)` comment with no reason (or malformed). Not suppressible                                                                                                                    | "Allow" typed as a reflex defeats the rule                                                                                                            | `// stoic:allow(rule): why this is safe here`                                                              |

Known limits, all false negatives by design:

- `blocking-in-async` does not see a plain closure inside an async function
  (the bridge case), a closure whose async-ness comes from its inferred type
  (`let work: () async -> Void = { sleep(1) }`), or a receiver whose name does
  not read like a semaphore or group (`let latch = DispatchSemaphore(…)`
  then `latch.wait()` is missed; `sem`, `semaphore`, `…Group` and
  `DispatchSemaphore(…)` are caught). `queue.sync` needs "queue" in the
  receiver's spelling.
- `unbounded-stream` trusts a `bufferingPolicy:` passed as a variable.
- `discarded-try` does not follow `try?` through a closure's inferred
  `Void` return.
- `swallowed-cancellation` does not see cancellation caught by a catch-all
  over work other than sleeps (`catch {}` after `try await fetch()`), since
  the linter cannot tell which errors that work throws; `swallowed-error`
  reports an empty one as a swallowed error.
- `swallowed-error` leaves a catch that logs through `Logger` alone: the
  author chose where the error goes.
- `hand-rolled-retry` misses a loop that records the error in its `catch` and
  sleeps after the `do` instead of inside the `catch`, and a loop that exits
  through a flag rather than `return` or `break`.
- `keep-alive-loop` misses a forever loop spelled with a variable
  (`while running`) unless its condition asks `isCancelled`.
- `unbounded-task-group` cannot tell a small collection from a large one: a
  deliberate fan-out over a handful of elements (a race's racers, an app's
  services) is a finding to justify. It does not see `addTask` in a
  `forEach` closure or in a loop over an async sequence.
- `key-inside-retry` does not see a key drawn through an inferred
  `.random()`, or inside `Retrying(…).execute { }` or a `Pipeline`, whose
  retrying the linter cannot see.

## Failure modes

| What happens if…                                               | Behaviour                                                                                                        |
| -------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| a source file has syntax errors                                | SwiftParser recovers; the rules run on what parsed. The compiler reports the syntax error, not the linter        |
| the plugin is attached but the `Lint` trait is off             | The tool is a stub: prints "built without the Lint trait", exits 2, the build fails with that message            |
| the baseline file is missing or invalid                        | Exit 2 with the reason; the build fails. A baseline that cannot be read must not silently become "no baseline"   |
| the baseline has a newer `version`                             | Exit 2: "baseline version N is not supported"                                                                    |
| a baselined finding is fixed                                   | Build passes; warning `[stoic.baseline]` that entries are stale                                                  |
| a new finding appears with a baseline present                  | Error; baselined ones stay warnings                                                                              |
| a suppression is added after the baseline was written         | Error `stoic.unrecorded-suppression` at the suppressed finding                                                   |
| a recorded suppression is removed                              | Build passes; warning `[stoic.baseline]` that recorded suppressions no longer occur                              |
| the baseline predates suppression records                      | No escape budget; suppressions are counted in the summary only                                                    |
| a baselined line is edited                                     | New finding (its hash changed); the old entry goes stale                                                         |
| a suppression has no reason                                    | Suppresses nothing; `stoic.allow-without-reason` plus the original finding                                       |
| a suppression names an unknown rule                            | Suppresses nothing; the original finding remains                                                                 |
| the tool fails after writing nothing                           | No stamp, so the next build runs it again                                                                        |
| a target has no Swift sources                                  | No command is created                                                                                            |
| a file is not valid UTF-8                                      | Decoded leniently (replacement characters); lines and columns of valid text are unaffected                       |
| the same file is passed twice, or a directory and a file in it | Linted once                                                                                                      |
| a path does not exist                                          | Exit 2                                                                                                           |
| a finding sits in generated code                               | Not special-cased; plugins receive the target's source files, and generated sources are the generator's business |

## Packaging and the `Lint` trait

SwiftPM ignores the warning-control settings of dependencies, so the plugin is
how Stoic reaches an app's build. The plugin needs a Swift parser, which means
swift-syntax, which is large and slow to build. A library that most users
never lint must not make every user fetch it.

What was found, by building Stoic and two scratch consumers:

- **A dependency used only by targets conditioned on a disabled trait is not
  fetched.** `swift build` in Stoic with no trait leaves `.build/checkouts`
  empty and writes no `Package.resolved`; a consumer that depends on Stoic
  without `traits: ["Lint"]` likewise. With `--traits Lint`, SwiftPM resolves
  swift-syntax 604.0.0 and builds it.
- **Targets cannot be conditioned on a trait; dependencies and build settings
  can.** SwiftPM builds every target of a package it builds, trait or no
  trait. So `StoicLintCore`, `stoic-lint` and the test target are always in
  the build graph. `Package.swift` conditions their swift-syntax products on
  `.when(traits: ["Lint"])` and gives each a `STOIC_LINT` define under the same
  condition (`.define("STOIC_LINT", .when(traits: …))`, a `BuildSettingCondition`
  that accepts traits). Every source file is wrapped in `#if STOIC_LINT`, so
  with the trait off the library compiles to an empty module and the test
  target to zero tests.
- **The executable is a stub when the trait is off.** `stoic-lint` must still
  link, so its `#else` branch is a `main` that prints that it was built without
  the trait and exits 2. Attaching the plugin without the trait therefore fails
  the build with an explanation, not with a missing file.
- **Plugin targets and plugin products are unconditional.** The `StoicLint`
  plugin is in the manifest regardless of the trait; it only works when the
  tool behind it is real.
- **The default `swift build` and `swift test` of the Stoic repo do not need
  swift-syntax**, and pass: 173 and 158 tests, and `StoicLintCoreTests`
  reports 0 tests. `swift test --traits Lint` runs 188 more.
- **Traits are additive across the graph.** If any package in an app's graph
  enables `Lint` on Stoic, it is on for all of it.
- **Switching traits in one checkout rebuilds**, and both configurations share
  `.build`: the `stoic-lint` binary there is whichever was built last. Run it
  with `swift run --traits Lint stoic-lint …` (the option goes _before_ the
  product name; after it, it is passed to the tool and the stub runs).
- **A path dependency's identity is its directory name**, so a consumer of a
  worktree writes `package: "stoic-lint"`, not `"stoic"`. From a URL it is
  `stoic`.

Stoic does not attach the plugin to its own targets: that would put
swift-syntax in every build of the repo. Its own sources are checked by running
the tool (below), and CI runs it as a step.

## Testing

Pure rules are tested from inline snippets, with Swift Testing, trait-gated
like the target: `swift test --traits Lint --filter StoicLintCoreTests`.

- **Every rule, by catalog.** A table of the smallest snippet that earns each
  rule; parameterized tests check, for every `RuleID`, that its snippet earns
  exactly that rule, that the finding has a message and a replacement, that a
  justification above it suppresses it and one for another rule does not,
  that both spellings of its name resolve, and that it has a row in the table
  above (and that the table lists no rule that does not exist). A rule added
  without a snippet or a row fails the build.
- **Per rule, positive and negative cases.** Including: a synchronous function
  calling `semaphore.wait()` is not flagged; an async closure inside a
  synchronous function is; actor methods are, `nonisolated` ones are not;
  `let x = try? f()` is not flagged; `try!` in a `/Tests/` path is not;
  `AsyncStream(bufferingPolicy: .bufferingNewest(1))` is not.
- **Suppression.** A reason suppresses; none does not and is reported; the
  qualified rule name works; a trailing comment does not speak for the next
  line; a justification above a multi-line declaration covers the clause;
  documentation and string literals that mention the marker are inert.
- **Golden test of the diagnostic format**, since Xcode and SwiftPM parse it,
  including the UTF-8 byte column.
- **Baseline.** JSON round trip and stable bytes; accepted findings are
  warnings and exit 0; a new finding fails; entries survive edits elsewhere
  in the file and indentation changes; editing the offending line is new;
  fixing leaves a stale entry and a warning; a duplicate is new; entries for
  files outside the run are not stale; pinned FNV-1a values so a baseline
  written today stays readable.
- **Command line.** Argument parsing, including bad usage.
- **End to end.** A scratch consumer package depends on the repository by path
  with `traits: ["Lint"]` and applies the plugin to a target full of
  violations. `swift build` fails with each `error: [stoic.…]` line; after
  fixing or justifying each, it passes. With a baseline: passes with warnings;
  a new finding fails; a fix leaves the stale warning. With the trait off, the
  stub's message. (Reproduce with the manifest in the Usage section.)
- **Self-check.** `swift run --traits Lint stoic-lint Sources Plugins
Package.swift` is clean.

## Non-goals

- **Style.** Formatting and naming are SwiftLint's and swift-format's.
- **Type-aware rules.** Anything that needs the type checker (is this
  receiver really a `DispatchSemaphore`?) belongs to the compiler's own
  diagnostics, or to a future rule built on index data. The linter stays a
  parser.
- **Automatic fixes.** Messages name the replacement; they do not rewrite.
  The right `Channel` capacity is a decision.
- **Warnings.** A rule that is not worth an error is not a rule.
- **A way to turn a rule off globally.** Suppression is per site, with a
  reason. To adopt a rule gradually, use the baseline.
- **Linting dependencies.** The plugin sees the sources of the target it is
  attached to.

## Planned

- A rule per primitive as it lands.
- A corpus of open-source apps, pinned, whose findings per rule are kept
  as a golden file, to measure false positives instead of assuming them.
- A `--format` option for CI systems that want JSON or SARIF.
- `stoic-doctor`, which audits an app's manifest for layer (b) settings.
- Exercising the Xcode entry point against a real project.
