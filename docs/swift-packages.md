# Building a Swift package

A formula names the package it builds:

```
// semel.fmla, beside Package.swift
include SwiftFormulaConverter(path: <.>).formula
```

`include` here names a node whose output is formula text, in effect pasting it into this
formula file. The included products are the file's products, and the included funcs can be
called from further `product` definitions. The packages a package depends on are reached
through it.

A pushed `Package.swift` that no formula includes builds nothing. A settle with no errors
says so once, naming the include that would build it.

`semel-swift prepare` writes this formula, the two configuration files below and the
vendored dependencies; see [Dependencies](dependencies.md).

## Several packages

The following includes multiple packages in the formula:

```
// Packages/semel.fmla
func package(p) = SwiftFormulaConverter(path: p, root: <.>).formula
include package(p: <Timeline>)
include package(p: <Explore>)
```

## Settings

Every node of the build, dependencies included, reads its settings from the `semel.config`
and `semel.machine.config` beside the root.

`semel.machine.config` is the machine's half of those settings. It is written by
`semel-swift prepare` (or `semel-clang` for a C project) and never edited. It holds the tool
descriptors and, for every tool that reads the SDK:

- the SDK's name or path, its version and build;
- `sdkFingerprint`, a hash of every file's path, size and modification time under the SDK.

The fingerprint is what makes an SDK that changes under one version and build a changed
input — an Xcode update that keeps them, or a header edited in place. `prepare` rewrites the
line on every run, and the file is pushed, by `semel-watch` when it changes or by a `push`.
Every compile and link reading that namespace then runs again, without a `reset`.

`semel-clang` keeps a file that already holds its namespaces, so after an Xcode update run
`semel-clang <folder> --force`.

## What the converter builds

The converter builds a package's Swift and C-family targets, their resources into bundles,
and the `.xcframework` of a binary target.

**Macros.** A macro target is compiled and linked into an executable, which every compile
reaching it loads with `-load-plugin-executable`. swift-syntax, which a macro links, is an
ordinary dependency built from its sources. A macro is built only in a build for macOS, the
Mac the compiler runs it on.

The macros a toolchain or a platform ships, `@Observable` and SwiftData's `@Model`, need
nothing: the compiler finds them itself, and their files are part of the compiler's
fingerprint in the cache key.

**Build-tool plugins** are not run. The conversion names them, and each target builds without
them.

**Rust.** A binary target that is a Rust crate's library can be built from the crate; see
[Rust crates](rust.md).

**Tests.** With `tests: 'true'`, the package's test targets are built and run as nodes; see
[Tests as nodes](tests.md).
