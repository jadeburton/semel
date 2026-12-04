# Tests in the graph: hold the leaves, not the frameworks (B-172)

Status: design, approved (the owner, 2026-12-03). Follows
`2026-12-02-semel-test-nodes-design.md` and replaces one of its decisions: the list of
what tests may call is kept by each project (the owner, 2026-12-02). The owner reopened
that on 2026-12-03, and asked where the list belongs if every side effect ends in a call
to the OS.

## Why the per-project list is the wrong level

One app's package, with its list written from what its tests call:

- 62 rules. 60 are about Apple's frameworks and the Swift runtime (`Foundation`, `Swift`,
  `CryptoKit`, `Dispatch`, `NS*` and `AV*` classes); 2 are about a third-party database
  package. None is about the project's own code.
- So every project re-derives the same judgements about the same frameworks, and can get
  them wrong in its own way: one line there admits all of `SwiftUI.*` as pure, true only
  of the few helpers that package's tests call.
- 66 of its 130 test classes are kept out, most by one call, `UUID()`, in two database
  methods. The verdict is right, but the remedy (inject an ID generator into the project)
  is work every project repeats for every source of variation.

Whether `UUID()` is random, or `Date()` reads the clock, is a fact about the OS and about
Semel's sandbox, not about the project. The project's list was standing in for something
the walk cannot see.

## The leaves

Every way a test's result can vary enters the process at a leaf. A framework method is
not a leaf; the leaves are below it:

1. **Calls into the OS**: `clock_gettime`, `getentropy`, `open`, `sysctl`, `mach_msg`.
   Few, stable, and interceptable.
2. **Other processes**, reached through a call (the preferences daemon behind
   `UserDefaults`, the network). The call is a leaf; what answers is not ours.
3. **Reads that are not calls**: the time on the page the kernel maps into every process
   (`mach_absolute_time`), the CPU's counter register, the environment block in the
   process's own memory, addresses (randomised by ASLR, seen through `ObjectIdentifier`
   hashing or a printed pointer), uninitialised memory.
4. **Scheduling**: which thread runs first. No read at all.

The static walk cannot reach any of them. It walks the project's Swift; Apple's
frameworks are closed, so it stops at their signatures, and following calls into them
would mean disassembling them through `objc_msgSend` and messages to daemons. That is why
the list classifies framework symbols: it guesses at the leaves from the boundary.

## The design: hold each leaf, detect what cannot be held

Each leaf is held, and the hold is part of the node's key, so the result becomes a
function of the inputs by construction rather than by a verdict about the code.

| Source | Leaf | Held by | Today |
|---|---|---|---|
| Wall clock | `clock_gettime`, `gettimeofday`, `time` | `SemelTestConditions`: starts at `SEMEL_CLOCK_START` and runs on (decision 1) | Held: 2026-01-01T00:00:00Z in every run, every route in `TestConditionsClockTests`; the verifier shifts it from there |
| File times | the stat family, `getattrlist(bulk)`, `utimes` and `setattrlist` families | `SemelTestConditions`: moved by the clock's distance, read and set (the owner, 2026-12-03) | Held: a file written in a run reads as written at the run's time (`TestConditionsClockTests`) |
| Locale | the argument domain | `SemelTestConditions` | Fixed: `en_US` |
| Time zone | `TZ` | the runner's environment | Fixed: UTC |
| Randomness | `getentropy`, `arc4random*`, `uuid_generate*`, `SecRandomCopyBytes`, `CCRandomGenerateBytes`, corecrypto's `ccrng` | `SemelTestConditions`: one generator seeded from `SEMEL_RANDOM_SEED` | Held: every route in `TestConditionsRandomTests`, CryptoKit's keys and nonces through `ccrng` |
| Hash order | the Swift runtime's per-process seed | `SWIFT_DETERMINISTIC_HASHING=1` | Held (`TestBundleRunner.environment`) |
| Environment | `environ`, in memory | the runner passing only a declared environment | The runner's variables are set; whether the server's own also reach the run is to check |
| Files, network | system calls | `semel-confine`: writes in the sandbox and temporary folders, no network | Held: they fail, never vary |
| Daemons | `mach-lookup` | `semel-confine`'s profile: denied but `ToolSandbox.allowedServices` | Held: six allowed (audio codecs, backup exclusion, the user's folders, the video encoder and decoder, `trustd`), each checked by `ConfinedServicesTests`; a `UserDefaults` suite no longer outlives its run |
| Monotonic time, counter, scheduling, addresses | none to intercept | detected: run twice, compare (below) | Detected in part |

**Interception is at an image boundary.** A `DYLD_INSERT_LIBRARIES` replacement reaches
calls between images, not calls inside one: `uuid_generate_random` calling
`arc4random_buf`, both in `libsystem_c`, does not go through it. So each leaf is held at
the lowest call that crosses an image, and each has a test that the framework call above
it is held, as `Date()` and `CFAbsoluteTimeGetCurrent` are tested to move today:
`UUID()`, `Int.random(in:)`, `SystemRandomNumberGenerator`, `Set` order and CryptoKit's
key constructors each give the same value in two runs. One that does not, because its
route stays inside an image (CryptoKit's generator may), goes on the list below. These
tests run on every Xcode and OS update, since Apple may move a route.

**What is left for detection.** Monotonic time and the counter must keep real time, or
timeouts never expire. Scheduling and addresses cannot be fixed (ASLR cannot be turned
off for a test on arm64 macOS). Results that depend on these are caught by the verifying
client, which already exists as `scripts/verify-tests.sh`: it runs a bundle again, in
parallel, under different seeds, clocks, zones and locales, and compares. A difference
names the test and the condition.

## What the list becomes

- **One list, shipped with Semel**, and short: the framework calls whose leaves cannot
  be held. Address-exposing calls (`ObjectIdentifier` hashing, `Unmanaged.toOpaque`),
  elapsed-time measurement (`ContinuousClock`, `DispatchTime.now`), any random route the
  boundary tests show escapes. Edited in Semel's repo, reviewed there, and an input of the
  walk, so a change re-decides every class.
- **A project's own list, optional**, only for code the walk cannot read: a binary
  framework or a C library with its own generator or files. It adds to the shipped one;
  a project line beats a shipped line of the same specificity.
- **The walk stays.** It is cheap and cached, and its output, the path from a test to
  the call that kept it out, is what a person acts on.

With the leaves held, the classes kept out by `UUID()` in the package above become nodes
with no change to the project.

## Decisions (the owner, 2026-12-03)

1. **A fixed clock: frozen, or a fixed start that runs?** Frozen makes `Date()` the same
   in every run, but a test that waits for the wall clock to pass a deadline never
   finishes. A fixed start keeps that working, but two runs read times a few milliseconds
   apart, and a test that prints one differs. **A fixed start**; the millisecond cases
   are left to detection.
2. **Is a result that depends on the seed a node?** **Yes**: the seed is a declared
   input, part of the key, so the result is a function of the inputs. The verifier's
   second seed then shows which tests depend on it, as information, not a failure.
3. **The daemon set.** Denying every service may break code that only looks up a
   constant (the system's font list, for example). **All denied**; one is allowed only
   with a test that its answer is the same on every Mac that builds.

## Order of work

Each a PR of its own:

1. (Built.) Seeded randomness in `SemelTestConditions`, with the
   boundary tests above, and a list of the routes that escape.
2. (Built.) The clock fixed as decided in decision 1, in the node; the verifier keeps shifting it.
3. (Built.) The runner passing a declared environment, and `semel-confine`'s profile denying
   daemons. The environment was already declared: a confined tool gets `PATH`, `HOME` and
   `TMPDIR` (its sandbox), `DEVELOPER_DIR` and the runner's own variables. Denying every
   service broke eight of one app's package's 1,375 tests (video, AAC, backup exclusion);
   six services serve them and are allowed (the owner, 2026-12-03), as answering from the
   system and the hardware only. `trustd` reads the real clock, so a direct trust
   evaluation (`SecTrust*`) goes on the shipped list as a clock read (step 4). Without the
   denial, the preferences daemon kept each run's `UserDefaults` suites in the user's own
   Library, and with seeded `UUID()`s a suite's name repeats, so a run read the last
   one's settings. Seen on the way: the video encoder refuses sessions when several runs
   encode at once (`-17913`), with every service allowed as much as with six; a package's
   video tests are flaky under parallel runs, the verifier's among them. And macOS 26 lets no
   sandboxed process exclude a file from backups, with every service allowed or none (a
   probe on the hosted CI image); 27 does, through `backupd`'s sandbox endpoint. So
   `ConfinedServicesTests` compares the profile with itself with every service allowed,
   which is what the denial changes.
4. (Built.) The shipped list in Semel, the project list made optional and layered on it, and the
   converter reading both. The shipped list is short because the SDK's calls default to
   pure: each call graph names the modules of its externals that the SDK or the toolchain
   provides (`SwiftCallGraph.sdkModules`), and a call into one, or a C or Objective-C
   declaration with no module, that no line names is pure; a call into other code no line
   names stays ambient. The list's text is pinned to the walker's version by its digest. A
   real compile (`SwiftCompilerCallGraphTests`) checks each leaf class against the names the
   index gives: `ContinuousClock` is `_Concurrency`'s, and `ProcessInfo` and `Process` are
   named as `NSProcessInfo` and `NSTask`, by Objective-C USRs with no module, so the list
   names them by USR. The walk now runs whenever a package's tests are built.
5. (Built.) `verify-tests.sh` running a second seed and environment. A test that differs under a
   shifted clock or another seed depends on a declared input, so the verifier reports it
   as information, apart from a difference between two runs under the node's own
   conditions, which no input explains and which still fails the check. Each run now has
   the node's environment and nothing of the caller's (before, it inherited the caller's,
   Swift's hashing seeded among it); the caller's variables are a condition of their own.
   Found on the way: with one generator for the whole process, a test's values depended on
   the tests before it, and on whether they failed, since XCTest draws when it records a
   failure; the verifier then blamed a later test for an earlier one's difference. The
   library now starts the generator again at each test, from the seed and the test's name
   (an XCTest observer it adds once the bundle loads), so what a test draws is its own,
   whatever the walk admits around it (`TestConditionsPerTestSeedTests`). Once in three
   runs of the verifier's own check a seeded test still differed under another locale;
   not yet explained.
6. One app's package re-walked, its list trimmed to what the shipped one does not cover,
   and the classes admitted counted.
