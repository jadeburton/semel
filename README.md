# Semel
## A build system

[![CI](https://github.com/jadeburton/semel/actions/workflows/swift.yml/badge.svg?branch=main&style=flat-square)](https://github.com/jadeburton/semel/actions/workflows/swift.yml?style=flat-square) [![macOS 13+](https://img.shields.io/badge/macOS-13%2B-0078d7?logo=apple&logoColor=white&style=flat-square)](https://www.apple.com/macos/) [![Swift 5.9](https://img.shields.io/badge/Swift-5.9-F05138?logo=swift&logoColor=white&style=flat-square)](https://swift.org/) [![License: MIT](https://img.shields.io/badge/License-MIT-yellow?style=flat-square)](LICENSE)

Semel is a functional build system that optimizes for incremental build performance and
robustness. It uses aggressive caching together with a fully hermetic, private filesystem
that reduces the chance of corrupt files or versioning issues.

The engine models a build as a persistent directed graph of **nodes** (compilation steps,
file sources, folders) connected by **wires** (data dependencies). All graph state is
persisted in a SQLite database via [GRDB](https://github.com/groue/GRDB.swift). When source
files change, only the affected subgraph is reprocessed.

## Features

- **Swift language, SPM package and Xcode support** — compiles complete Xcode projects and
  SPM packages
- **Efficient, incremental builds** — content-addressed caching means unchanged nodes are
  never reprocessed
- **Powerful caching** — nothing is done twice. Semel: Latin for once.
- **Full hermeticity** — every tool is locked to an exact configured version, and every
  source file and dependency resides within the private filesystem
- **Interactive CLI** — inspect and drive builds from a shell-like prompt, which scripts can
  drive too
- **Persistent graph** — the build graph survives restarts; the engine resumes from the last
  known state
- **Extensible** — write your own node types and use them in the graph
- **Intuitive language** — a declarative language for describing build artifacts
- **Concurrent processing** — node inputs are read and computed in parallel
- **Clang support** — compiles C/C++ with full header dependency tracking (limited for now:
  the focus is on Swift)
- **Rust crates** — a Swift package's Rust library and its UniFFI bindings, built by cargo
  offline from vendored crates
- **Tests as nodes** — a package's tests built, run and cached like a compile
- **A shared cache** — several machines, or several agents' engines on one, share their
  builds

## Requirements

- macOS 13 or later
- Swift 5.9 or later
- Xcode 26.6+ recommended
- A Rust toolchain (`rustup`), only to build Rust crates

## Installing

```sh
git clone <repo-url>
cd semel
scripts/install.sh
```

`scripts/install.sh` builds Semel for release and links its programs into `~/.local/bin`,
so `semel` runs from any directory. If that folder is not on your `PATH`, the script prints
the line to add to your shell profile. `--prefix /usr/local` links into `/usr/local/bin`
instead.

The links point into the build, so a later `scripts/build.sh -c release` updates every
program in place. Each program finds its companions beside its own executable, so keep them together.

## Quick start

Prepare a tree of Swift packages, then build it:

```sh
semel-swift prepare path/to/Packages --platform ios-simulator
cd path/to && semel 'build Packages'        # products land in path/to/semel-out/Packages
```

`semel` with no arguments opens an interactive prompt; `help` lists the commands. The first
`semel` starts the engine, `semelserv`, and leaves it running for the next; `semel stop`
ends it.

```
build Packages     # push, wait for the build to settle, report errors, export
errors             # what is in error, and why
explain <product>  # why the last build did what it did to a product
watch Packages     # build again whenever a file is saved
```

Given arguments, `semel` runs each as a command and exits non-zero on any error, which makes
it a build step in a script or CI.

## The programs

| Program | What it does |
|---|---|
| `semel` | The prompt, and the command-line client — [commands](docs/commands.md) |
| `semelserv` | The engine: holds the graph and does the work. `semel` starts it |
| `semel-swift` | Prepares a Swift package or Xcode project: vendors dependencies, writes the formula and config — [dependencies](docs/dependencies.md) |
| `semel-clang` | Writes the machine configuration for a C/C++ source folder |
| `semel-watch` | Pushes a tree into the engine as you save — [watching](docs/watch-and-monitor.md) |
| `semel-monitor` | Shows at the top right of the screen what each build did — [monitor](docs/watch-and-monitor.md#semel-monitor) |
| `semel-cache` | A cache server several engines share — [shared cache](docs/shared-cache.md) |

The build also places what the test runner uses: `semel-confine`, the launcher a confined
tool runs under, and `libSemelTestConditions.dylib`, which holds a test run's clock,
randomness, file times and locale; and `semel-clang-scan`, which runs clang's dependency
scanner for a build with explicit modules.

## How a build is described

A build is described by a **formula** (`.fmla`): products, and the nodes that make them,
written declaratively. Settings live apart from it, in `semel.config` and the machine's
`semel.machine.config`.

For a Swift package or an Xcode project, you rarely write a formula yourself. The formula
includes a converter that reads `Package.swift` or the `.xcodeproj`:

```
// semel.fmla, beside Package.swift
include SwiftFormulaConverter(path: <.>).formula
```

Semel never fetches anything. Dependencies are vendored into the tree by
`semel-swift prepare`, each with a lock that every build checks.

## Documentation

**Using Semel**

- [The prompt and its commands](docs/commands.md) — every command, paths, the engine's home
  and environment, scripting
- [Building as you save](docs/watch-and-monitor.md) — `semel-watch` and `semel-monitor`
- [A shared cache](docs/shared-cache.md) — running `semel-cache` and pointing engines at it

**Describing builds**

- [Formulae](docs/formulae.md) — for-each, wildcards, products that are folders
- [Building a Swift package](docs/swift-packages.md) — the converter, settings, macros
- [Building an Xcode project](docs/xcode-projects.md) — what the converter reads
- [Rust crates in a Swift package](docs/rust.md) — cargo and UniFFI
- [Tests as nodes](docs/tests.md) — how runs are held still, and which tests qualify
- [Dependencies](docs/dependencies.md) — vendoring, locks and locked folders

**Changing Semel**

- [The tutorial](docs/tutorial/first-node.md) (work in progress) — build something, watch
  the cache, write a node
- [Nodes and wires](docs/tutorial/nodes-and-wires.md) (work in progress) — the model it all
  rests on
- [Architecture](docs/architecture.md) — the programs and packages, and what each holds
- [AGENTS.md](AGENTS.md) — building, testing, conventions and invariants
- [CI](docs/ci.md)

## License

Released under the [MIT License](LICENSE).

The end-to-end roster builds other people's projects, fetched at test time and never
vendored here, with one exception: `EndToEnd/Fixtures/external/food-truck-mac` carries four
source files of Apple's Food Truck sample with one guard corrected, under Apple's sample code
license, which is beside them.
