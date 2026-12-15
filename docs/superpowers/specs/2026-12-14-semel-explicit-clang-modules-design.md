# Explicit clang modules — design

2026-12-14. Status: proposed, for the owner's review. Issue #276.

## Goal

An Objective-C source compiled with `modules=true` builds every clang module it imports,
implicitly, twice — once in `ClangPreprocessor`, once in `ClangCompiler` — into a module
cache inside each run's sandbox (`ClangLanguageFeatures.moduleCachePath`). The cache cannot
be shared, by design (B-49): a cache outside the sandbox is a writable folder every run
reads. That is fine for a source importing a few modules and ruinous for an application
whose Objective-C imports its own generated `<Module>-Swift.h`: that header `@import`s every
package module the target's Swift uses, each of those imports its own dependencies, and one
`#import` reaches most of the workspace. In a large app with ~400 modules on the search
path, one `.m` took about 18 minutes, and a target has dozens.

The fix is explicit modules: build each module once, as a node of its own, and hand the
`.pcm` to every compile that imports it, with `-fno-implicit-modules` and
`-fmodule-file=<Name>=<path>`. A target's compile time then grows with modules plus sources,
not with their product.

## Decided (the owner, before this document)

1. **Process.** This design first; then one pull request per milestone.
2. **A module is keyed on its importer's settings.** Which modules a source needs, and the
   command each is built with, come from clang's dependency scanner — the scan Xcode's
   explicit-module build runs — so a module is built under the importer's defines, target,
   language and ARC, exactly as the implicit build builds it today. A module imported under
   two configurations is two nodes; targets that share settings share module nodes.

## What the code does today

- `ClangLanguageFeatures.arguments(forLanguage:)` gives an Objective-C source `-fmodules
  -fmodules-cache-path=.semel-derived/clang-module-cache` and, in the preprocessor,
  `-fmodule-name=<target>` so the target's own headers stay text.
- `ClangPreprocessor` (kind 17, version 12) places everything it may read: the walked header
  folders (`headerFolders` → `headerFolderTrees` → `headerInputFiles`, B-135), the trees on
  `quoteHeaderTrees`, `headerTrees`, `frameworkTrees` and `moduleTrees`, the prefix header.
  Its `-E` output keeps `@import A;` and writes `#pragma clang module import Foundation`
  for an `#import` of a module's header, so the compiler loads the modules again.
- `ClangCompiler` (kind 19, version 7) is wired to the same `frameworkTrees` and
  `moduleTrees`, and passes the preprocessor's `defines` to a source that loads modules,
  because the module it rebuilds must see the importer's macros (B-77 item 4: nanopb's
  `pb_release` exists only under GoogleDataTransport's `PB_ENABLE_MALLOC`).
- `ClangModuleTrees` merges the `moduleTrees` wires under `modules/` and makes each folder
  holding a `module.modulemap` an `-I`. A package's C target contributes its headers and map
  (`ModuleMapWriter` when it has none); a Swift target contributes its `<Module>-Swift.h` and
  the umbrella map over it (`SwiftFormulaConverter.objectiveCInterfaceTree`).
- `SwiftCompiler` keeps its own implicit cache in the sandbox (`swift-module-cache`); making
  that explicit is B-160 (FUTURE.md), which this design leaves to its milestone 3.

## What Xcode 27.2 does (measured on this machine)

Apple clang 21.0.0 (clang-2100.4.1.1), the macOS 27.2 SDK. A scratch fixture: modules C, B,
A (A imports B imports C, C imports Foundation; A's header branches on `FEATURE_X`) and a
`main.m` with `@import A;` and `#import <Foundation/Foundation.h>`, laid out twice in two
folders.

1. **There is no `clang-scan-deps` binary.** `xcrun --find clang-scan-deps` fails; the
   toolchain's `usr/bin` has none. The scanner ships inside the toolchain's
   `libclang.dylib` as its C API, `clang_experimental_DependencyScanner*` and
   `clang_experimental_DepGraph*` — the API Xcode's build system calls in-process. It gives
   the full graph `-format experimental-full` would: per module its name, context hash,
   module map, file dependencies, module dependencies and complete `-cc1` command; per
   source its direct module imports and its own command. `clang -cc1depscan` exists but
   is the compilation-caching scanner, not a module graph.
2. **The scan is cheap.** `main.m` reaches 34 modules (A, B, C and Foundation's closure);
   the scan takes 0.27 s. It accepts the preprocessor's own `-E` command line and reports
   the same contexts as for `-c`.
3. **Building is cheap; repeating it is what costs.** The 34 modules built one after
   another with `clang -cc1` take 0.8 s in total (Foundation 0.09 s); an implicit `-E` that
   builds the same 34 into a fresh cache takes 0.63 s. Today every source pays that, twice,
   and places every module's trees in two sandboxes to do it.
4. **clang's context hash cannot be a key.** The same files in two folders give different
   hashes for every module, Darwin and Foundation included, with the scanner's
   working-directory optimisation on or off. Semel keys on the command it relativises
   instead (below).
5. **Defines reach every module; unused search paths do not.** With `-DFEATURE_X` every
   module's context changes, SDK modules included: Foundation's command carries `-D
   FEATURE_X`. Header search paths a module does not use are pruned from its command:
   Foundation's has no `-I modules/…`. So an SDK module is shared by every importer with
   the same target, SDK, language options and defines, whatever its search paths.
6. **Relativised, with `-fmodule-file-home-is-cwd`, a `.pcm` is the same bytes anywhere.**
   With the scanner's absolute paths under the folder made relative, built in each folder:
   27 of the 34 `.pcm` files differ between the two folders, and each names its folder (a
   dependency's `.pcm` is recorded by absolute path, and the signatures follow). Add
   `-fmodule-file-home-is-cwd`: all 34 are byte-identical, none names a folder, and they
   stay identical when the headers in one folder are given other modification times. No
   timestamp is recorded; `-fno-pch-timestamp` and
   `-fmodules-validate-once-per-build-session` are not needed.
7. **A consumer needs only the `.pcm` files.** The `.p` from an explicit `-E`, compiled in a
   third folder that holds nothing but the `.p` and the 34 `.pcm` files — no header, no
   module map — compiles. Only the direct imports need `-fmodule-file=`; the rest are found
   at the relative paths their importers recorded. Without `-g` the object is the
   implicit build's bytes; with `-g -fdebug-compilation-dir=/semel` it differs from the
   implicit build's (2,680 bytes against 2,872; cause not examined) and is identical across
   folders.
8. **What a consumer must match.** Loading a `.pcm` under another deployment target, or
   without ARC, is a hard error (`configuration mismatch`). Loading it without the define
   it was built with is silent and gives the same object: the compiler, reading
   preprocessed text, no longer needs `defines` once the modules are built for it.
9. **Explicit and implicit do not mix.** Package `.pcm` files built with Foundation in an
   implicit cache, loaded beside an implicit cache: `module '_DarwinFoundation1' is defined
   in both …`, and clang crashed (segmentation fault) building C. A compile is explicit
   for every module it imports or for none. Milestone 1 therefore builds SDK modules too
   (the issue's ordering put them in milestone 2; see below).
10. **Swift's side has a scanner binary.** `swiftc -scan-dependencies` on a file with
    `import A` takes 0.5 s and reports clang modules with their commands in the Swift
    importer's context, whose hash differs from the Objective-C one: Swift's importer
    needs `.pcm` files of its own.

## The graph

The difficulty is Semel's, not clang's. Which modules a source needs is known only when it
is scanned, so the module nodes must be demanded at process time, on a dynamic port. A
demand is a spec tree (B-115), and a module build reads files that reached the importer on
its static wires — `modules_P()`'s tree, the `<Module>-Swift.h` a Swift compile wrote —
whose specs the importer does not know: it holds their values, not the trees that made
them. `ClangIncludeFinder` and the header-folder walk get away with `.staticFile(at:)`
because every file they name was pushed; a module's files mostly were not. Nor can the
formula name the module nodes, because the converter does not know what a source imports.

### Milestone 0: a demand may name the source of the demander's own wire

One engine addition, in SemelNodeKit and SemelCore:

- `ProcessInput` tells a node, per static port and wire, a spec leaf for that wire's source:
  `input.source(ofWire: "P", onPort: ClangPreprocessor.moduleTrees) -> GraphSpecNode`.
- The leaf says *"what feeds my port X, wire W"*, never the source's identity. The applier
  resolves it against the demander's wires when it applies the demand; the identity of the
  tree above it is then exactly the identity the full spec would have had, because an
  identity is taken over its sources' identities (B-115). Two demanders wired to one
  source demand one node.
- Stored by role and not by identity because a cache entry's demands are replayed on a
  hit, and a hit matches wire *values*: another graph with equal values may have other
  source nodes. `GraphSpecTable` gains the leaf as a row kind of its own; a leaf naming a
  port or wire the demander does not have is an error naming both.

**The invariant (the owner's first requirement).** A node's output is never influenced by
the graph's structure except through its inputs, and everything it reads is in its cache
key. The leaf lets a node *name* a structural position; it must never let the node *see*
one. So:

- The leaf is opaque to the demander: it can be placed in a demanded spec and nothing
  else. No identity, node id, kind, name, path or property of the source is readable from
  it, and it has no textual form a node could parse or compare.
- What a demand returns reaches the demander only as wire values on its dynamic port,
  which are in its key like every other input wire. Nothing about how the leaf was
  resolved — which node, how many demanders share it — is visible to any node.
- A demanded node's properties are made only from the demander's keyed inputs (for
  milestone 1: the scan's fields), never from anything the applier learned while
  resolving.

Tests that hold milestone 0 to it:

- Two graphs whose demanders see equal input values, where the wires come from sources of
  different kinds and shapes, give byte-identical outputs and the same cache keys; the
  second build is a cache hit.
- A cached entry replayed in a graph with other source nodes resolves its leaves to that
  graph's sources, and gives what a cold run there gives.
- The leaf type exposes no accessor beyond being placed in a spec (checked by its public
  API surface, as `SpecTextScanTests` checks for text between components).

Nothing else changes, and no node uses it until milestone 1.

### `ClangModuleScan`, a typed value

What a scan publishes (a `TypeRegistry` value with a kind, encoded as `TreeManifest` is):

- `imports`: the modules the source imports directly, by name.
- `modules`: each module the source reaches, in dependency order: `name`;
  `arguments`, the canonical `-cc1` command (below); `dependencies`, by name; `inputFiles`,
  the sandbox-relative paths of the files it reads; and nothing for the files it reads from
  the SDK and the toolchain, which are machine facts in the key.
- `textualFiles`: the files the source itself reads as text.

Never text between components: the preprocessor reads fields, not a listing.

### `ClangModuleScanner` (kind 62)

- **Demanded** by `ClangPreprocessor` once its headers are all in, on a new dynamic port
  `moduleScan`, one wire. Its inputs are the preprocessor's own: every static wire by the
  milestone-0 leaf, every header the walk or the include finder found as `.staticFile(at:)`
  — the specs the preprocessor already demanded. One scanner per source.
- **Runs** the command line the preprocessor runs implicitly — one function builds it for
  both — without the cache path, through `semel-clang-scan`, a small helper shipped with
  Semel as `semel-confine` is (`ShippedBinary`). The helper loads the `libclang.dylib`
  beside the discovered `clang`, scans in the sandbox like any tool, relativises every path
  below its working directory, answers the scanner's output callback with
  `explicit-modules/<Name>.pcm` for every module, and fails, naming the path, on any
  absolute path that is neither the SDK's nor the toolchain's. A helper process rather
  than libclang loaded into `semelserv` (as `SwiftCompilerCallGraph` loads libIndexStore):
  the scanner is an experimental API, and a crash in it should fail one node, not the
  server.
- **Publishes** `scan` (a `ClangModuleScan`), `errorLog` and `infoLog`. A failed scan is an
  `ErrorDocument` whose subject is the source, the scanner's diagnostics in it.
- **Key**: its inputs, clang's fingerprint, the fingerprint of the `libclang.dylib` it loaded
  (a machine fact of `toolBinaryCacheKeyMaterial`'s kind, as `indexStore=` is for
  `callGraph`), the helper's bytes, and the SDK's fingerprint.

The canonical `arguments` of a module are clang's, with four changes made by the helper:
paths below the sandbox made relative; `-o` and every `-fmodule-file=` naming
`explicit-modules/<Name>.pcm`; `-fmodule-file-home-is-cwd` added;
`-fdebug-compilation-dir` and `-fcoverage-compilation-dir` set to `/semel`
(`ToolSandbox.canonicalRootName`). Everything else clang put there stays.

### `ClangModuleBuilder` (kind 63)

One module under one command. Demanded by the preprocessor, from the scan:

```
ClangModuleBuilder(
    module:        'A'
    arguments:     '["-cc1", … "-fmodule-file=B=explicit-modules/B.pcm", …]'   // canonical, JSON
    toolDescriptor.name / .version / .platform / .architecture: …            // the importer's clang
    sdkPath:       '/Applications/Xcode.app/…/MacOSX.sdk'
    sdkFingerprint: …                                                         // the importer's machine line
    files:   ['modules': ClangModuleFiles(under: 'modules', paths: '[…]',
                                          tree: <source of the importer's moduleTrees wire 'P'>).files,
              'input:/…/Shared.h': StaticFile(path: 'input:/…/Shared.h').output]
    modules: ['B': ClangModuleBuilder(module: 'B', …).closure]
) → module (B.pcm), closure, errorLog, infoLog
```

- It runs `clang <arguments>` in a sandbox holding its files at the paths the importer had
  them, and the `closure` of each dependency, and publishes the `.pcm` on `module`.
  `closure` is a tree of `explicit-modules/<Name>.pcm` for the module and every module
  below it, merged from its dependencies' closures; two different files at one name — one
  module in two contexts under one importer — is an error naming both. Its importers then
  wire only their direct imports, where a consumer of ~400 modules would otherwise hold a
  wire per module.
- The command, the tool and the SDK are properties, not a configuration wire. The
  importer's configuration carries per-target literals (`moduleName`, `headerMapProduct`),
  so a builder wired to it would be one node per target for every module, SDK ones
  included. As properties, two targets whose scans give one command for a module demand
  one node. The tool's identity and `sdkPath` give the key what `clangToolCacheKeyMaterial`
  gives every clang node today — the binary's fingerprint and the SDK's — from the
  properties instead of a wire. `sdkFingerprint` is the importer's machine line, so a
  changed SDK makes a new builder rather than waking an old one: the machine fact is
  declared twice, as AGENTS.md asks.
- An SDK module's builder has no file wires at all: its identity is its command, tool and
  SDK, the same for every importer in the build.
- Before publishing, the builder fails if the `.pcm` names its sandbox
  (`ToolSandbox.names(sandboxPath:in:)`), rather than publish what the roster would catch.

### `ClangModuleFiles` (kind 64)

The files one module reads out of one of the importer's trees, placed where the importer
placed them: `under` (`modules`, `frameworks`, a `headerTrees` key), `paths` (a JSON list,
as `TreeBuilder.links` is), and `tree`, by the milestone-0 leaf. It publishes the subset as
a tree; `cachesOutputs: false`, as `TreeFile`. Without it a builder would be wired to a
product's whole tree, and an edit to one module of the product would rebuild every module
of it; with it, a builder wakes only when a file it reads changes.

### The preprocessor's passes

With `explicitModules=true` and a source that loads modules:

1. The header walk, as today, until every header is wired.
2. Demand the scanner; publish "waiting for inputs" as the walk does.
3. With the scan in: demand a builder for each direct import on the new dynamic port
   `precompiledModules`, wire named by module; the dependencies' builders are inside those
   specs, folded once per identity by `GraphSpecTable` (B-121).
4. With every closure in: place them, run `clang -E` with `-fno-implicit-modules` and
   `-fmodule-file=<Name>=explicit-modules/<Name>.pcm` for each direct import, and no
   `-fmodules-cache-path`. Publish the `.p` as today and, on the new output port
   `precompiledModules`, the merged closures.

`ownModuleAsText` and `ClangAuditedRegions` apply to the text as they do now. A file the
preprocessor makes itself rather than receives — the header map's links under
`header-map/` — has no source to name; a module reading one fails naming it
(`ISSUE:` until a project needs it; the target's own headers, the only ones the header
map serves, stay text under `-fmodule-name`).

### The compiler

`ClangCompiler` gains a static port, `.optional(precompiledModules)`, which the converters
wire from the preprocessor's port of the same name. A tree there — empty or not — means
explicit: the compiler places it and passes `-fno-implicit-modules` with a
`-fmodule-file=<Name>=<path>` for every module in it — a file to load if the text imports
that module — and no cache path and no `-D`. The empty file there
(the preprocessor's value when implicit, as `callGraph` publishes the empty file when not
asked) means today's command, unchanged.

### The setting

`explicitModules` (`true`/`false`), in `clang.preprocessor`, read with `modules` by
`ClangLanguageFeatures`. Off by default until milestone 4, which makes absent mean on. A
project setting in `semel.config`, not a literal, so a project can turn it off.

## Hermeticity and determinism

- **No sandbox path on a command line.** The scanner runs where the preprocessor would, its
  helper writes no absolute path below its working directory into what it publishes, and
  every module command is relative but for the SDK and the toolchain, as `-isysroot` and
  `-resource-dir` already are.
- **Byte-identical `.pcm` files.** Finding 6 is the basis: relative paths plus
  `-fmodule-file-home-is-cwd`. Each builder also checks its `.pcm` for the sandbox path.
  The roster's four builds — two in one copy, one at a second mount, one under a perturbed
  `TMPDIR`, directory, locale and time zone — compare every product, and so every object
  compiled against the `.pcm` files.
- **Objects.** With `-g` an object compiled explicitly is not the implicit build's bytes
  (finding 7). Each mode is deterministic on its own; turning the setting on changes
  objects once, which a cold build shows and no comparison is asked to hide.
- **What a consumer reads.** A compile reads its `.p` and the `.pcm` files, and the SDK
  headers clang validates (`-fmodules-validate-system-headers`), which the SDK fingerprint
  covers.

## Cache keys and configurations

| Node | Key beyond kind, version, properties and wire values |
|---|---|
| `ClangModuleScanner` | clang's and libclang's fingerprints, the helper's bytes, the SDK's fingerprint |
| `ClangModuleBuilder` | clang's fingerprint and the SDK's, from its properties |
| `ClangModuleFiles` | none (not cached) |

A module's node identity is its canonical command plus the identities of the trees its
files come from. Debug and Release differ in `-D` and `-O` (the preprocessor passes
`-O<level>`), so each module is two nodes; so is a module imported by an iOS target and a
macOS one (triple, SDK). Every `.m` of a target shares the target's preprocessor wiring,
so they demand the same builders: the build count is independent of the number of sources.

## How the pieces of today change

| Piece | Implicit (unchanged) | Explicit |
|---|---|---|
| `ClangLanguageFeatures` | `-fmodules -fmodules-cache-path=…` | `-fmodules -fno-implicit-modules` + `-fmodule-file=`s |
| `ClangModuleTrees` | placed and `-I` in both stages | placed and `-I` in the preprocessor and the scan; read by builders through `ClangModuleFiles`; not needed by the compiler |
| compiler `defines` (B-77 item 4) | passed to a source that loads modules | not passed: the builder built the modules under the preprocessor's defines |
| compiler `moduleTrees`, `frameworkTrees` | placed | still wired, not placed; milestone 4 stops the converters wiring them, which takes them out of the compile's key |
| `#pragma clang module import` in `.p` | the compiler rebuilds the module | the compiler loads the `.pcm` the preprocessor used |

Unchanged: B-55's residual 11 — a macro that names itself expands again when the compiler
re-imports its module into text already expanded. Explicit modules import the same
macros.

## Milestones

| M | Scope | Depends on |
|---|---|---|
| 0 | Engine: a demand may name the source of the demander's own wire | — |
| 1 | Objective-C compiles (preprocessor + compiler): scanner, builder, every module the scan names, behind `explicitModules` | 0 |
| 2 | SDK modules shared across the build's targets and configurations: properties that do not change a `.pcm` kept out of their identity | 1 |
| 3 | Swift's clang importer consumes `.pcm` files built for its context (`-Xcc -fmodule-file=`) | 1 |
| 4 | On by default once every roster project builds byte-identically with it | 1–3 |

The owner's milestone 1 was package modules only and milestone 2 the SDK's. Finding 9 puts
both in milestone 1: an explicit compile admits no implicit module. Milestone 2 keeps the
SDK's own purpose — one build per SDK module across targets, configurations and machines —
which milestone 1 reaches only where the commands are equal.

**Milestone 0.** `ProcessInput.source(ofWire:onPort:)`, the leaf, its resolution in the
applier, its row in `GraphSpecTable`. Tests: a demand through the leaf makes the node a
fully spelled demand makes (one identity); a cached demand replayed in a second graph wires
to that graph's sources; a leaf naming an unwired port is an error naming it.

**Milestone 1.** Kinds 62–65 (the next free numbers when it lands): the scanner, the
builder, `ClangModuleFiles`, `ClangModuleScan`. `semel-clang-scan` built and shipped beside
`semel-confine`. `ClangPreprocessor` 13 (ports, demands, command), `ClangCompiler` 8 (port,
command). The converters wire the compiler's new port — `SwiftFormulaConverter` (package
C-family targets), `XcodeProjectConverter` through `AppleTargetEmitter`, the hand-written
`HelloApp` formula — and are bumped for the formula text. Tests:

- Unit: the canonical arguments from a recorded scan (relative, `-o` and `-fmodule-file=`
  renamed, `-fmodule-file-home-is-cwd`, `/semel`); the builder's command line and its
  refusal of a `.pcm` naming the sandbox; the preprocessor's and the compiler's explicit
  command lines (`-fno-implicit-modules`, one `-fmodule-file=` per direct import, no cache
  path, no `-D` in the compiler); a module scanned under two define sets is two builder
  identities, under one set from two sources one; the implicit command lines unchanged.
- Integration fixture `EndToEnd/Fixtures/swift/ModuleChainApp`: an Xcode project whose
  application target has Swift and several `.m` files importing `ModuleChainApp-Swift.h`,
  which reaches a local package's chain A → B → C (Swift targets with `@objc` API, and a C
  one at the bottom), built with `explicitModules=true`. It asserts each of A, B, C and
  Foundation is built by one node per configuration; that adding `.m` files adds no
  builder (the count is independent of N); and that a second cold build in a fresh home
  gives the same `.pcm` bytes. Built by the roster four times, bytes compared.
- The roster's Objective-C projects (`swiftCPackage`, `swiftHelloApp`, `sequelAce`,
  `netNewsWireMac`, `codeEdit`) built with the setting on, before the pull request, in its
  Testing section.

**Milestone 2.** Measure first: how many SDK module nodes the roster and the large app
make, against how many distinct `.pcm` bytes. Then take out of an SDK module's identity the
options clang leaves out of its own context — warnings — so two targets differing only in
those share it, and test that. Sharing SDK module entries between machines whose Xcode
sits at different paths is out of scope: FUTURE.md's "sharing between machines" item.

*Measured (2026-12-14, Xcode 27.2, clang-2100.4.1.1).* One cold build of each project with
`explicitModules=true`, counting the `ClangModuleBuilder` nodes with no file wire (the
SDK's) against the distinct `.pcm` objects they published:

| Project | SDK builders | SDK module names | Distinct SDK `.pcm` | What separates two builders of one module |
|---|---|---|---|---|
| `ModuleChainApp` | 62 | 31 | 62 | `-D SWIFT_PACKAGE=1` (the package's targets against the app) |
| `swiftCPackage` | 31 | 31 | 31 | — |
| `netNewsWireMac` | 130 | 51 | 130 | defines only: `DEBUG=1`, `SWIFT_PACKAGE=1`, `SKIP_APP_GROUP_ACCESS=1`, a vendored library's four |
| `codeEdit` | 49 | 49 | 49 | — |

No two SDK builders published the same bytes: every split milestone 1 makes is one clang
makes too. And the warnings this milestone was to take out are not there to take: the
scanner already leaves `-W…` out of a system module's command (libclang's system-warnings
optimisation, on by default; not under `-Wsystem-headers`), so a builder is neither keyed
on them nor given them. What else an importer's flags put into an SDK module's command, and
whether it moves the bytes, built for Foundation's closure of 31 modules from one source
scanned with and without each flag:

| Flag on the importer | In the SDK modules' commands | `.pcm` that differ |
|---|---|---|
| `-Wall -Wextra -Wshadow -Wno-unused-parameter`, `-Werror -Wall` | no | 0 of 31 |
| the same appended to each module's `-cc1` by hand | (forced) | 31 of 31 |
| `-g`, `-fno-color-diagnostics` | no | 0 of 31 |
| `-ferror-limit=5`, `-fmessage-length=80`, `-fcolor-diagnostics`, `-fdiagnostics-show-note-include-stack`, `-fmacro-backtrace-limit=0`, `-ftemplate-backtrace-limit=0`, `-fdiagnostics-parseable-fixits`, `-fno-diagnostics-show-option`, `-pedantic` | yes | 31 of 31 each |
| `-DFEATURE_X=1`, `-Os` | yes | 31 of 31 each |

A `.pcm` records its diagnostic options, so every option the scanner keeps moves its bytes,
and stays in the builder's identity. Nothing leaves it in this milestone. Two notes for
later: clang's `-fmodules-skip-diagnostic-options` stops it recording them — with it the
diagnostic-presentation flags above give 0 of 31 different, `-pedantic` still 31 — but no
project in the roster varies those between targets, so it would share nothing today; and
the large app with ~400 modules, which motivated this milestone, is not in the roster and
was not measured here. `ClangModuleChainTests` holds the warnings' sharing: two warning sets
give Foundation one builder and the same bytes, and the package's own module two.

**Milestone 3.** A Swift-side scan (`swiftc -scan-dependencies`, a tool run like any other)
and builders for the Swift importer's context; `SwiftCompiler` passes `-Xcc
-fno-implicit-modules -Xcc -fmodule-file=…`. Tests as milestone 1's, on the Swift compile.

Measured first (open question 3), on Xcode 27.2 with a scratch module importing clang
modules B → C and Foundation:

11. **The SDK's Swift modules are not built from their interfaces.** An implicit compile
    with its module cache in the sandbox writes there only forwarding modules — a few lines
    of YAML each — that point into the toolchain's `prebuilt-modules/27.2`, which holds
    every Swift module of the SDK, for the Mac and for each simulator; it builds 36 clang
    modules beside them (1.6–3.4 s).
12. **With those, swiftc takes explicit clang modules cleanly.** The scan's 36 clang
    modules built from its commands (`swift-frontend -emit-pcm`, 2.7 s one after another),
    and the compile given `-Xcc -fno-implicit-modules` and a `-Xcc -fmodule-file=` for every
    one of them — the source's own imports are not enough: the standard library needs
    `SwiftShims` — compiles in 0.2 s and leaves no `.pcm` in its module cache, for the Mac
    and for the iOS simulator. With the scanner's paths made relative and
    `-fmodule-file-home-is-cwd`, every `.pcm` and the object are the same bytes in two
    folders. The object differs from the implicit build's only in `__swift_modhash`, which
    hashes the importer's options. No `.pcm` appeared in the user's clang module cache.
13. **A module built from a textual interface goes implicit again.** Forced — an empty
    prebuilt cache, or a library shipped as a `.swiftinterface` alone, as a binary
    framework may be — swiftc builds the module in its module cache and, for it, 52 and 35
    clang modules implicitly, whatever the compile's `-fno-implicit-modules` says; the
    compile succeeds. `-Xfrontend -disable-building-interface` turns that into an error
    naming the module (`no such module 'Lib'`) and leaves the prebuilt SDK modules loading.

14. **Two things the fixtures found.** swiftc 6.4.2's scanner crashes (signal 11,
    resolving Foundation's overlay) on any bridging header that imports a module, unless
    the bridging header is not to be precompiled; `-disable-bridging-pch` scans it, and
    without it the scan gives every module `-fmodule-related-to-pch`. And a module whose
    build loads `libDER` below Foundation needs `libDER`'s map, as the preprocessor's
    command does: the relative `umbrella "."` of a `.pcm` built with
    `-fmodule-file-home-is-cwd` otherwise claims the sandbox's headers, and a package
    module's `#import "../OKOwner.h"` fails asking for a `libDER` it was not given.

So milestone 3 stands without B-160: the compile passes `-disable-building-interface`
beside the `.pcm` files, and a compile whose scan names a Swift module with an interface and
no compiled module stays implicit, its log saying which (`ISSUE:` B-160). The scan and the
explicit compile pass `-disable-bridging-pch`, and each module's command names the SDK map
of every module below it.

What the scan accepts of the machine is in the keys of what it reaches. The SDK is the SDK's
fingerprint; of the platform's `Developer` folder, only the plugins and testing modules
swiftc's own fingerprint walks (`SwiftCompilerPlugins`), which the scanner's key and every
builder's carry through the swiftc they name — any other file there fails the scan, naming
it; and the toolchain's `prebuilt-modules/<sdk>`, which decides what an explicit compile
loads and which modules a scan finds compiled, is fingerprinted by the SDK's walk and memo
(`machineFolderFingerprint`) into the scanner's key and an explicit compile's.
`swift.compiler.explicitModules` is its setting, as `clang.preprocessor.explicitModules` is
the Objective-C's. Kinds 66–69: `SwiftModuleScanner`, `SwiftClangModuleBuilder`,
`SwiftModuleFiles`, `SwiftModuleScan` — the Swift package's own, since a toolchain package
sees no other's types; the tree subset both `*ModuleFiles` take is
`TreeManifest.entries(reaching:under:)` in SemelNodeKit.

**Milestone 4.** `semel-swift prepare` and `semel-clang` write `explicitModules=true`; the
converters stop wiring module and framework trees to the compiler; the whole roster with
the setting on.

*As built.* The nodes default to explicit (the owner, on #284): a configuration that says
nothing of `clang.preprocessor.explicitModules` or `swift.compiler.explicitModules` is
explicit, and `false` is how a project turns it off, so a project whose `semel.config`
was written before this milestone switches over with the rest. Every reader agrees:
`ClangLanguageFeatures`, `SwiftCompilerConfiguration` and its key material
(`SwiftCompilerConfiguration.isExplicit`), and both converters. `prepare` still writes the
two lines into the `semel.config` it writes, under a comment calling them the default and
saying how to turn it off, so a project sees the setting; Semel's own config and the
`HelloApp` fixture's carry the same lines. `semel-clang` writes nothing (the owner agreed):
it writes only the machine file, whose header keeps it for the machine's facts and sends
the project's choices to `semel.config`, and its `clang` prelude compiles C and C++, which
load no module.

A converter can wire a compile's trees only if it knows the setting, and the setting stays
a project's to turn off, which the implicit compile still needs the trees for. So
`XcodeProjectConverter` asks, with the project file, for the root config's
`clang.preprocessor` slice — the node the formula's preprocessors select from — on a
dynamic port, `preprocessorConfiguration`; `SwiftFormulaConverter` asks for it on every
pass from the manifests on, and waits for it only when a package has Objective-C. Unless
the slice says `explicitModules=false`, each Objective-C `ClangCompiler` is emitted with
`precompiledModules` alone, no `moduleTrees` and no `frameworkTrees`. A Tuist project
compiles no C-family source; its converter states the default to the Apple layer and is
otherwise unchanged, and Tuist's host build of ProjectDescription, under `host.swift`,
compiles explicitly as every Swift compile now does. The roster runs with
`SEMEL_E2E_EXPLICIT_MODULES=0` to build every project implicitly.

## Risks

- **libclang's scanner is an experimental API.** Its functions carry `_v0`/`_v1` suffixes
  and change between releases. The helper looks each up by name and fails naming the
  missing one; libclang's fingerprint keys the scan.
- **Graph size.** Each `.m` of the large app demands one scanner and its direct imports;
  the builders are shared. The scans still grow with the number of sources (about 0.27 s
  each, finding 2); only the module builds stop doing so. Measure the node and wire counts
  on that app in milestone 1.
- **A consumer whose settings drift from the scan's.** The compiler and the preprocessor
  read separate namespaces; a deployment target or ARC that differs between them is now a
  hard `configuration mismatch` (finding 8), where the implicit build quietly built a second
  variant. Today one converter writes both stages from one target's settings, so they
  agree; a hand-written formula may not, and clang's error names the `.pcm`.

## Open questions for the owner

1. **Milestone 0's engine addition** — a demand naming "what feeds my port X, wire W". Is
   that the shape you want, or would you rather the graph express this another way?
   *Open: the owner is reviewing it.*
2. **Shipping `semel-clang-scan`.** Xcode 27.2 has no `clang-scan-deps`; the scanner is in
   libclang. A shipped helper that loads the toolchain's libclang, or load libclang in
   `semelserv` as the call graph loads libIndexStore? *Decided: the shipped helper.*
3. **Milestone 3's reach.** If `swiftc` cannot take explicit clang modules while it still
   builds the SDK's Swift modules from their interfaces in the sandbox, milestone 3 has to
   take B-160's Swift modules with it. Proceed that way if so? *Decided: find out in
   milestone 3 and ask then, with the measurements.* *Found (findings 11–13): it can, the
   SDK's Swift modules being the toolchain's prebuilt ones; B-160 is not needed.*

## Rejected

- **A module cache shared outside the sandbox.** B-49; the owner's rule that nothing lives
  outside a sandbox.
- **Modules wired by the converter.** It does not know what a source imports, nor any SDK
  module.
- **One node building every module of a target.** Simple, and the count is independent of
  N, but an edit to any header rebuilds every module of the target, and nothing is shared
  between targets.
- **Package modules explicit, the SDK's implicit.** Finding 9.
- **clang's context hash as a key.** It names the folder (finding 4).
