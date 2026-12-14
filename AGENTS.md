# Working on this repository

A graph-based incremental build engine — see README.md for what it does. This file is
about how to change it.

## Build and test

```sh
scripts/build.sh                                    # builds everything the root package links, from the repo root
scripts/build.sh test --package-path SemelNodeKit   # the node-authoring API (~151)
scripts/build.sh test --package-path SemelProtocol  # the wire protocol (frame codec + messages) (~99)
scripts/build.sh test --package-path SemelCache     # the cache's entry, key, accounting, eviction order and SQLite store (~15)
scripts/build.sh test --package-path SemelSwift     # the Swift toolchain nodes (~163)
scripts/build.sh test --package-path SemelClang     # the C/C++ toolchain nodes (~61)
scripts/build.sh test --package-path SemelApple     # the Apple platform nodes: asset and string catalogs, Info.plist (~64)
scripts/build.sh test --package-path SemelRust      # the Rust toolchain nodes: cargo, UniFFI bindings (~9)
scripts/build.sh test --package-path SemelTuist     # Tuist projects read without Tuist: the manifest loader and converter (~19)
scripts/build.sh test --package-path SemelExamples  # the tutorial's reference node (~4)
scripts/build.sh test --package-path SemelCore      # the engine tests (~497)
scripts/build.sh test                               # the CLI, transport, servers, shared cache and end-to-end fixture tests (~900)
SEMEL_E2E_EXTERNAL=1 scripts/build.sh test --filter SemelEndToEndTests   # plus the pinned external projects (minutes; needs the network)
```

`scripts/build.sh` is `swift build` — or `swift test`, `swift run` if you name the verb —
with `--disable-build-manifest-caching`. **The rule: a cold build can be plain `swift`; an
incremental build in a tree you are editing wants the script.** A cold build plans from
scratch whatever you type, which is why the tutorial's first build says
`swift build`; it is the second build onwards, after a file has appeared or gone in one of
the path dependencies, that reuses a plan it should not. CI calls the script for every
build and test step so that there is one command to keep true, not because a CI run needs
it. What the flag buys is below.

The root package links `SemelProtocol` through `SemelCLI` and `SemelServer`, and
`SemelCache` through `SemelCore`, `SemelCLI`, `SemelCacheClient` and `SemelCacheServer`, so
the root build covers both; their own lines above are still the only thing that runs their
tests.

A root test run covers **only** the root package's test targets: `SemelCLITests`,
`SemelTransportTests`, `SemelServerTests`, `SemelWatchTests`, `SemelMonitorTests`,
`SemelCacheServerTests` and `SemelEndToEndTests`. The engine and the
toolchains live in separate packages, so a green root-level run means almost nothing. Run
all eleven.

`SemelDatabaseModels` has no line here and none in CI: it has no `Tests` directory, so
there is nothing to run.

**Why the wrapper.** A plain `swift build` does not re-plan when a source file is added to
or removed from any of the path-dependency packages (`SemelNodeKit`, `SemelSwift`,
`SemelCore`, …). SwiftPM re-plans when llbuild's `PackageStructure` command is dirty, and
that command's inputs are the *root* package's target directories, its `Package.swift` and
its `Package.resolved` — `BuildPlan.inputs` iterates `graph.rootPackages` and nothing else.
Every other package here is a path dependency, so its source tree is an input to nothing:
`.build/debug.yaml` keeps the file set it was written with. Adding a file fails with
`cannot find 'X' in scope`, naming the use rather than the missing plan entry; removing one
fails with `missing inputs: …/X.swift` while the previous binary stays linked with the type
it dropped. `--disable-build-manifest-caching` plans every invocation, which costs about
0.15 s of planning on this package — inside the noise of process start-up — and
`scripts/build.sh` passes it (B-84). `touch Package.swift` at the repo root is the same fix
by hand; `rm .build/debug.yaml` also works.

The wrapper fixes the *plan*, not the incremental decisions under it. SwiftPM can still
leave a dependent module's objects unrebuilt after a path dependency changes — an undefined
symbol at link time, or a struct read at the wrong offsets
([swiftlang/swift-package-manager#7715](https://github.com/swiftlang/swift-package-manager/issues/7715),
[#10502](https://github.com/swiftlang/swift-package-manager/issues/10502), both open).
When a build fails in a way the sources do not explain, `rm -rf .build/arm64-apple-macosx`
and build again; if that fixes it, the plan was not the problem.

**A toolchain package must not depend on the engine.** `SemelSwift` sees only
`SemelNodeKit`, which is what stops the engine acquiring knowledge of Swift by accident. If
you find yourself wanting to import `SemelCore` from a toolchain package, something
belongs in `SemelNodeKit` instead — that is how `FolderManifest`, the `input:`/`output:`
names and the configuration text format ended up there. A toolchain node never puts an
absolute sandbox path on a command line: `ToolSandbox` in `SemelNodeKit` is the contract,
and `/semel` is the name a tool is told when it insists on recording its directory. The
harness's cold builds — each in its own sandbox, the third from a copy at a second mount,
the fourth under a perturbed `TMPDIR`, working directory, locale and time zone — are what
catch a node that breaks it.

**A cache server must not depend on the engine.** `semel-cache` (B-153, from its phase
2) links `SemelCache`, `SemelTransport`, `SemelProtocol` and `SemelNodeKit`, and never
`SemelCore`: a server that linked the engine to read an entry would carry the graph, the
toolchain plugins and the graph's database, none of which it needs — the mistake the rule
above forbids a toolchain to make. A type both servers need — `semelserv` and
`semel-cache`, and the remote runner (B-03) when it comes — lives in one of the shared
libraries, never in either program: what an entry is, how a key is hashed and the
eviction order are `SemelCache`'s, and the wire both speak, framing, correlation, streamed
replies, pipelining and the listener, is `SemelTransport`'s. If a server wants something
from `SemelCore` or `SemelServer`, it belongs in one of those libraries instead.
The engine's side of a shared cache follows the same lines from the other end (phase 3):
`SharedCache` in `SemelCache` is everything an engine does with one — the fetch on a local
miss, the population queue, the reconnection, the fetch policy — over the `RemoteCache`
protocol it declares, and the one conformance that speaks frames, `SocketRemoteCache`, is
the root package's `SemelCacheClient`, which `SemelServer` installs from the home's
settings. It cannot live in `SemelCache`: `SemelProtocol` links the cache for `CacheKey`
and the transport links the protocol, so a cache that spoke frames would close a cycle. The
engine never imports the transport and never sees a frame.
`CacheServerDependencyRuleTests` reads the manifests and fails when `semel-cache` or its
library names anything else. The server reads nothing inside an entry: the entry is the
engine's encoding, carried and stored as bytes, and what the server files it by — the key,
the cost, the objects it references — travels beside it as typed fields. A change to
`ProcessCacheEntry` is therefore the engine's alone and never the server's.

Nothing registers a toolchain automatically. `semel-server/main.swift` is the composition
root: it registers the toolchains, starts the engine and listens on
`SemelPaths.serverSocket`. `semel/main.swift` opens a socket to it and nothing else; start
`semelserv` first, or `semel` says so and exits. Tests point both at a temporary directory
with `SEMEL_HOME` and `SEMEL_SOCKET`.

`EndToEnd/Tests` is the one place the executables are run together, as a user runs
them: `EndToEndRun` starts `semelserv` over a fresh home, drives `semel`, `semel-swift`
and `semel-clang` against it, and builds each project up to four times to compare the bytes:
twice over one copy, once from a copy at a second mount, once under a perturbed
environment. `WatchEndToEndTests` runs `semel-watch` there too, over a real FSEvents
stream: the one place its adapter is exercised. `MonitorEndToEndTests` runs `semel-monitor
--print` against a server it watches stop and start again.

A test that needs a node type but does not care which should use `SampleTool` from
`SampleNodes.swift` rather than reaching for a real toolchain node — that habit is what
tied the engine's cache and factory tests to Clang.

In Xcode, open **`Semel.xcworkspace`**, not the package. Opening `Package.swift` makes
`SemelCore` and `SemelDatabaseModels` read-only *dependencies*, and Xcode neither builds
nor lists the test targets of a dependency package — which is why the engine's tests could
not be run from the root package. The workspace holds all three as peers, so each gets its
own scheme and its own runnable tests. Run the `semelserv` scheme before the `semel`
scheme, or the client has no server to connect to.

## Naming of modules

Modules are `Semel`-prefixed. The old `BuildSystem` prefix is gone from every module name
and from the code entirely.

Two things still carry the old vocabulary and are a deliberate leftover: the root package
is named `semel` and the CLI's sources live in `semel/`. Renaming those
changes the repository's layout and the C1 fixtures that reference those paths, so it is a
wider job than a module rename.

Two words are taken and must not be reused for anything else. **Plugin** means a component
that extends the agnostic core by registering with it — dependency inversion: the core
defines the extension point and never names the plugin. `SemelClang`, `SemelSwift`,
`SemelApple`, `SemelRust`, `SemelTuist` and `SemelExamples` are plugins; `TypeRegistry`, `ToolDiscovery`,
`ToolNamespaceRegistry`, `ProjectBuilderPlugin` and `CommandPlugin` are extension points
they register with. Plugins are linked into `semelserv` today, and the aim is to load them
as dylibs from outside this repository, so a plugin reaches the core only through what it
registers in `SemelNodeKit` — never through a static reference the core makes to it.
**Toolchain** means tool discovery and versioning — `ToolDiscovery`, `ToolDescriptor`, and
each package's own `…ToolDiscovery` finders — not a set of node functions.

## Formatting

- Four spaces, never tabs.
- Opening brace on the same line as the declaration. There is not one Allman-style brace
  in the codebase; do not introduce the first.
- Do not chain if statements as in `else if`. Put the new if into curly braces or prefer a switch statement when possible.
- Code comments: one space after a period (.). US-English spelling.
- Align related things into columns when it aids reading — assignments in a group,
  argument labels in a multi-line call:

```swift
let fromNode = nodeByID[wire.fromNodeID]?.name ?? "?"
let toNode   = nodeByID[wire.toNodeID]?.name   ?? "?"

_ = try? database.wire.delete(comingFromNodeID: wire.fromNodeID,
                              fromSymbolID:    wire.fromSymbolID,
                              goingToNodeID:   wire.toNodeID,
                              toSymbolID:      wire.toSymbolID)
```

- `// MARK: -` to separate sections in any file long enough to need navigating.

## Naming

- **No single-character names** — not for variables, parameters, bindings, or loop
  counters. `let currentNode`, not `let n`. `for wire in wires`, not `for w in wires`.
  A few older places still break this — `FormulaParser` (`let c`, `let s`, `var i`),
  `ProjectBuilder`'s wildcard matcher (`let p`, `let t`), `NodeDescriptor`'s pattern bindings
  (`let n`). They are legacy, not licence; do not copy them, and tidy them if you are
  editing that code anyway.
- Spell words out. `nodeFunction`, `inputPortSpec`, `existingWiresByName` — not `nf`,
  `ips`, `ewbn`.
- `$0` in a short closure is fine. A closure long enough to want a name should have one.
- Node types that convert input to output are named as agents ending in "-er":
  `SwiftCompiler`, `ConfigFilter`, `ProjectBuilder`. No `Tool` suffix on the tool nodes —
  "tool" is the binary a node runs, not the node. `StaticFile`, `OutputFile` and
  `SettingsLiteral` are the deliberate exception: they convert nothing, they just *are*.
- Locals are named after their type in camelCase — a `NodeRecord` is `nodeRecord`, a `Node`
  is `node` — except where a name says *which* one (`toNode`, `fromNode`, `child`,
  `consumer`, `folder`), which is the divergence worth keeping. A `GraphSpecNode` local is
  `specNode`, never `graphSpec`: that name is the stored string on `NodeRecord`.
- Renaming costs more than the compiler shows. It verifies every type site and catches
  almost nothing else; the damage lands in prose and in compound identifiers. Comments have
  gone wrong three ways — concept read as type, SQL identifier read as a Swift path, grammar
  notation read as a type reference — and a substring match once turned `fromNodeFunction`
  into `fromNode`, colliding with a variable already named that. Inside a quoted string,
  prose must be left alone while `\(interpolations)` must be renamed, so no single rule gets
  both right. Budget a reading pass, not a sweep.

## Commits and pull requests

A commit written by a Claude model ends with `Co-Authored-By: <the model that wrote the
commit> <noreply@anthropic.com>`, naming the model by its own name as its harness gives
it — never a name copied from an earlier commit or from a convention. A pull request's
body has the sections `What`, `Why`, `Testing` and `Checklist`, and ends with
`🤖 Generated with [Claude Code](https://claude.com/claude-code)`.

## Choosing a `kind`

Every polymorphic type — every node type, and `FolderManifest` and `TreeManifest` beside
them — carries a hand-assigned `static let kind: UInt`. It is how a stored row or a decoded
value finds its Swift type again, and it is one flat number space across every package.

A new type takes the next number above the highest in the repository:

    grep -rhn "let kind: UInt = " Semel*/Sources | sed 's/.*= //' | sort -n | tail -1

Never a gap in the sequence: a gap may be a removed type whose rows are still in
someone's database, and giving its number to something else would bring those rows back
as the wrong type. Never reused, for the same reason. `TypeRegistry.register` refuses two
different types claiming one number, so a collision between two branches fails at start-up
rather than at some later decode — renumber the newer one.

## Bumping a node's `implementationVersion`

A node type also carries `static var implementationVersion: Int`, defaulted to 1 in the
`Node` extension, and it is part of every cache key that type produces. Bump it — by
declaring `static let implementationVersion = 2` on the type, and raising it from there —
whenever the node emits something different for inputs it once emitted something else
for: a different command line, a changed output format, a fix to what it publishes on a
port, a change to the specs it demands on `inputWireSpecs`. The entries the older code
wrote are then a miss on the new key, and every node type the change did not touch keeps
hitting, which is why the version is per type rather than one stamp on the engine.

Renaming a node type is the case that reaches further than the type being renamed: every
node that emits the old name — in a spec on `inputWireSpecs`, in formula text — emits
something different for the same inputs, so each of those types is bumped too. A cache
entry whose specs name a type this Semel does not register is a miss whether or not
anyone remembered (`loadCachedOutputs`), which catches the specs but not the formula text.

Changing how an interned value is *encoded* fans out the same way, and further than it
looks. A `TreeManifest` or a `FolderManifest` that gains a field with a default still
decodes from a blob the older encoding wrote, so the change is invisible to every key: a
node that *emits* one from plain inputs keeps its key and hands the old shape back on a
hit, where the consumer reads it under the new schema and takes the default for a fact.
`FolderTreeBuilder`, `TreeBuilder` and `TreeMerger` emit one, as does any tool node filling
a tree through `expectedOutputFolders`, and each of them is bumped when the encoding of
what it emits changes. A node that only *consumes* such a value needs nothing: what it
reads is re-interned under the new encoding, which is a different hash on an input wire,
which moves its key on its own.

A new field on `ProcessCacheEntry` is declared non-optional, so an entry written before the
field fails to decode and is a miss. An optional one decodes short and hits, with the field
at its default, as though the Semel that wrote the entry had meant that value.

Not a bump: anything the node's output does not show — a refactor, or a faster route to the
same bytes. A new input property or input port needs none either, because both are in the
key and move it on their own. A new or renamed *output* port does need one: an entry
written before it holds nothing for that port — except on a type that never processes, and
so has no entries for the rule to protect (`Folder` gaining `contentRoot`, B-26). When in
doubt, bump — a needless bump costs
one rebuild of one node type, and a missed one publishes what the older code computed.

## Glossary

Semel borrows few names from other build systems on purpose: a borrowed name imports its
home semantics, and false familiarity is worse than unfamiliarity. Each term below gives
the nearest standard equivalent and how Semel's differs.

| Semel term | Nearest equivalent | How it differs |
|---|---|---|
| node | Bazel action, Nix derivation | Resident and reactive: it lives in the graph database and re-runs when a wire changes, rather than being re-derived each build. Not hermetic by construction (B-03). |
| wire | dependency edge | Named, typed by port, and carries a value (a content hash). Rewiring is how the graph changes; a push wakes a wire. |
| port | input/output declaration | Static ports are fixed by the node type; dynamic ports hold N named wires the node itself demands at process time. |
| spec (`GraphSpec`) | Nix derivation expression | A node's demand for an upstream subgraph, as a tree (`GraphSpecNode`): built in code from node types and port constants — `GraphSpecNode(ClangIncludeFinder.self, …)`, `.staticFile(at:)` — or parsed from a formula, where it reads `Folder(path: 'input:/src').manifest`. Returned on `inputWireSpecs`; the engine hashes it to an identity and finds or creates the node. A demand may name the source of one of the demander's own static wires by role, `input.source(ofWire:onPort:)`: an opaque leaf the applier resolves against the demander's wires, kept by role in a cache entry, which tells the node nothing of the source (#276). Text is for what a person writes or reads; between components there are trees (B-115), and `SpecTextScanTests` keeps it so. |
| identity (column) | Merkle hash | The hash of a node's kind, its properties and, per static port and named wire, the identity of the node the wire comes from and its port (B-115). What `findOrCreateMatchingNode` matches against; a demanded spec tree hashes to the same value with no database. One level deep, so it does not grow with the graph, and over the kind rather than the type name, so a rename changes nothing stored. `check` recomputes it from the wires. |
| formula (`.fmla`) | BUILD file, Makefile | Declares products as expressions of nodes, functionally — no ordering, no commands. Also what a `Package.swift` is converted into. |
| product | Bazel target output | A published artifact: a formula product becomes an `OutputFile` in `output:`. Intermediates are not products (B-10). A product named with a trailing `/` is a *tree product*: every entry of the tree on its expression's port becomes an `OutputFile` under that folder (B-63). |
| folder manifest (`FolderManifest`) | a directory listing | What a `Folder` publishes on its `manifest` port: its immediate children only, with each child's name, whether it is a folder and whether it is pinned. Names and states, never content — nearly everything downstream of a folder is wired to this to learn its file set, and a manifest that moved when a file was edited would re-run all of them. Carries `baseFolderPath`, so it is qualified by where the folder is. |
| content root (`FolderContentRoot`) | Git tree object, a Merkle root | What a `Folder` publishes on its `contentRoot` port: the hash of a stated text document with one line per child — its kind (`file`/`folder`/`other`), what it holds, and its name. A file's line carries its content hash and its mode, and a subfolder's carries that subfolder's own root, so one hash identifies a whole subtree and a change anywhere below moves every root above it (B-26). The kind is on the line because one content-addressed store names both, so without it a file whose bytes are an empty folder's document would fold as that folder. Lines are ordered by name as UTF-8 bytes and then by kind, a total order, and the name is length-framed, so the hash follows the folder's contents and nothing else — including *not* the folder's path, so the same tree at two paths has one root. A child with no content carries its state by case; a product carries `notFolded`, because nothing invalidates a folder when a product below it changes and a folded product hash would go stale unseen. |
| subtree manifest (`FolderSubtreeManifest`) | `find -type`, a Git tree object without blobs | What a `Folder` publishes on its `subtreeManifest` port: its children's names, kinds and pinned state, each subfolder's entry carrying the hash of that subfolder's own subtree manifest — so one value is every name below the folder at every depth, and no content (B-135). Kept like the content root: a change of names refolds one per ancestor, over its children; an edit moves none. Asked for with `GraphSpecNode.folderTree(at:)` by a node that has to know a whole tree — a converter, a builder's `**`, the project finder, a compiler reading every source below its folder — and read back as the manifests a walk a level per pass would have gathered. |
| tree (`TreeManifest`) | Bazel TreeArtifact, a directory output | N files on one port: a manifest of relative paths with content hashes and modes, interned like any value. A tool that decides its own file set (`actool`) fills one through `expectedOutputFolders`; `TreeFile(name:, tree:)` puts one entry back on a port of its own; `TreeMerger` makes several trees one, a collision being an error. |
| pinned | GC root | "Held alive by user intent rather than by references": a pushed file or folder. Unpinned nodes exist only while something depends on them. Not memory pinning. |
| `Folder`, `StaticFile`, `OutputFile`, `SettingsLiteral` | source file, output file | Nodes that *are* rather than convert (the "-er" exception). `StaticFile` and `Folder` are filled by the push path, not by wires (B-43); a `SettingsLiteral` is some settings written into a formula, its value its properties, and meets other settings only through a `ConfigMerger` (B-120). |
| cache entry | remote cache / action cache entry | Keyed on node type, its `implementationVersion`, the node's properties and every input wire's name *and* value — the path is part of the key because tools embed it (B-49). Holds object-store hashes, not bytes. |
| tool vs node | — | A tool is a binary (`swiftc`) with a `ToolDescriptor`; a node (`SwiftCompiler`) is the graph step that runs it in a sandbox. Config namespaces name nodes (`swift.compiler`), and `toolDescriptor.*` under them names the tool. |
| config namespace | — | The dot-prefix a node's settings live under in `semel.config`, derived from the type name; a `ConfigFilter` selects it. No defaults, no inheritance. |

## Comments

- When a bug fix is made, keep code comments short and clear, or omit them entirely if the new code 
  is unlikely to make the reader wonder why it was done that way. Do not explain the history of the 
  bug (e.g. "before this change, this line...") 
- A brief background for why a bug was fixed can be included in the commit message if needed, 
  that's why history is not needed in code comments

- `///` doc comments on anything non-obvious, explaining **why**, not what. The code says
  what. Roughly a third of the comments here are doc comments and they carry the design
  reasoning — match that density.
- Where a decision looks wrong at first glance, say why it is right. The best comments in
  this codebase are the ones explaining what was tried and why it failed.
- `TODO:` / `BUG:` / `ISSUE:` for known gaps. Do not silently leave a gap unmarked.

## Maintaining backwards compatibility

- This software is before 1.0, whether or not the repository is public. (At 1.0, this rule will be removed.) This means 
  file formats and database schemas do NOT need to be migrated by the code, nor does it 
  need to tolerate or convert old formats; we can just break the format completely. 
  It is very important to keep database and serialization code clean and not have to 
  deal with old files.

## Types and errors

- `struct` unless reference semantics are genuinely needed — the ratio is about 60:8.
- `internal` by default. `public` only where another module really needs it.
- `guard` and early return over nested `if`. There are ~139 guards here; deep nesting is
  not the house style.
- Errors are enums with associated values carrying enough context to act on. An error
  that only says something failed is not finished.

## Invariants that are easy to break

These cost real debugging to learn. Violating one usually compiles fine.

**The engine is a time-free zone.** A node is a function of its inputs, a product has a
value or has none, and a cache entry is keyed by content; nothing inside the engine is
keyed by, ordered by or described in terms of a moment. A checkpoint is a content root,
not a time; a product downstream of a failure has no value, it is not "stale"; a report
says what has no value and why, never what happened "while" or "after". Time lives in the
clients — the watcher's quiet interval, the progress line, the log — where a process runs.
Two exceptions live inside, and both are resource policy rather than part of the function
model. The first is the object collector's age margin, a guard against collecting an
object mid-write; reachability from the graph's roots is what decides. The second is the
cache's eviction when it is over its limit (B-148): what the last settle used is kept over
what it did not, and among the rest a build's recorded cost — a duration measured under
whatever load the machine had — orders what goes first. Use is counted in settles, never
read off a clock, and nothing else in the engine may order by it. Either policy decides
which builds a later settle has to run again, never what any settle computes. `semel-cache`
is held to the same: the recorded cost is the one duration it reads, to order eviction,
and what the last use touched is counted in requests (`CacheServerStore.requestsPerUse`),
never read off a clock. An engine's client of a shared cache (`SharedCache`, in
`SemelCache`) is resource policy of the same kind and lives outside the engine's
decisions: it measures a fetch's time to weigh the next fetch against an entry's cost, and
waits between attempts to connect, and either decides only whether a build is fetched or
run — never what it computes.

**A setting that must not affect a build never enters `input:` and never enters a key.**
The engine's own settings — the cache's limit (`cache.limit`), the shared cache's address
(`cache.server`) and the name this engine gives it (`cache.identity`, B-153) — live in
`semel.engine.config` in the Semel home, beside `semel.base`, read by `semelserv` when it
starts and written by the prompt (`cache limit <size>`, `cache server <host:port>`, `cache
identity <name>`) through a request to the running server (`EngineConfiguration`). The machine file, `semel.machine.config`, is exactly the
wrong place for one: it is pushed into `input:` and read by nodes through config filters,
so a line added there wakes every node reading that namespace and moves every key it
reaches, and a setting that only says where the cache is would spoil the entries it was
meant to share. `semel.config` is the wrong place for the same reason, and so is the
graph's database, which is the graph's state and not the home's. A setting goes in the
engine's file when changing it must change no build's output; a fact a build depends on is
a machine fact, and is declared twice, as the invariant on inputs from outside says. A
cache server's settings — where it listens, its limit, who may write — are under the same
invariant, in `semel.cache.config` in its own home, written by `semel-cache serve`'s
arguments and read at its start: they decide what the cache keeps and whom it serves, never
what an entry holds or the key it is under.

**Static topology is node identity.** A node's `graphSpec` is written once at creation and
never recomputed. That is correct: static wiring and args are immutable, so different
static wiring means a *different node*, not the same node with a new key. Only `.dynamic`
ports are rewired after creation, and they are deliberately excluded from the spec. Never
rewire a static port, and never add a recompute pass. The engine holds you to it: a node
is made only by the applier, from its tree (`findOrCreateMatchingNode`), which wires its
static ports as it makes it, and `Wire.connectWire` refuses a static port. A test builds
its graph the same way — a node made bare and wired by hand afterwards keeps the identity
of its bare self, and the next one made like it collides with it on `Node.identity`
(B-127).

**A formula can wire only a static port.** `.required` and `.optional` ports are named in
a graph spec and so in a formula; `.dynamic` ports hold wires the node itself demands at
process time and cannot be wired from outside. A port that a *generated* formula has to
fill — `ClangPreprocessor.headerFolders` — is therefore `.optional`, not `.dynamic`, even
though it holds N named wires; a port the node fills for itself from its own specs —
`SwiftFormulaConverter`'s package ports, wired from `path` — is `.dynamic`. Getting this
wrong fails at the first real formula with "port does not exist", not in any unit test.

**The cache key must cover everything that can change a node's output.** Including input
*identity*, not just input content — the wire key is the file's path and the tools embed
it. If you add anything that influences output, it belongs in the key. A tool node's key
also carries a hash of the tool binary's own bytes (`toolBinaryCacheKeyMaterial`, filled in
by `ToolDiscovery`), so two binaries reporting one version string do not share an entry.
Whether an entry is written at all is declared per type (`NodeDescriptor.cachesOutputs`)
and never decided by how long a run took, which would make the cache depend on the clock.

**Every input a node reads is in the input file system, derived from it, or declared as
coming from outside.** The graph can only wake a node for a change it can see, so a node
that reads a file nobody pushed — a header under the SDK, a library beside the tool —
silently keeps its output when that file changes. Some inputs are outside by design: the
sources the runtime fills, `StaticFile` from a push and a formula prelude from a plugin;
and the machine facts in a key, the tool binary's fingerprint and the SDK's. Those are
declared, not left implicit, and a machine fact is declared twice, because each half
closes what the other cannot. The SDK fingerprint is the example (B-47): a node that reads
the SDK folds the fingerprint of the tree into its key through `cacheKeyMaterial`, which
stops a wrong reuse — between two machines, or under a machine file that no longer
describes the SDK — but never schedules anything; and the toolchain declares it as a
machine setting, `sdkFingerprint`, which the writers of `semel.machine.config` put under
every namespace whose tool reads the SDK, so a changed SDK is a changed line in a pushed
file and every node reading that namespace runs again. A new machine fact a node reads
takes both: material in its key, and a line in the machine file. The tool binary's
fingerprint has only the first half — the machine file names a tool by its version — so a
binary replaced under one version is keyed apart and not woken, which is B-03's to close.

**A node's outputs are a function of its inputs.** Nothing nondeterministic crosses a port.
A node whose tool is not a function of its inputs makes its output deterministic before
it publishes, inside the node — not in a node after it, which would still leave the raw
output in the graph as a value, cached, stored and compared — and fails rather than
publish what it cannot put in canonical form. `AssetCatalogCompiler` is the example:
actool names renditions afresh and numbers its blocks in whatever order it allocated them
(B-89), so the node rewrites `Assets.car` canonically, checks with `assetutil` that the
rewrite reads as the file actool wrote, and publishes an error if either step fails. The
roster's byte comparisons are how such a tool is found; an exemption there is a bug report,
not a fix.

**Never iterate a `Dictionary` into a command line.** Swift's iteration order is seeded per
process, so the same build would produce a different invocation each run. Sort first.
`ProjectBuilder` and `SwiftFormulaConverter` iterate dictionaries safely because they
accumulate into dictionaries; anything ordered must be sorted.

**Distinguish unrecoverable failures from node failures.** A failed compile belongs to one
node. A store that cannot be written belongs to the machine — conform it to
`UnrecoverableError` and it stops the build instead of being filed against whichever node
happened to hit it first.

**A constant that crosses a module boundary is not a default argument.** A default argument
is not a call: the compiler emits a default-argument generator with the value folded into
it, as a coalesced copy in *every* caller's object file. Change the constant and each
caller whose object is not recompiled keeps the old value, while the linker picks whichever
copy it meets first — which is how `semel` and `semelserv` came to disagree about
`ProtocolVersion.current` inside one test binary. Write the overload instead:
`Hello.init(role:)` calls `Hello.init(protocolVersion: ProtocolVersion.current, role:)`, so
the read happens inside `SemelProtocol` where the constant lives. The line is around what
can be folded: a literal default — `false`, `0`, `nil` — is fine, and so is a default that
names something read per call, such as `CommandInterpreter.init`'s `baseDirectory: String =
FileManager.default.currentDirectoryPath`. A default that names a *constant* is not.

**No force unwraps, force tries or force casts.** SwiftLint's `force_unwrapping`,
`force_try` and `force_cast` are on under `--strict`, with no exemptions in what you
write. A state the code claims impossible is said with a `guard` or a throwing accessor
and a typed error naming what was missing: `node.requireID()` rather than `node.id!`,
`requireName()`, a file-system node's throwing `path`, `ProcessInput.onlyWire(onRequiredPort:)`.
Where a crash really is the right outcome, go through `FatalErrors.fail` rather than a
bare `!`. In tests, `try XCTUnwrap(…)` and a `throws` test method. The one force accepted
is one the linter cannot see: the implicitly unwrapped process-global singletons, a
deliberate choice below. It covers those declarations only; do not declare another
implicitly unwrapped value to get round this rule.

**A port that takes one wire is read as one.** A static port is declared `.one` by
default — `.required(configuration)` — or `.many` when it holds any number of named wires
the node reads whole — `.required(input, .many)` on a linker, `.optional(headerFolders,
.many)`. A node reads a one-wire port through `ProcessInput.onlyWire(onRequiredPort:)` or
`onlyWire(onOptionalPort:)`, never `inputValues[port]?.first`, which picks one of two
wires in an order seeded per process. The applier refuses a spec wiring two sources to a
one-wire port when it builds the graph (`GraphSpecApplierError.severalWiresOnOneWirePort`,
naming the type, the port and the wires), and `onlyWire` refuses them again where the node
reads (`NodeError.severalWiresOnOneWirePort`) (B-141). A port you forget to declare
`.many` fails at the first formula that wires two to it, not silently.

## Deliberate choices — do not "fix" these

- **Process-global singletons** (`DatabaseLayer.shared`, `BuildEngine.shared`,
  `DataObjectStore.shared`, `ToolRunnerRegistry.instance`, the symbol cache). Threading
  these through every `intern()` and every node function would cost far more plumbing than
  it saves. They are *swappable* instead, which is what makes them testable. The ones that
  start empty — `DatabaseLayer.shared`, `BuildEngine.shared` — are implicitly unwrapped
  optionals by decision: a use before the layer exists is a programming error, and it
  crashes at the use, which names it. This is the one place a force the linter cannot see
  is accepted; do not add a throwing accessor for it, which would put a `try` on every
  `intern()` and every query for a state no correct program reaches.
- **Tool versions come from the machine, not from a pinned list.** Each toolchain package
  declares, when it registers, how its tools are located (`xcrun --find`) and how each
  reports its version; `ToolDiscovery` registers what is found under that version. A node
  pinned to a version that is no longer installed is expected to fail when processed, with
  a message naming what is available. Do not add launch-time warnings about this.
- **The engine does not check a dependency's version against its requirement.** Which
  version a vendored copy should be is the package manager's question, and the package
  manager is `semel-swift prepare`, which runs SwiftPM's resolution outside the engine
  and writes the copies and their locks. The engine builds the files it was pushed; the
  lock (B-06) says only whether a copy has moved since it was vendored, and records the
  version so that a person, and `prepare` (B-138), can tell when a pin has. Do not add a
  version check to a converter.
- **A push only adds.** `push <folder>` and `build` never remove from `input:` what the
  disk no longer has; a removal is an explicit `rm`, and when removals must land together
  with pushes they are wrapped in `begin` … `commit` so the engine settles once over the
  whole change. A push that subtracted would make one command mean two things — "send
  these" and "make the graph look like this" — and the batch is what gives a mirror its
  atomicity, not the push. Mirroring a disk is a command of its own, `put`, which runs
  the push and an `rm` of what the push found gone in one batch; `semel-watch` does the
  same at launch for each watched folder. Do not make `push` or `build` subtract. The one exception is the lock's, and it is the
  watcher's too: a push that brings a `<folder>.semel-lock` the server does not hold as
  the disk has it removes what the server holds below `<folder>` and the disk lacks, in
  the push's batch (B-162). A lock says what its whole folder holds, so the removal is
  the lock's statement, a file the user put there, not the push's. A `.semelignore` is
  the other: a push of a folder removes, in its batch, what the server holds there that
  the file leaves out — which the disk still has — for the same reason. Not
  `.gitignore`, which names exactly the files a build must not commit and often reads.

## Tests

- Every test class inherits `SemelCoreTestCase`, which isolates the process-globals per
  test. If you override `setUpWithError`, call `super` first.
- Name tests `test_whatItDoes` — snake after the prefix, describing behaviour not method
  names. That is the dominant convention (~242 to 64).
- Prefer a real in-memory `DatabaseLayer()` over a mock. The only boundaries worth faking
  are process execution (`RecordingToolRunner`) and the object store.
- Never let a test write to the user's real object store. `TestGlobals.isolate()` handles
  this; do not bypass it.
- When adding a regression test for a bug already fixed, verify it actually fails against
  the pre-fix code. A test written after the fix that passes immediately has proved
  nothing.
- `docs/tutorial/first-node.md` shows real commands and real output. A change to a REPL
  command's name or to output the tutorial quotes updates the tutorial in the same commit;
  `EndToEnd/Fixtures/tutorial` catches the node, the formula and the registration, and
  nothing catches the prose.
