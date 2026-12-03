# Tests in the graph: which may be a node, and how that is checked (B-172)

Status: design, for review before any code. Follows FUTURE 11's decision (the owner,
2026-12-02): a test is a **node**, whose result is a function of its inputs, or a
**client action**; there is nothing between. `TestBundleRunner` is the node; this
document is about what admits a test bundle to it.

## What is built already

- `TestBundleRunner` (kind 51) runs a bundle with `xctest`, confined
  (`ToolSandbox.confinementKey`: no network, writes only in its sandbox and the user's
  temporary and cache folders), in UTC and `en_US`, with the data it reads as declared
  inputs, and publishes `"<bundle>: N tests passed."` or the bundle's error.
- `SwiftFormulaConverter(…, tests: 'true')` emits one for each test target (#219);
  one app package's 1,375 tests run as one such node (`semel-build.sh --kit-tests`): computed
  in 22 s, from the cache in 0.3 s, run again when `testdata/` changes.

What is not: deciding that a bundle *may* be such a node. The sandbox makes a test that
reaches out fail rather than pass by luck, but a test that reads the clock, a random
number or the order of a hash still runs, passes or fails by chance, and would publish a
result that is not a function of its inputs. Two checks decide, one before and one after.

## 1. Before: a static walk of each test's calls (a node)

**Input.** The test bundle's and its dependencies' index stores (`-index-store-path`,
which `SwiftCompiler` would write as an output when asked) and an allow-list.

**The walk.** From each test method, every call the index records, transitively, through
the bundle and the modules it links. A call into the SDK or the Swift runtime is looked
up in the allow-list:

| Class | Meaning | Examples |
|---|---|---|
| `pure` | Its result is a function of its arguments | `String`, `Array`, `JSONDecoder`, `Data`, `URL(fileURLWithPath:)`, GRDB in memory |
| `sandboxed` | It reaches outside, and the sandbox confines it | `FileManager` in temporary folders, `URLSession` (fails confined) |
| `ambient` | It reads something no input declares | `Date()`, `Date.now`, `CFAbsoluteTimeGetCurrent`, `ProcessInfo.environment`, `UUID()`, `.random`, `Set`/`Dictionary` iteration order, `UserDefaults.standard`, `TimeZone.current`, `Locale.current` |

A call not on the list is `ambient` until someone classifies it. Dynamic dispatch —
a protocol requirement, a closure, an `@objc` method — is resolved conservatively: every
implementation the index knows is reached.

**Output.** Per test class, `pure` or the shortest path from a test method to an
`ambient` call (`ModelsTests.AppLockTests.testLockAfterAMinute → AppLock.isLocked →
Date()`), so a person sees what to inject. The walk is a function of the index stores and
the list, so it is itself a node, cached like a compile, and runs again only when either
changes.

**What it does not prove.** Races; an `ambient` read whose value cannot change the
result (`let start = Date()` used only for a log line); C and Objective-C reached through
a function pointer the index cannot follow. The first two keep a test out that could be
in, the last can let one in that should not be, which is what the check after is for.

**The list.** Kept by each project, beside its `semel.config`, and pushed into `input:` as
an input of the walk, so a project classifies its own dependencies' calls and a change to
its list runs only its walks again (the owner, 2026-12-02). One entry per symbol (USR),
grouped by framework, each with its class and a line of why. Semel ships no list; a
project starts from an empty one, and every unclassified symbol a walk meets is printed,
so the list is written from what that project's tests call.

## 2. After: a client that runs a node's tests again and compares

A client, because comparing runs is a matter of runs, which the engine does not have.
For a bundle a formula makes a node, `semel verify-tests <product>` (or a script first):

- runs the same bundle under `xctest` again, confined, N times, in random order and in
  parallel, under the thread sanitizer;
- and under shifted clocks and zones: the far future, a daylight-saving change, the
  last second of a year, `Pacific/Kiritimati` and `America/St_Johns`, a German locale.
  The clock is shifted by a small interposer library Semel builds and ships
  (`DYLD_INSERT_LIBRARIES` over `clock_gettime` and `gettimeofday` for the wall clock;
  the monotonic clocks are left alone, so timeouts keep real time), which `xctest`
  accepts: it is signed ad hoc, without the hardened runtime (checked with `codesign`,
  Xcode 27.2, 2026-12-02). Chosen over an environment variable the project's clock
  reads (the owner, 2026-12-02): that would shift only the reads already routed through
  the project's clock, and the check exists to find the ones that are not. If a later
  Xcode signs `xctest` with the hardened runtime, the shifted runs fail to start and the
  client says so; it never passes a bundle it could not shift;
- and compares: every run must pass, with the same tests. A difference names the test
  and the condition, and is that test's bug, as a byte difference in the roster is a
  tool's (B-89).

The owner's clock decision (2026-12-02) is this: a target whose tests read the clock may
be a node while the shifted-clock runs agree; injecting a clock is the project's later
work, which moves it from evidence to construction.

## 3. What makes a bundle a node

A formula asks for it (`SwiftFormulaConverter(…, tests: 'true')`, as
`XcodeProjectConverter` already does for app tests), and the converter emits a
`TestBundleRunner` per test **class** (`xctest -XCTest <Module>.<Class>`; the owner,
2026-12-02), for each class whose static verdict is `pure`, or whose `ambient` paths are
all clock reads (the decision above). One class that reads the environment keeps only
itself out, and an edit that changes one class's verdict moves one node. The classes are
the walk's output, so the runners are demanded from it, as a converter demands its
targets' compilers. The classes left out still run, from the same bundle, as a client
action (`semel-build.sh --tests`).

Whether the verifying client has passed a bundle is not an input to the graph — it is a
record of runs — so it gates nothing inside the engine. It is a check a person or CI runs
after a change to the tests, as the end-to-end harness is.


## Order of work

The owner's answers (2026-12-02) settle the three questions this document left open:
per class, a list per project, the interposer. They are built in this order, each a PR
of its own:

1. `TestBundleRunner` per class: an optional `testClass` property passed as
   `-XCTest <Module>.<Class>`, and the converter emitting one per class from the
   bundle's test classes (read from the compiled module, as the walk will read them).
2. The interposer and `semel verify-tests` as a script first: repeated, reordered and
   shifted-clock runs of a bundle's classes, compared. Built: `scripts/verify-tests.sh`
   (FUTURE 11 has what it found on one app's package). Not yet: random order, which `xctest`
   has no switch for, and the thread sanitizer, which needs the bundle built with it.
2a. `TestBundleRunner` fixing the locale as the verifier does: Foundation reads it from
   the user's preferences, not from `LANG`, so the node runs today in the machine
   user's region and languages. It needs a launcher of its own in place of
   `sandbox-exec`, which strips the `DYLD_*` variables the library is inserted with.
   Built: `semel-confine` and `libSemelTestConditions.dylib` ship beside Semel's
   executables (`ShippedBinary`), every confined tool runs under the launcher, and the
   node inserts the library with `SEMEL_LOCALE=en_US`, its key holding both binaries'
   bytes. `TestBundleRunnerLocaleTests` runs a bundle asserting the US locale.
3. `SwiftCompiler` writing an index store when asked, and the static walk as a node over
   it and the project's list; the converter then gates each class's runner on its
   verdict. Built: `SwiftCompiler` `callGraph`, `TestCallWalker`, and the converter's
   `testCallList` property. The runner takes only the admitted classes, in one
   `xctest -XCTest A,B,…` run, rather than a runner per class (#222 stays opt-in for
   later). The walk has two refinements: a symbol of a walked module that no graph
   defines (no body, so no verdict) is skipped, and a call to an Objective-C framework
   method does not fan out to the project's overrides, which had led each class's
   `super.setUpWithError()` into every other class's. One app's package with a starter list
   admits 51 of 130 classes (361 tests); most of the rest are blocked by `UUID()` in
   two `AppDatabase` methods.
