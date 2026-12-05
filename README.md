# Semel
## A build system

[![CI](https://github.com/jadeburton/semel/actions/workflows/swift.yml/badge.svg?branch=main&style=flat-square)](https://github.com/jadeburton/semel/actions/workflows/swift.yml?style=flat-square) [![macOS 13+](https://img.shields.io/badge/macOS-13%2B-0078d7?logo=apple&logoColor=white&style=flat-square)](https://www.apple.com/macos/) [![Swift 5.9](https://img.shields.io/badge/Swift-5.9-F05138?logo=swift&logoColor=white&style=flat-square)](https://swift.org/) [![License: MIT](https://img.shields.io/badge/License-MIT-yellow?style=flat-square)](LICENSE)

Semel is a functional build system that optimizes for incremental build performance and robustness. Semel uses aggressive caching together with a fully hermetic, private filesystem that reduces the chance of corrupt files or versioning issues. 

The engine models a build as a persistent directed graph of **Nodes** (compilation steps, file sources, folders) connected by **Wires** (data dependencies). All graph state is persisted in a SQLite database via [GRDB](https://github.com/groue/GRDB.swift). When source files change, only the affected subgraph is reprocessed.

## Features

- **Swift language, SPM package and Xcode support** — compiles complete Xcode projects and SPM packages
- **Efficient, incremental builds** — content-addressed caching means unchanged nodes are never reprocessed
- **Powerful caching** — nothing is done twice. Semel: latin for once.
- **Full hermeticity** — all tools are locked-down to exact configured versions and all input source files and dependencies reside within the private filesystem
- **Interactive CLI** — inspect and drive builds from a shell-like command line, which can also be driven by scripts
- **Persistent graph** — the build graph survives restarts; the engine resumes from the last known state
- **Extensible** - Write your own Node types and use them in the graph — [the (WIP) tutorial](docs/tutorial/first-node.md)
- **Intuitive language** - A declarative language for describing build artifacts
- **Concurrent processing** — node inputs are read and computed in parallel
- **Clang support** — compiles C/C++ with full header dependency tracking. (Limited. Though the current development focus is on Swift, C/C++ support will improve with time.)
- **Rust crates** — a Swift package's Rust library, and its UniFFI bindings, built by cargo offline from vendored crates
- **Tests as nodes** — a package's test bundles built and run in the graph, cached like a compile; a static walk of each test class's calls decides which classes are a function of their inputs
- **A shared cache** — several machines, or several agents' engines on one, share their builds through `semel-cache`

## Requirements

- macOS 13 or later
- Swift 5.9 or later 
- Xcode 26.6+ recommended
- A Rust toolchain (`rustup`), only to build Rust crates

## Building

```sh
git clone <repo-url>
cd semel
swift build -c release
```

The build places seven executables under `.build/release`: `semelserv`, the engine; `semel`, the CLI; `semel-swift`, a tool to prepare a Swift project/package for Semel, including placing SPM dependendencies; `semel-clang`, which adds a Semel configuration file to the C/C++ source directory; `semel-watch`, which pushes a tree into the engine as you save; `semel-monitor`, which shows at the top right of the screen what each settle did; and `semel-cache`, a cache server several engines can share. Beside them it places what the test runner uses: `semel-confine`, the launcher a confined tool runs under, and `libSemelTestConditions.dylib`, the library that holds a test run's clock, randomness, file times and locale.

## Usage

New here, and want to change Semel rather than only run it? Start with [the (WIP) tutorial](docs/tutorial/first-node.md): build something, watch the cache, write a node; [(WIP) Nodes and wires](docs/tutorial/nodes-and-wires.md) draws the model it rests on.

```sh
.build/release/semel
```

`semel` opens an interactive prompt against the engine, `semelserv`, which holds the graph
and does the work. When no engine is running, `semel` starts one — the `semelserv` beside
its own executable — and leaves it running for the next `semel`; `semel stop` ends it. Its
log is `semelserv.log` beside the graph. Everything the engine persists — the graph
database and the object store — lives under `~/Library/Application Support/semel`,
whatever directory it was launched from; the banner prints the database path, and the base
directory the session reads the disk from (`base`).
`SEMEL_HOME` moves that root and `SEMEL_SOCKET` the daemon's socket, which is how the
tests give each server a home of its own; `SEMEL_JOBS` is how many nodes it computes at
once — every running tool is a process — and is the core count unless set. `SEMEL_MACHINE_JOBS` is how many
tools every engine of the user runs at once between them, through lock files in the
user's temporary folder, and is also the core count unless set: one engine per agent's
worktree shares the machine rather than each taking all of it. The banner
prints all three. While `wait`, `build` or `commit` blocks at a terminal, one line shows
where the settle stands — nodes running, nodes pending, nodes done — redrawn in place and
erased before the settle summary prints; `watch` shows it after a bare `push` until a
key is pressed. `SEMEL_PROGRESS=full` makes it a dashboard: the same line, then one line
per node computing now — its type, its name, how long it has been running.
A pipe never sees either, and `SEMEL_PROGRESS=0` turns it off at a terminal. `help` lists the commands at the prompt:

### Navigation

| Command | Description |
|---------|-------------|
| `ls [path]` (`list`) | List nodes in the current directory, each with its state right-aligned in one column: in `output:` a product is `[up to date]`, `[pending]` or `[in error]`; in `input:` a source is `[not pushed]` or `[removed]`, and says nothing when it is there; `[unreferenced]` is a name nothing reads |
| `cd [path]` | Change current directory |
| `pwd` | Print current location |

Use `-i` / `--input` or `-o` / `--output` flags to target the input or output file system:

```
ls -o
cd -i sources/
```

### File operations

| Command | Description |
|---------|-------------|
| `push <path> ...` | Push files or directories from disk into the input file system: several paths are one push and one report. A push only adds — a file gone from disk stays in `input:` until `rm` removes it; wrap the two in `begin` … `commit` to settle once. A push is a batch of its own, so one that changes a locked folder without its lock is refused whole, and a path or pattern reaching into a locked folder, or naming its lock, pushes that folder whole — see [locked folders](#locked-folders) |
| `rm <path> ...` (`remove`) | Remove files or directories from the input file system: the one way a source leaves it. One batch and one settle, however many files: nothing that reads a removed file runs a tool over it — a node a formula still names says the file `has been removed` — and what only the removed files held is deleted in that settle |
| `cp [-i\|-o] <src> [dest]` (`copy`) | Copy a file out of the internal file system to disk |
| `export <folder> --into <dir>` | Copy every product under `<folder>` of the output file system into `<dir>`, keeping the tree below it |

Paths support wildcards (`*`, `**`, `?`):

```
push src/**/*.swift
rm build/**
```

A path is one of two kinds. A path on disk — what `push` sends, the folder `build` and `watch` take — is a place under
the base: relative, it is read from the current directory; absolute or from `~`, it is that place, written as it is or
with symbolic links resolved (`/var/…` and `/private/var/…` alike). A place outside the base is refused, `..` past the
base's root included, rather than read as the file of that name inside it; the base itself, or `.` at its root, pushes
everything at the root. A path in the internal file system — what `rm`, `cp`, `ls`, `cd` and `export` take — is read
from the current directory, a leading `/` being the root, with `.` and `..` folded as a shell folds them. A
destination on disk — `--into`, `cp`'s destination — is read from the directory `semel` was started in. A path with a
space is quoted at the prompt: `push "my folder"`.

### Build engine

| Command | Description |
|---------|-------------|
| `build <folder> [--into <dir>] [--no-follow] [--verbose]` | `push <folder>`, `wait`, `errors` in one word, then `export` — to `--into`, or to `semel-out/<folder>` under the base. The report ends with its summary line, counting the errors and the products the graph holds — `no errors · 5 products up to date`, `1 error · 2 of 5 products up to date`, `1 error · no products` when there are none — and, with errors, what became of the export: `nothing exported` when a product is not up to date, `exported to <dir>` when every product is, and with `--into` the products that are up to date are exported, `3 of 5 products exported`; the exit status is non-zero whenever there are errors. Follows the formula's inputs within your tree: a source the settle reports as not pushed, such as the `semel.machine.config` beside the folder or a path dependency beside a package, is pushed with a line saying which formula asked, and the build waits again; `--no-follow` pushes the folder alone. `--verbose` adds the engine's facts under each error |
| `d` / `debug [<cache key>]` | Dump the full graph state; given a cache entry's key, dump instead the key material that entry was keyed on — the text whose sha256 is that key, so two machines that disagreed about a build diff two texts rather than two hashes |
| `n` / `nudge` | Force-reschedule all nodes for re-evaluation |
| `wait` | Block until the build has settled: every scheduled node processed, nothing asking for another pass |
| `watch` | Show the progress line without committing to a wait: until any key is pressed, which leaves the settle running and says where it stood, or until the settle ends, which prints its summary and `Settled.` as `wait` would. Needs a terminal on standard input; in a script it says so and returns |
| `watch <folder> [--into <dir>] [--only <pattern>]... [--except <pattern>]... [--verbose]` | Start a `semel-watch` for the session's base and that folder, as a child of the prompt: it pushes what you save, after two quiet seconds, and with `--into` exports what is up to date after each settle, saying what it exported on the error report's summary line. Its lines interleave with the prompt's; the settle summaries and error reports are the prompt's own. One per session — a second replaces the first |
| `unwatch` | Stop the watcher `watch <folder>` started; `quit` stops it too |
| `e` / `errors [<product>] [--verbose]` | What is in error, and why, product first: one heading per set of products that share the same errors — `IceCubesApp.app:`, `libConversations.a, libExplore.a, libLists.a and 2 more:` — by file name, three named and the rest counted, a tree product by its folder, in path order. Under it each error, in the order of its first line: the diagnostic as the tool wrote it, with `input:/` written as the path below the base so a terminal makes it a link; then what it belongs to (`target:`, `product:`, `package:`, `resource:`, `formula:`, `project:`, `source:`); and, where the engine can state one, the thing to change (`re-lock with:`, `missing:`, `set:`, `register:`, `write with:`, `vendor with:`). An error printed under an earlier heading is its first line and `(above)` under a later one; errors no product needs come last, under `no product:`, a heading left out when the graph holds no products. What carries a failure downstream is never listed. The summary line ends it: `1 error · 2 of 7 products up to date`, `3 errors · no products up to date`, or `1 error · no products`; with no errors it is the whole answer, `no errors · 5 products up to date`. A removed `semel.machine.config` is said as the machine's configuration gone, with the command that writes it again: `write with: semel-swift prepare <folder>`. Given a product (`output:/Packages/libModels.a`, `-o Packages/libModels.a`, or relative to the current directory) or a tree product's folder, that product's heading and its errors alone, filtered by the server; a product no error stops says `libModels.a has no errors.`, and a path that is no product is an error naming it. `--verbose` adds the engine's facts under each cause: the node, its ports and how many nodes carry it. In colour at a terminal unless `NO_COLOR` is set |
| `explain <path>` (`why`) | Say why the last settle did what it did to a product (`output:/hello/hello`, `-o hello/hello`, or relative to the current directory): the nodes upstream of it that ran and the ones the cache answered, each with the wires whose values changed for it, down to the pushed files that changed. The record is the last settle's only, kept in memory: a restart forgets it, and `explain` says so |
| `check` | Walk the graph and report every invariant that does not hold — a wire whose endpoint is gone, a product nothing produces, a manifest disagreeing with its folder. Repairs nothing; `reset` is the repair. Ask it of a settled graph (`wait`, or after `build`): a node the engine is still wiring has no wires yet, and the reply says how many nodes were still scheduled |
| `collect` | Delete every object in the store that nothing refers to — no port, no cached build, no artifact snapshot, no archived graph, and no tree or content-root document that a referenced object is — and say how many went and how many stayed. The engine runs the same collection itself at idle, once after launch and then whenever the store has grown by 64 MB; an object younger than a minute is never collected |
| `cache` | List every cached build, largest first: the bytes it alone holds in the store — an object another entry or a pushed file also holds is not its to give back — its cost, its node type and its key, and whether a node of the graph holds values from it or the last settle used it; above them, what the cache holds against its limit and, when the home names a shared cache, where it is, how the connection stands and what it has done (see [A shared cache](#a-shared-cache)); below them, what the last trim evicted |
| `cache limit [<size>]` | Show the cache limit, or set it: a number of bytes, or one with `K`, `M` or `G` after it (`512M`, `20G`), binary units. A setting of this home, kept in `semel.engine.config` beside the graph and read by `semelserv` when it starts — a setting of the engine, so it enters no build's input and no cache key; 10 GB until one is set. After every settle the engine evicts, until the cache is under its limit, the entries with the lowest cost per byte among those the last settle did not use, then among those it did, and never an entry a node of the graph holds values from; it says what it evicted, and the collector gives the bytes back. A limit below what the cache holds evicts at once |
| `cache server <host:port>` / `cache server --none` | Name the shared cache (`semel-cache serve`) this engine reads from and writes to, or none. Kept in `semel.engine.config` as `cache.server` and put in force at once: the engine connects on a thread of its own, and until it has, or while the server is unreachable, every lookup is a local miss. With none the engine is its local cache alone |
| `cache identity <name>` / `cache identity --none` | The name this engine gives the shared cache when it connects, `cache.identity` in `semel.engine.config`: asserted, not authenticated. Changing it connects again under the new name |
| `t` / `tools [prefix] [--platform <p>]` | List the installed tools as config settings, one block per namespace, as this server's plugins found them; a prefix narrows it to namespaces starting with it (`tools clang`). A report only: the machine's half of the configuration is written outside Semel, by `semel-clang` or `semel-swift prepare` |
| `reset [--cache]` | Discard everything derived and rebuild it from the input file system, copying the discarded graph aside first; the cached builds are kept, so the rebuild is a pass of cache lookups, and `--cache` discards those too |

### Session

| Command | Description |
|---------|-------------|
| `base [path]` / `base --forget` | Show or set the external base directory `push`, `build` and `export` read the disk from. A base that is set is remembered in `semel.base` in the Semel home, and the next `semel` starts from it while the directory exists — the banner's `Base:` line says `(remembered)`; otherwise it starts from the current directory. `--forget` removes the file and leaves this session's base as it is |
| `begin` … `commit` | Hold the engine between several pushes so it settles once, on the `commit`, which also waits for that settle. Every `push` already does this for its own files; this is for a script whose tree arrives over several commands. `wait` refuses while a batch is open. The outermost `commit` refuses the whole batch, and puts `input:` back as it was before `begin`, when the batch changed a [locked folder](#locked-folders) without bringing the lock the folder then matches; no batch is open after a refusal |
| `checkpoint [<name>]` | Name the tree `input:` holds — its content root, one hash, `latest` unless a name is given — and print the hash. A checkpoint is a value, not a moment: two checkpoints of one tree are one hash, whenever they were taken, and nothing lists them by time. Kept in the graph's database; every object below it is already in the store, so recording one copies nothing |
| `checkpoints` | Every checkpoint, by name, with the hash it names |
| `restore <name>` | Make `input:` the checkpoint's tree again — files, links and modes pushed where they differ, what the checkpoint lacks removed — in one batch, through the locks like any other, and wait for the settle it causes, which every node downstream answers from the cache |
| `q` / `quit` / `exit` | Exit, stopping the watcher `watch <folder>` started |

Commands can be prefixed with `semel` (e.g. `semel ls`) for scripting.

Given arguments, the binary runs each one as a command line instead of opening the prompt,
and exits non-zero if any command reported an error — including an error a `wait` in this
run reported at settle, printed through the idle-time report rather than an explicit
`errors` (the daemon does not repeat that report across runs, so a bare `push`/`wait`
against a graph already broken the same way prints nothing) — which makes it a build step:

```sh
.build/release/semel 'base /path/to/repo' 'build Packages --into ./out'
```

A scripted run starts from the remembered base as the prompt does, and its own `base`
replaces it and is remembered in turn; a script that means the directory it runs in says
`base .` first.

To build as you save, watch the tree instead. `semel-watch` takes the base and the folders
`build` would take, mirrors them once — one batch that removes with `rm` what `input:`
holds below them and the disk no longer has, and pushes them — and from then on waits for
two quiet seconds after
each burst of saves — an editor's save, a `git checkout`, a generator's output — and runs
one `begin`, a `push` of what changed and an `rm` of what went, `commit`: one settle, and
its summary, per burst. It follows the formula's inputs as `build` does, and with `--into`
exports what is up to date after each settle — after one with errors, the error report's
summary line says what it exported. `--verbose` adds the engine's facts under each error.
What it watches is what `push` would push;
`--only` and `--except` narrow that with the wildcards a for-each takes, and the export
folder and `semel-out` are never pushed. A [locked folder](#locked-folders) is not watched
unless an `--only` names it, and the launch line says which are locked and that
`semel-swift prepare` is how they change; a change to a lock brings its folder with it, so a
re-vendor lands in one batch. A batch the lock refuses at `commit` is reported as the error
it is, and nothing is built or exported from it; the next burst of saves is a batch of its
own. At the prompt, `watch Packages --into ./out` starts
one for the session's base; `unwatch` or `quit` stops it.

```sh
.build/release/semel-watch /path/to/repo Packages --into ./out --except 'Packages/**/Tests/**'
```

To see what a save built without looking at a terminal, run `semel-monitor` beside it. It
subscribes to the engine's events and changes nothing: for each settle that moved a
product or broke one it shows a card at the top right of the screen — `3 products changed,
1 appeared`, up to three names as the error report names them, and `3 computed · 9 from
cache` — and a settle that moved nothing shows nothing. A result card goes after eight
seconds, or stays while the pointer is over it; an error card leads with the first error's
line as the report prints it and stays until clicked or until a later settle gives its
products a value. Five at most are on screen, the older folded into the bottom card. While
a settle runs, one card updates in place — `Building · 12 running · 48 ahead`, the running
nodes by type and name in turn, a bar of how many of the scheduled nodes have started and
the running totals — and becomes the settle's card when it ends, or goes if the settle
moved nothing. The menu bar item, Semel's own glyph of three nodes and two wires, says
whether an engine is running — hollow with none, filled when connected, swept round with
the pending count beside it while a settle runs, red while an error card is held; the
monitor never starts an engine, and reconnects by itself when one comes back — and holds
*Pause notifications*, *Products…* and *Show window*.

*Show window*, or a click on the running card, opens the live window: the nodes running
now with their type, name and how long each has run, the bar and the settle's counts, and
under them the last settle's products, marked as the products window marks them, and its
errors. It is drawn from the events the engine already sends and asks it for nothing.

A click on a card, or *Products…*, opens the products window: `output:` as `ls` lists it,
its folders on the left and the selected folder's products on the right, the ones the
settle touched marked `appeared`, `changed` or `in error`, each with its size, and the
errors in the report's own lines under *Errors*. It reads `output:` again after every
settle while it is open. Select products or a folder and *Export…* asks for a destination
in a save panel and writes them exactly as `export <folder> --into <dir>` does; *Copy
paths* copies their `output:` paths. That is the whole of the monitor's relation to the
disk: it knows nothing of where anyone else exported and offers no *Reveal in Finder*.
`--only <folder>` keeps the cards to the products under that folder of `output:`;
`--print` writes each card as lines on standard output instead, for a script — a running
settle as `running: <headline>`, at most once a second and only when the running nodes
changed — and reads `click`, `products` and `show` on standard input as the clicks a
person would make, writing the window it would open after `window:` or `live:`.

```sh
.build/release/semel-monitor --only App
```

### A shared cache

`semel-cache` keeps cache entries and the objects they reference under a home folder of
its own and answers them over TCP, so that machines building the same sources share their
builds. It is a separate program that links the cache, the transport and the protocol, and
never the engine. Run it on a machine every engine can reach:

```sh
.build/release/semel-cache serve  --home /srv/semel-cache --listen 0.0.0.0:7070 --limit 50G --writers all
.build/release/semel-cache status --home /srv/semel-cache
.build/release/semel-cache purge  --home /srv/semel-cache <key>      # or --all
```

The arguments of `serve` are written to `semel.cache.config` in the home and read from it
at every start, so `serve --home <folder>` alone starts the server as it last ran. Every
client reads; one that asks to write may only under `--writers all` (the default is
`none`). Past `--limit` the server evicts as the engine's own cache does — what the last
requests used is kept, then the cheapest build per byte goes first. `status` prints the
entries and bytes against the limit, and the hits and misses since the server started;
`purge` removes a poisoned entry by its key, or everything, through the running server when
there is one.

Point an engine at it from the prompt — the setting is the home's, kept in
`semel.engine.config` beside the graph, and applied at once:

```
cache server 192.168.1.20:7070
cache identity ci-runner
```

or by writing the file before `semelserv` starts, as a CI machine would:

```
cache.server    192.168.1.20:7070
cache.identity  ci-runner
```

On a local miss the engine asks the shared cache for the entry, fetches the objects it lacks
into its own store — each hashed before it is kept — writes the entry into its local cache
and uses it. Every build it runs itself is queued for the server and written on a thread of
its own, so a slow or stopped server never holds up a settle: the queue keeps at most a
thousand entries or 64 MB of them and drops its oldest past that. Any failure on the way —
the server unreachable, an object gone, a hash that does not verify — is a local miss and
the build runs. A hit whose objects would take longer to fetch than the build took (its
recorded cost against the link's measured round trip and rate, 100 MB/s assumed until a
large object has been fetched) is built instead. While the server is unreachable the engine
asks it nothing, and connects again on its own, a quarter of a second after the first
failure and up to every five seconds after. A server run with `--writers none` serves this
engine's lookups and takes none of its builds.

`cache` heads its list with the shared cache:

```
Shared cache: 192.168.1.20:7070 as ci-runner, connected, read and write.
  Lookups: 412 hits, 3 misses, 0 failed, 12 declined, 0 while down; 58.2 MB fetched (0.4 ms a request).
  Writes: 37 entries sent (4.1 MB), 0 queued, 0 dropped, 0 failed.
```

`hits` were answered by the shared cache, `misses` it had nothing for, `failed` broke on the
way, `declined` were cheaper to build than to fetch, and `while down` were asked of a
connection that was not up. `queued` is what waits to be written, `dropped` what the full
queue let go, and the last failure, when there was one, is said on a line of its own.

### Formulae

A .fmla, or formula file, declaratively describes one or more products and what each product comprises. Formula files describe build graph structure and identity but should avoid containing too much configuration; compiler arguments for example. Such configuration is kept in separate configuration files and referenced from formula files.

A *for-each* makes one wire per file: `{f: <*.c>} "%%f%%.o": …` iterates the paths the pattern matches, sorted, and literal paths may stand beside patterns. `*` and `?` match within one name, so `<src/*.c>` is the `.c` files in `src` and none below it; a `**` segment matches zero or more folders, so `<src/**/*.c>` is every `.c` file at any depth under `src`, `src` itself included, and `<src/**>` every file under it. A wildcard never enters a hidden folder or matches a hidden file; a folder written out before the first wildcard is taken as written. `%%f.0%%` is what the first `*` matched, in the file's own name when a `**` comes before it. The `clang` prelude's `sources:` folder is read with `**`, so `clang.executable(sources: <src>, …)` compiles `src/lib/*.c` too. An `except` clause takes the same kind of items and leaves out every path they match, so the files a folder should not contribute are named rather than all the others:

```
objectFiles: [{f: <*.c> except <lua.c>, <onelua.c>, <ltests.c>} "%%f%%.o": clang.compiled(file: f, settings: settings())]
```

### Building a Swift package

A formula names the package it builds:

```
// semel.fmla, beside Package.swift
include SwiftFormulaConverter(path: <.>).formula
```

`include` here names a node whose output is formula text, effectively pasting it into this formula file, so the included products are the file's
products and the included funcs can be called from further `product` definitions. The packages a package depends on are reached through it. Every node of the build,
dependencies included, reads its settings from the `semel.config` and `semel.machine.config` beside the root. A pushed `Package.swift` that no formula
includes builds nothing, and a settle with no errors says so once, naming the include that would build it.

`semel.machine.config` is the machine's half of those settings, written by `semel-swift prepare` (or `semel-clang` for a C project) and never edited: the tool descriptors, and for every tool that reads the SDK its name or path, its version and build, and `sdkFingerprint` — a hash of every file's path, size and modification time under the SDK. The fingerprint is what makes an SDK that changes under one version and build — an Xcode update that keeps them, a header edited in place — a changed input: `prepare` rewrites the line on every run, the file is pushed (by `semel-watch` when it changes, or by a `push`), and every compile and link reading that namespace runs again without a `reset`. `semel-clang` keeps a file that already holds its namespaces, so after an Xcode update it is `semel-clang <folder> --force`.

The converter builds a package's Swift and C-family targets, their resources into bundles, and the `.xcframework` of a binary target. A macro
target is compiled and linked into an executable, which every compile reaching it loads with `-load-plugin-executable`; swift-syntax, which a
macro links, is an ordinary dependency built from its sources, and a macro is built only in a build for macOS, the Mac the compiler runs it on. The
macros a toolchain or a platform ships, `@Observable` and SwiftData's `@Model`, need nothing: the compiler finds them itself, and their files are
part of the compiler's fingerprint in the cache key. Build-tool plugins are not run; the conversion names them, and each target builds without them.

The following includes multiple packages in the formula:

```
// Packages/semel.fmla
func package(p) = SwiftFormulaConverter(path: p, root: <.>).formula
include package(p: <Timeline>)
include package(p: <Explore>)
```

A package's test targets are built and run when a formula asks, with `tests: 'true'`. Each test target becomes two products: `<Target>.xctest/`, a Mac
test bundle whose code is linked against the package's targets compiled with testing enabled, for `@testable import` (in a debug build the products'
own compiles, as `swift build` enables testing in debug; in a release build a second compile), with every resource bundle
it reads at the bundle's top; and `<Target>.result`, which a `TestBundleRunner` publishes: `ModelsTests.xctest: 412 tests passed.`, or the run's
failure. The run is a node like any other, run again only when the bundle or the data it reads changes, its result cached. What could make
two runs differ is held where it enters the process, at the calls into the OS, by a library Semel builds and inserts into `xctest`
(`libSemelTestConditions.dylib`, launched through `semel-confine`), which replaces those calls through dyld's interposing:

- the wall clock starts at 2026-01-01T00:00:00Z and runs on (`SEMEL_CLOCK_START`), and file times move with it, so a file written in a run
  reads as written at the run's time;
- randomness comes from one seed (`SEMEL_RANDOM_SEED`): `UUID()`, `.random(in:)`, `shuffled()` and CryptoKit's keys give the same values in
  every run;
- Foundation's locale is `en_US`, the time zone UTC, and Swift's hashing unseeded;
- files are confined to the run's sandbox, there is no network, and the system's services are denied but a few that answer from the system
  and the hardware alone (`ToolSandbox.allowedServices`: audio codecs, the video encoder and decoder, backup exclusion, the user's folders,
  certificate trust), so a `UserDefaults` suite lives in memory and goes with the run.

What cannot be held — elapsed time, scheduling, addresses — `scripts/verify-tests.sh` looks for: it runs a bundle again, confined as the node
runs it, with the clock moved, in other time zones and in a German locale, and names any test whose result differs. Only the converted package's tests are built, never a dependency's, and only in a build for
macOS, where `xctest` runs them. Tests that read data outside their resources name the folders with `testData`, each laid in the run's working
folder under the name before the `=`:

```
// Models/semel.fmla: the tests read fixtures/ beside the package through #filePath
func package(p) = SwiftFormulaConverter(path: p, root: <.>, tests: 'true', testData: 'fixtures=input:/Models/fixtures').formula
include package(p: <.>)
```

A folder is written as its path in the input file system, or relative to the build root (`testData: 'fixtures=fixtures'`); several are
comma-separated. `semel-swift prepare` writes the runner's settings, and the string catalog compiler's, for a tree whose root package has test
targets; the formula it writes builds no tests until `tests: 'true'` is added.

#### Which tests are a node

A test belongs in the graph only when its result is a function of its inputs; one that reads the clock, a random number or the machine's
state does not, and runs outside it, in whatever runs tests for the project. Semel decides which test classes are which by reading their code,
not by trusting an annotation. Each test module and the package's targets it reaches are indexed while they compile, and a `TestCallWalker`
walks every call each test class makes, through every module the bundle links, to the calls that leave the project's code.

A test runs with every way to vary held where it enters the process, at the calls into the OS: the wall clock starts at a declared time,
randomness comes from a declared seed (`UUID()`, `.random(in:)`, CryptoKit's keys), the time zone, locale and hashing are fixed, files and the
network are confined, and the system's services are denied but a few. So a call into the SDK counts as pure, and the list Semel ships
(`ShippedTestCalls.swift`) names only what cannot be held: elapsed time, addresses, the host and the process, other programs. It also names
the clock's readers, which `scripts/verify-tests.sh` runs again under a shifted clock. A project adds a list of its own, `testCallList`, only
for code the walk cannot read and the SDK does not hold, such as another package's modules or a binary framework. One line per symbol or prefix,
the most specific line of either list winning, and the project's for a pattern both name:

```
# Models/semel.test-calls: <class> <pattern>  # why
sandboxed GRDB.*                       # databases in the temporary folder
ambient   Analytics.Session.start()    # sends what the host is
pure      usr:c:@F@vendor_checksum     # a C library's function, by its USR
```

```
func package(p) = SwiftFormulaConverter(path: p, root: <.>, tests: 'true', testCallList: 'input:/Models/semel.test-calls').formula
```

A class reaching nothing worse than `clock` is admitted, and the runner runs the admitted classes in one `xctest` run: `ModelsTests.xctest: 287
tests passed, in 38 of 54 classes.` A call into other code that no line matches counts as `ambient`. `<Target>.calls` is the walk's report:
each class's verdict, the call path that decided it, and the calls neither list classifies, as lines to paste into the project's. The walk is
a node too, so it runs again only when the code, a list or Semel's version of the shipped list changes. What it cannot see: a call from the
SDK back into the project's code (an encoder calling `Codable` conformances), and C or Objective-C code, which is not indexed.

### Products that are folders

A product name may contain slashes, so a folder can be a set of products under one name: `product 'Hello.app/Hello'`, `product 'Hello.app/Info.plist'`. When a tool decides the file set itself — an asset catalog compiles to `Assets.car` plus one PNG per icon size — its node puts a *tree* on one port, a manifest of files with their content and modes, and a product named with a trailing `/` publishes every entry of it:

```
product 'Hello.app/' = AssetCatalogCompiler(...).files
```

The files appear once the tree has, the way a wildcard's matches appear once the folder has been read; two products at one path are an error. A folder that collects what several tools wrote takes one tree product, merged first:

```
product 'Hello.app/' = TreeMerger(input: ['assets': assets().files, 'strings': strings().files]).files
```

Files a formula names are put into a tree with `TreeBuilder`, each under its wire's name and with the mode of the file it came from — a linked executable stays executable, a pushed file keeps the mode it was pushed with — so a whole app bundle is one tree product. `include 'apple'` spells it:

```
product 'Hello.app/' = apple.bundle(
    executable: swift.executable(sources: <Sources>, name: 'Hello', settings: settings()),
    name: 'Hello',
    infoPlist: apple.infoPlist(base: <Info.plist>, catalog: <Assets.xcassets>, appIcon: 'AppIcon', settings: settings()),
    pkgInfo: <PkgInfo>,
    resources: apple.resources(catalog: <Assets.xcassets>, appIcon: 'AppIcon', strings: <Resources>, settings: settings())
)
```

### Building an Xcode project

An `.xcodeproj` is converted the way a package is: a formula names it, and the converter — an Apple platform node, not part of the engine — reads the project file and the xcconfig files it names, evaluates the build settings the way Xcode layers them, walks the application target's folders, and emits the formula for its bundle:

```
// semel.fmla, beside IceCubesApp.xcodeproj
include XcodeProjectConverter(path: <IceCubesApp.xcodeproj>, root: <.>, configuration: 'Debug', sdk: 'iphonesimulator').formula
```

Settings a build is given on `xcodebuild`'s command line go in `buildSettings`, as the same `KEY=VALUE` words, over every level of every
target: `XcodeProjectConverter(path: <App.xcodeproj>, root: <.>, configuration: 'Release', sdk: 'iphoneos', buildSettings: 'TESTER_BUILD=YES')`.

With `tests: 'true'`, the test bundles are built too, laid out as Xcode lays them: each unit-test bundle the application hosts in its
`PlugIns/`, linked against its executable, and on the simulator each UI-test bundle in a runner of its own, `<Bundle>-Runner.app`, made
from the platform's `XCTRunner.app`. `xcodebuild test-without-building -xctestrun` runs them from there.

A target's sources are its synchronized folders or the files its sources phase lists; Swift is compiled as one module, and Objective-C, C and C++ through clang a file at a time, each finding headers the way Xcode's header map finds them — every header the project references, by name and as `<Product/Header.h>` — with `GCC_PREFIX_HEADER` forced in, the Swift's `SWIFT_OBJC_INTERFACE_HEADER_NAME` beside them, `HEADER_SEARCH_PATHS`, `USER_HEADER_SEARCH_PATHS` (a `/**` entry recursive) and `FRAMEWORK_SEARCH_PATHS` read as folders of the project, and a file's own `COMPILER_FLAGS` after the target's. The frameworks phase's SDK frameworks and libraries are linked by name, a framework or library in the project's tree as the files it is, and a framework target of a referenced project (`PBXReferenceProxy`) is built from that project — its `MODULEMAP_FILE`, `SWIFT_INCLUDE_PATHS`, install name and versions read — and embedded as a versioned framework where a copy-files phase puts it. A lexer description (`.l`) in a sources phase is run through `lex` and its scanner compiled with the target's sources, a Core Data model compiled by `momc` into the bundle's resources, and a command-line tool of the project that a Mac app's copy-files phase copies is built, signed by itself and copied there. The asset catalogs are compiled with `ASSETCATALOG_COMPILER_APPICON_NAME`, `…_GLOBAL_ACCENT_COLOR_NAME` and `…_WIDGET_BACKGROUND_COLOR_NAME`, which actool names in the plist, and a generated plist takes every `INFOPLIST_KEY_*` setting that is not empty, `…_iPad` and `…_iPhone` as their `~ipad` and `~iphone` keys. FUTURE.md's B-77 lists what each roster project asked for and what is still not read.

### Rust crates in a Swift package

A package whose binary target is a Rust crate's library — an `.xcframework` a script builds with cargo — can have Semel build the crate
instead. A `semel.rust` beside its `Package.swift` says which target, where the crate is, which of its files are sources, and, for a crate
with UniFFI bindings, the binary that generates them and where the generated Swift belongs:

```
binaryTarget=chat_coreFFI
crate=rust
sources=Cargo.toml,Cargo.lock,uniffi.toml,uniffi-bindgen.rs,src/
library=chat_core
bindgen=uniffi-bindgen
bindgenFeatures=bindgen
swiftBindings=Sources/ChatCore/Generated
```

`semel-swift prepare` vendors every crate's dependencies with `cargo vendor --locked` into `Dependencies/Cargo` and locks the folder as it
locks a Swift package. The converter puts a `CargoLibrary` where the binary target's slice would be: cargo, offline and pinned to the lock, builds
the static library for the Rust target of the platform's triple (`aarch64-apple-ios-sim` for an arm64 simulator), and rustc records the sandbox as
`/semel`, so two runs write the same bytes. With `bindgen`, a `UniffiBindgen` runs the crate's own binary on the Mac over the library and
publishes the Swift, which the target holding `swiftBindings` compiles in place of the checked-in copy, and the header and module map the
library carries. Needs a Rust toolchain (`rustup`) with the Apple targets the builds name.

### Dependencies

Semel never fetches anything: every file a build needs has to be inside the input file system, found by one rule. For a tree of Swift packages, the Swift conversion tool puts them there and writes what the build needs:

```sh
.build/release/semel-swift prepare path/to/Packages --platform ios-simulator
cd path/to && semel 'build Packages'        # products land in path/to/semel-out/Packages
```

The report starts with what the build is for, read back from the `semel.config` the build reads:

```
Platform: ios-simulator, SDK iphonesimulator 26.5, target arm64-apple-ios17.0-simulator (semel.config written)
```

`prepare` never overwrites `semel.config` or `semel.fmla`, so the platform is decided once. Without `--platform`, a `semel.config` already there decides it, and the line ends `(from the semel.config already there)`; with neither, it is `macos`. A `--platform` the files already there do not build for stops the run before anything is written, and the error names the file, the platform it holds and the remedy: delete it to write it for the platform asked for, or omit `--platform` to keep it. For a project, the formula's converter carries the platform as its `sdk:`, which a second line names (`Converter: sdk iphonesimulator (semel.fmla written)`) and which `--platform` must agree with too.

Beside each copy, `prepare` writes a lock — `Dependencies/GRDB.swift.semel-lock` — to check in with it. Its `content` line is the Merkle root of the vendored folder as Semel sees it once pushed, and every build compares the two: a dependency that has moved since it was vendored stops the build, naming the expected and the found hash, rather than being quietly rebuilt against. The `version`, `revision` and `origin` lines are recorded and never enforced by a build: which version a copy should be is the package manager's question, and `prepare` is where it is asked. To accept a change, run `prepare` again, or put the found hash on the `content` line. A vendored folder with no lock beside it builds, with a notice saying nothing checks it.

#### Locked folders

A folder is locked when a lock is in `input:` beside it — `Dependencies/GRDB.swift.semel-lock` beside `Dependencies/GRDB.swift`, the rule a build finds a lock by — and the lock is a write barrier. A batch that changes anything below a locked folder (a push, an `rm`, a link) lands only if it also brings the lock the folder then matches, or removes the lock; otherwise the outermost `commit` refuses it whole — every path it touched is put back, and nothing is built from it — and says why:

```
❌ Packages/Dependencies/GRDB.swift is locked, and the batch changes it without a lock it matches: nothing of the batch is committed
  lock: Packages/Dependencies/GRDB.swift.semel-lock
  expected: sha256:9c1f…
  found: sha256:47d0…
  paths: Packages/Dependencies/GRDB.swift/GRDB/Core/Database.swift
  input: as it was before the batch; nothing the batch pushed or removed is there
  re-lock with: semel-swift prepare
```

`input:` is as it was before the batch, and no batch is open. The refusal carries at most fifty of the paths and counts the rest, and the prompt names five and counts every other (`… and 20055 more`), so a whole package pushed against its lock is refused in one reply like any other. Every error the prompt prints starts with ❌.

When the engine holds the tree the lock records — it has accepted the copy as its lock describes it, here or at another path — the refusal also names, after `found:`, what the folder lacks against that tree and what it holds that the tree does not, bounded and counted as the paths are, a folder on one side only named once with a trailing `/`:

```
  not pushed: Packages/Dependencies/Charts/LICENSE
  not in the lock: Packages/Dependencies/Charts/Extra.swift
```

A lock's `content` is a hash `prepare` took of the disk, so a copy the engine has never held as its lock describes it cannot be compared name by name, and the refusal says `not compared: the engine holds no copy of the tree the lock records, …` instead.

A push that reaches a locked folder pushes it whole, from the disk, as `push <folder>` does, and says so first: `push **/*.*` matches no name without a dot, such as Charts' `LICENSE`, and a part of a locked folder can only be refused, so the push prints `Pushing Packages/Dependencies/Charts whole: it is locked` and sends the folder. A file named below a locked folder, and the folder's lock pushed alone, widen the same way; nothing outside the locked folder is added.

A push says what it did once its batch's fate is known. Outside `begin` … `commit` a long push ends `Pushed 20002 files and 1 folder` when its batch commits, and when the barrier refuses it the refusal above is led by `❌ push: 20002 files and 1 folder sent, and none of it committed`. Inside a batch it says `Sent 20002 files and 1 folder, pending the commit`, and `commit` says `Committed.` or prints the refusal. `semel-swift prepare` vendors the folder again and writes its lock with it; removing the lock unlocks the folder.

A push outside `begin` … `commit` is a batch of its own, so `push` and `build` are refused the same way, and `build` then stops with `Not built: the push was refused, and nothing was exported.` A lock that does not parse refuses the batch naming its line: a folder with a broken lock is locked shut, not open. `prepare` writes a copy and its lock together, so a `build` after it pushes both in one batch and lands. That holds for a copy that lost files too — a release that renamed or dropped some: a push that brings a lock `input:` does not hold as the disk has it removes, in the same batch, what `input:` holds below that lock's folder and the disk does not, and says so (`Locked anew: Packages/Dependencies/Charts; with the push, taking out 5 files and 1 folder the copy no longer holds: …`), as `semel-watch` does on a change to a lock. The removal is part of the push's batch: if the barrier refuses it, the push says `sent, and none of it committed`, and the removal is taken back too. That is the one removal a push makes: a push that brings no new lock only adds, below a locked folder or anywhere else. To change vendored code on purpose, take the lock out (`rm` it, and delete it from disk), which is a visible change to review; `prepare` puts the copy back as the lock describes it. `checkpoint` and `restore` go through the barrier too: a restore across a re-vendor brings the old lock back with the old copy.

A second `prepare` touches only what moved. SwiftPM resolves again, and each pin it chose is compared with the lock beside the copy: a copy whose lock records the same version, revision and origin, and whose folder still folds to the lock's `content`, is left as it is with its lock, so its root does not move and nothing built from it rebuilds. A pin that moved is copied and locked again, and so is a copy with no lock, a lock that does not parse, or a copy changed since its lock was written. The report says which, one line per package copied, then a count of the rest:

```
GRDB.swift 6.29.3 → 7.0.0, re-vendored
33 unchanged
```

Comparing costs little beside resolution itself: folding all thirty-four of CodeEdit's copies (808 MB) against their locks takes under two seconds.

## Architecture

```
semel-server/    semelserv — the composition root: registers the toolchains, starts the
                 engine, listens on the socket. One per user.
semel/           semel — the prompt; opens a connection to semelserv and nothing else
  CommandInterpreter/  SemelCLI: the REPL, its command plugins and renderers — the error
                       report's lines are drawn here, from the documents (ErrorReportRenderer)
  Server/              SemelServer: the engine behind one RequestHandler, a session per
                       client, events, and the home's engine settings (semel.engine.config)
  Transport/           SemelTransport: the wire for every client and server — frames over a
                       Unix socket or TCP, the client connection (correlation, streamed
                       replies, pipelining) and the listener with a connection per client
  CacheClient/         SemelCacheClient: the engine's way to a shared cache — SemelCache's
                       RemoteCache over the transport's TCP connection, which SemelServer
                       installs from semel.engine.config
semel-swift/     semel-swift — `prepare`: finds a tree's roots, vendors git dependencies,
                 writes semel.fmla and the two config files (SemelSwiftTool)
semel-clang/     semel-clang — writes semel.machine.config for the clang tools
                 (SemelClangTool)
semel-watch/     semel-watch — watches a tree with FSEvents and, after two quiet seconds,
                 runs the push and rm a person would type, through SemelCLI; one per tree
  Sources/SemelWatch/  SemelWatch: the filter, the coalescer, the batch planner, the loop
semel-monitor/   semel-monitor — subscribes to the engine's events and shows each settle
                 as a card at the top right of the screen; the AppKit shell in App/
  Sources/SemelMonitor/  SemelMonitor: the planner (events in, cards out), the card's
                         words, the clock, the subscription that reopens itself, the
                         products window's model and presenter, the live window's
                         model, the status glyph
semel-cache/     semel-cache — the shared cache: entries and objects under a home folder,
                 answered over TCP; links SemelCache, SemelTransport, SemelProtocol and
                 SemelNodeKit and never the engine
  Sources/SemelCacheServer/  SemelCacheServer: the store (an index in memory over the
                             cache's tables and the object store, written behind the
                             answers in batches), the handlers, semel.cache.config, and the
                             serve, status and purge commands
machine-file/    SemelMachineFile: the one writer of semel.machine.config, for both tools
test-conditions/ libSemelTestConditions.dylib — inserted into xctest, holds a test run's
                 wall clock, file times, randomness and Foundation's locale
```

The packages they link:

```
SemelCore/       The engine
  BuildEngine          Async process loop, batch scheduling, deferred deletion; +Reset, +Versioning
  Cache                The key material a node's inputs make, and the lookup and write around a run
  SQLiteCacheStore     What only the engine asks of the cache's tables: what the input file
                       system holds, which key a node's outputs came from
  GraphSpec            A node's demand for an upstream subgraph, as text; GraphSpecApplier matches it against the graph
  FormulaParser        Reads .fmla text into a graph spec
  ErrorReport          Which failures the graph holds, as documents, at settle and on request
  ProductReach         Which products a failing node stops: the walk down its wires, once per report
  Nodes/
    StaticFile         Raw file content node
    Folder             Directory manifest node
    OutputFile         Publishes a built artifact
    ProjectFinder      Discovers project files
    ProjectBuilder     Orchestrates a full project build
    SettingsLiteral    Settings written into a formula, as a source
    ConfigFilter       Selects one node's settings out of a config file
    ConfigMerger       Lays one set of settings over another: the only place two meet
    TreeBuilder, TreeFile, TreeMerger   Trees of files on a port, and folder products
  Database             GRDB-backed persistence layer
SemelCache/      What a build cache is, for the engine and a cache server alike — never
                 links the engine
  ProcessCacheEntry    A cached build as stored: output values, demanded specs, key material
  CacheKeyMaterial     What a key is taken of, its canonical text and the one hash of it
  CacheKey             The key as a value of its own wherever it leaves a process
  CacheStore           Get and put by key, sizes, the running total
  SQLiteCacheStore     The one implementation of the cache's tables, in the graph's database
                       and in a cache server's index (CacheIndexDatabase)
  CacheEviction        B-148's order — cost per byte, the last use's kept — and the trim
  SharedCache          An engine's client of a shared cache over a RemoteCache: the fetch on a
                       local miss, the population queue, the reconnection, the fetch policy
                       (CacheFetchPolicy) and the figures `cache` shows
SemelNodeKit/    Node-authoring API — no dependency on the engine
  Node                 Protocol for all build steps; wraps a NodeRecord
  NodeDescriptor       The ports a node type declares
  ConfigurationText    key=value per line, the shape settings travel in
  SettingNamespace     Where a node's settings live in a config file
  DataObjectStore      Content-addressed blob store
  TypeRegistry         Deserialises nodes by kind ID
  ToolDiscovery        The tools each toolchain declares, registered under the version found
  ToolRunner           Runs a tool in an isolated sandbox
  ToolSandbox          What a tool is allowed to know about the directory it runs in
  semel-confine        The launcher a confined tool runs under, which keeps the inserted
                       libraries a sandbox profile would strip
  ErrorDocument        What a failing node publishes: the diagnostic, what it belongs to and
                       the remedy, as values a client renders; ErrorCondition, every engine
                       condition a report shows
  SemelPaths           Where the home, database, object store and socket live
SemelProtocol/   The wire protocol between Semel's processes: typed requests and responses
                 for the daemon role (semel and semelserv) and the cache role (an engine
                 and semel-cache), frames, and the connection a client holds. A frame's JSON is
                 capped at 1 MiB, so the replies that grow with the graph — `list`,
                 `remove`, `errors` — stream: several frames for one request, every one
                 but the last carrying flag bit 0, "more follows"
SemelSwift/      Swift toolchain node types
  SwiftCompiler          Compiles .swift → .o + .swiftmodule
  SwiftLinker            Links object files into an executable or library
  SwiftPackageReader     Reads Package.swift manifests
  SwiftFormulaConverter  Turns a package manifest into a formula
  SwiftCallGraph         A module's definitions and calls, read from the index a compile writes
  TestCallWalker         Walks each test class's calls against the project's list; which
                         classes may run as a node, and why the others may not
SemelRust/       Rust toolchain node types
  CargoLibrary           cargo, offline from the vendored crates → a crate's static library
  UniffiBindgen          A crate's UniFFI bindgen → the Swift, the header and the module map
SemelClang/      Clang toolchain node types
  ClangCompiler          Compiles .c/.cpp → .o
  ClangLinker            Links Clang object files
  ClangArchiver          libtool over Clang object files → a static archive
  ClangPreprocessor      Preprocesses headers
  ClangIncludeFinder     Tracks #include dependencies
  LexGenerator           lex over a .l → the scanner as C (.yy.c)
SemelApple/      Apple platform node types — what an app bundle needs beyond code
  AssetCatalogCompiler   actool over .xcassets and .icon folders → Assets.car + icons (a tree)
  StringCatalogCompiler  xcstringstool over an .xcstrings → one .lproj per language (a tree)
  InfoPlistBuilder       Merges base, partial plists and keys; resolves $(VAR)
  CoreDataModelCompiler  momc over an .xcdatamodel(d) → .mom or .momd (a tree)
  XcodeProjectConverter  Turns an .xcodeproj and its xcconfig into a formula for the app and its extensions
  TestBundleRunner       Runs a test bundle with xctest, confined, with its clock, seed, time zone
                         and locale declared
SemelExamples/   Nodes that exist to be read
  LineCounter            One `name: count` line per input wire — the tutorial's reference copy
SemelDatabaseModels/        GRDB schema models (NodeRecord, Wire, OutputPort, …)
```

## License

Released under the [MIT License](LICENSE).

The end-to-end roster builds other people's projects, fetched at test time and never
vendored here, with one exception: `EndToEnd/Fixtures/external/food-truck-mac` carries
four source files of Apple's Food Truck sample with one guard corrected, under Apple's
sample code license, which is beside them.
