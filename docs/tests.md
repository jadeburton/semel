# Tests as nodes

A package's test targets are built and run when a formula asks, with `tests: 'true'`. The run
is a node like any other: it runs again only when the bundle or the data it reads changes,
and its result is cached.

## Products

Each test target becomes two products.

**`<Target>.xctest/`** is a Mac test bundle. Its code is linked against the package's
targets compiled with testing enabled, for `@testable import`. In a debug build those are the
products' own compiles, as `swift build` enables testing in debug; in a release build they
are a second compile. Every resource bundle the tests read is at the bundle's top.

**`<Target>.result`** is published by a `TestBundleRunner`: the run's failure, or a line
such as `ModelsTests.xctest: 412 tests passed.`

Only the converted package's tests are built, never a dependency's, and only in a build for
macOS, where `xctest` runs them.

## Test data

Tests that read data outside their resources name the folders with `testData`. Each is laid
in the run's working folder under the name before the `=`:

```
// Models/semel.fmla: the tests read fixtures/ beside the package through #filePath
func package(p) = SwiftFormulaConverter(path: p, root: <.>, tests: 'true', testData: 'fixtures=input:/Models/fixtures').formula
include package(p: <.>)
```

A folder is written as its path in the input file system, or relative to the build root
(`testData: 'fixtures=fixtures'`). Several are comma-separated.

`semel-swift prepare` writes the runner's settings, and the string catalog compiler's, for a
tree whose root package has test targets. The formula it writes builds no tests until
`tests: 'true'` is added.

## What a run holds still

What could make two runs differ is held where it enters the process, at the calls into the
OS. A library Semel builds, `libSemelTestConditions.dylib`, is inserted into `xctest`
(launched through `semel-confine`) and replaces those calls through dyld's interposing:

- **The clock.** The wall clock starts at 2026-01-01T00:00:00Z and runs on
  (`SEMEL_CLOCK_START`). File times move with it, so a file written in a run reads as written
  at the run's time.
- **Randomness** comes from one seed (`SEMEL_RANDOM_SEED`): `UUID()`, `.random(in:)`,
  `shuffled()` and CryptoKit's keys give the same values in every run.
- **Locale.** Foundation's locale is `en_US`, the time zone UTC, and Swift's hashing
  unseeded.
- **Confinement.** Files are confined to the run's sandbox, and there is no network. The
  system's services are denied, but for a few that answer from the system and the hardware
  alone (`ToolSandbox.allowedServices`: audio codecs, the video encoder and decoder, backup
  exclusion, the user's folders, certificate trust). So a `UserDefaults` suite lives in
  memory and goes with the run.

What cannot be held — elapsed time, scheduling, addresses — `scripts/verify-tests.sh` looks
for. It runs a bundle again, confined as the node runs it, with the clock moved, in other
time zones and in a German locale, and names any test whose result differs.

## Which tests are a node

A test belongs in the graph only when its result is a function of its inputs. One that reads
the clock, a random number or the machine's state does not, and runs outside it, in whatever
runs tests for the project.

Semel decides which test classes are which by reading their code, not by trusting an
annotation. Each test module, and the package's targets it reaches, are indexed while they
compile. A `TestCallWalker` walks every call each test class makes, through every module the
bundle links, to the calls that leave the project's code.

### The lists of calls

Because a run holds the clock, randomness, locale, files and network still, a call into the
SDK counts as pure. The list Semel ships (`ShippedTestCalls.swift`) names only what cannot be
held: elapsed time, addresses, the host and the process, other programs. It also names the
clock's readers, which `scripts/verify-tests.sh` runs again under a shifted clock.

A project adds a list of its own, `testCallList`, only for code the walk cannot read and the
SDK does not hold, such as another package's modules or a binary framework. Each line names
a symbol or a prefix. The most specific line of either list wins, and the project's wins for
a pattern both name:

```
# Models/semel.test-calls: <class> <pattern>  # why
sandboxed GRDB.*                       # databases in the temporary folder
ambient   Analytics.Session.start()    # sends what the host is
pure      usr:c:@F@vendor_checksum     # a C library's function, by its USR
```

```
func package(p) = SwiftFormulaConverter(path: p, root: <.>, tests: 'true', testCallList: 'input:/Models/semel.test-calls').formula
```

### The verdict

A class reaching nothing worse than `clock` is admitted, and the runner runs the admitted
classes in one `xctest` run: `ModelsTests.xctest: 287 tests passed, in 38 of 54 classes.` A
call into other code that no line matches counts as `ambient`.

`<Target>.calls` is the walk's report: each class's verdict, the call path that decided it,
and the calls neither list classifies, as lines to paste into the project's list.

The walk is a node too, so it runs again only when the code, a list, or Semel's version of
the shipped list changes.

What the walk cannot see:

- a call from the SDK back into the project's code, such as an encoder calling `Codable`
  conformances;
- C or Objective-C code, which is not indexed.
