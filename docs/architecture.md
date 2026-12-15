# Architecture

Semel is several programs over a set of Swift packages. The programs talk to the engine,
`semelserv`, over a socket; the engine and the toolchains are packages they link.

For how to change any of it — building, testing, the invariants that are easy to break —
see [AGENTS.md](../AGENTS.md).

## The programs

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

## The packages they link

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
  HostBuild            The settings namespace a build for the Mac reads whatever the platform
                       (`host.swift`): ProjectDescription for a Tuist manifest's run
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
  SwiftModuleScanner     swiftc -scan-dependencies over a compile's command → the clang modules
                         it reaches in Swift's importer and the command that builds each
  SwiftClangModuleBuilder  One clang module for Swift's importer → its .pcm and those below it
  SwiftModuleFiles       The files one module reads out of one of the compile's trees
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
  ClangModuleScanner     clang's dependency scanner over a preprocess's command (semel-clang-scan)
                         → the modules a source reaches and the command that builds each
  ClangModuleBuilder     One clang module under one command → its .pcm and those below it
  ClangModuleFiles       The files one module reads out of one of its importer's trees
  LexGenerator           lex over a .l → the scanner as C (.yy.c)
SemelApple/      Apple platform node types — what an app bundle needs beyond code
  AssetCatalogCompiler   actool over .xcassets and .icon folders → Assets.car + icons (a tree)
  StringCatalogCompiler  xcstringstool over an .xcstrings → one .lproj per language (a tree)
  InfoPlistBuilder       Merges base, partial plists and keys; resolves $(VAR)
  CoreDataModelCompiler  momc over an .xcdatamodel(d) → .mom or .momd (a tree)
  AppleTarget            The Apple target layer: a target of any project format, resolved — its
                         sources, resources, dependencies and evaluated settings — and
  AppleTargetEmitter     the formula that builds it, application, extension, framework, static
                         target or test bundle; both converters below are front ends to it
  XcodeProjectConverter  Turns an .xcodeproj and its xcconfig into a formula for the app and its extensions
  TestBundleRunner       Runs a test bundle with xctest, confined, with its clock, seed, time zone
                         and locale declared
SemelTuist/      Tuist projects, read without Tuist; its formula is SemelApple's layer's
  TuistManifestLoader    A Project.swift run in the Swift driver's immediate mode against
                         ProjectDescription, built in the graph for the Mac (`host.swift`) → its description
  TuistProjectConverter  The description, with Tuist's settings, Info.plist and globs → AppleTargets → a formula
  ProjectDescription     Tuist's own, vendored from a pinned release and copied into a
                         project by `semel-swift prepare` (Vendored/, never linked)
SemelExamples/   Nodes that exist to be read
  LineCounter            One `name: count` line per input wire — the tutorial's reference copy
SemelDatabaseModels/        GRDB schema models (NodeRecord, Wire, OutputPort, …)
```
