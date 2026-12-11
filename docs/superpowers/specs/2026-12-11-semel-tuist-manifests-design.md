# Tuist projects without Tuist — design

2026-12-11. Status: milestones 1 and 2 built, and the shared Apple target layer (decision 1); milestones 3 and on proposed.

## Goal

Semel builds a project defined with [Tuist](https://tuist.dev) without running the Tuist
binary. It reads the Tuist manifests itself and turns them into a Semel formula, the way
`SwiftFormulaConverter` turns a `Package.swift` into one and `XcodeProjectConverter` an
`.xcodeproj`. The other route — run `tuist generate` and hand the generated workspace to
`XcodeProjectConverter` — is being explored separately; this document is about the route
where Semel reproduces what Tuist's generator does, as formula emission instead of Xcode
files.

Pinned reference: Tuist **4.219.0** (tag commit `9188d2d83c79b1c6b64f66e5c1c048c6ffffa49b`,
released 2026-12-07), and the XcodeProj it resolves, 9.17.8. Every behaviour below was read
from those sources (MIT) and, for the fixture, checked against what that release's binary
generates and Xcode 27.2 builds.

## How Tuist reads a manifest

`ManifestLoader.loadDataForManifest` (cli/Sources/TuistLoader/Loaders/ManifestLoader.swift)
runs

    /usr/bin/xcrun swift -suppress-warnings -I <PD> -L <PD> -F <PD> -lProjectDescription \
        -framework ProjectDescription [-I/-L/-F <helpers> -lProjectDescriptionHelpers] \
        Project.swift --tuist-dump

under `sandbox-exec`, i.e. the Swift driver's **immediate mode**: the manifest is compiled
and JIT-run in one process against a prebuilt ProjectDescription library. Every
ProjectDescription root type (`Project`, `Workspace`, `Tuist`, `Package` settings, …) calls
`dumpIfNeeded(self)` in its initializer (`Dump.swift`), which, when the process arguments
contain `--tuist-dump`, prints the value's synthesized `Codable` JSON between
`TUIST_MANIFEST_START` and `TUIST_MANIFEST_END`. Tuist takes the text between the first
start and the last end marker and decodes it with ProjectDescription's own types;
anything printed outside the markers is shown as a notice. `Tuist/ProjectDescriptionHelpers`
is first compiled by `ProjectDescriptionHelpersBuilder` into
`libProjectDescriptionHelpers.dylib` + `.swiftmodule` (`swiftc -emit-library -emit-module
-parse-as-library`, linked against ProjectDescription) and passed with `-I/-L/-l`.

## Loading a manifest in Semel

A Semel node runs only machine tools, in a sandbox, and nothing can run an executable the
build itself produced. Four routes were weighed.

| Route | What runs | Verdict |
|---|---|---|
| **A. Immediate mode** (`swift <manifest> --tuist-dump`) against a ProjectDescription the graph builds | The discovered `swift` driver: a machine tool. The built library is an *input* it loads, as `swiftc` loads a built macro plugin (`-load-plugin-executable`) and `swift package dump-package` compiles and runs a `Package.swift`. | **Chosen.** |
| B. Compile the manifest into an executable and run it | A product of the build | Needs a new engine capability ("run a built tool"), with its own hermeticity story. Not needed. |
| C. Immediate mode with ProjectDescription's 89 sources on the command line | `swift` | ~18 s per manifest load instead of ~0.5 s; and immediate mode wants one module. Rejected. |
| D. Parse the manifest's Swift syntax | Nothing | Manifests are programs (helpers, loops, string interpolation, `Environment`); a syntax reader is a second Swift. Rejected. |

**Evidence for A** (Xcode 27.2, Swift 6.4.2, arm64, this machine):

- `swiftc -module-name ProjectDescription -emit-module -emit-library -parse-as-library`
  over the 89 vendored sources: 17.8 s once; the graph caches it like any compile.
- `swift -suppress-warnings -I pd -L pd -lProjectDescription Project.swift --tuist-dump`:
  exit 0 in **0.46 s**, the project's JSON between the markers.
- The same, run as Semel runs a confined tool — a fresh folder holding only the inputs,
  `env -i` with `PATH`, `HOME` and `TMPDIR` in the folder, `DEVELOPER_DIR`, the discovered
  `swift` binary itself, under `ToolSandbox.confinementProfile` (`deny network*`, `deny
  mach-lookup` but for the listed services, `deny file-write*` outside the folder): exit 0
  in **0.56 s**. The only file written is the driver's temporary folder inside the sandbox.
- Two runs of one manifest print **different bytes**: object keys in another order, and the
  members of `Set`-typed values (`destinations`, the scheme-grouping suffixes,
  `DefaultSettings` exclusions, synthesizer extensions) in another order. So the loader
  must put the description in canonical form before it publishes — inside the node, as
  `AssetCatalogCompiler` does for actool (AGENTS.md, "A node's outputs are a function of
  its inputs").

So the manifest is loaded by **`TuistManifestLoader`** (kind 60):

```
TuistManifestLoader(
    configuration:      ConfigFilter('tuist.manifestLoader')   // swift's descriptor, the Mac SDK by path + fingerprint
    manifest:           StaticFile(<project>/Project.swift)
    descriptionModule:  SwiftCompiler(ProjectDescription, for the Mac).swiftmodule
    descriptionLibrary: SwiftLinker(dynamicLibrary, libProjectDescription.dylib).output
) → description (TuistProjectDescription as sorted-key JSON), infoLog (the manifest's own prints)
```

The command line is `swift -suppress-warnings -sdk <Mac SDK> -module-cache-path
.semel-derived/module-cache -I tuist-description -L tuist-description -lProjectDescription
<manifest> --tuist-dump`, run confined (`SEMEL_CONFINED`). Its key holds the `swift`
binary's fingerprint, the Mac SDK's fingerprint (`sdkCacheKeyMaterial(sdkPathIn:)`) and the
confining launcher's. Editing `Project.swift` changes one input wire and re-runs the loader;
the converter re-runs only if the canonical description moved. ProjectDescription is
compiled and linked by the existing `SwiftCompiler` and `SwiftLinker`, for the **Mac**
whatever the project builds for, reading the host build's namespace, `host.swift`, whose
machine settings (`sdk=macosx`, the host `target`, the Mac SDK's fingerprint)
`semel-swift prepare` writes; prepare keeps the platform's triple out of that block of
`semel.config` (decision 4).

`Environment` reads: Tuist passes the `TUIST_*` variables of its own environment to the
manifest. A Semel tool's environment is made, never inherited, and the loader asks for no
variable, so a manifest reading `Environment.x` sees its default (decision 3).

## The ProjectDescription API: vendored

The API a manifest compiles against is ProjectDescription. Semel **vendors Tuist's sources
unchanged from the pinned release** (`SemelTuist/Vendored/SemelTuistDescription/
ProjectDescription`, 89 files, Tuist's MIT notice in `LICENSE` beside them). Reasons:

- It is the exact API manifests are written against; a "compatible subset" is a second API
  that every manifest using something left out fails to compile against, and that has to be
  kept in step with Tuist's by hand.
- It only depends on Foundation, and compiles with the toolchain's `swiftc` in 18 s.
- Its JSON encoding is synthesized from the same types, so the decoder Semel writes reads
  exactly what the vendored copy prints.

Trade-offs recorded: the copy is 560 KB of someone else's code in a public repository
(MIT, notice kept); it moves only when Semel moves its pin, and a project written against a
newer Tuist that uses a newer API fails to compile until it does (decision 2); and it
is not linked into Semel — it ships as a SwiftPM resource of `SemelTuistDescription`, which
`semel-swift prepare` copies into the project's `Dependencies/ProjectDescription`, where the
graph builds it like any vendored source. It lives outside `SemelTuist/Sources`, so the
repository's scans (`DictionaryOrderTests`, `HermeticityTests`) and SwiftLint, which hold
Semel's code to Semel's rules, do not read Tuist's.

## The description model

`TuistProjectDescription` is Semel's own typed model (SemelTuist/Sources/SemelTuist/
TuistProjectDescription.swift), not ProjectDescription's types — the way
`SwiftFormulaConverter` decodes SwiftPM's JSON into its own model rather than linking
PackageDescription. `TuistManifestDump` is the one place that knows ProjectDescription's
JSON shapes (an enum case is a one-key object, `_0` for an unlabelled value). The model is
canonical by construction: set-valued lists are sorted, the JSON it is published as sorts
keys, a `.relativeToCurrentFile` path's absolute `callerPath` has the sandbox taken off.
Fields the model has no place for are never dropped silently: anything a target or the
project sets to a non-default value that Semel does not build is listed in `unsupported`
(`target App: scripts`, `target App: dependency external(Alamofire)`), and the converter
says it in a notice and its info log.

## What `tuist generate` does, and how each step maps to Semel

Tuist loads manifests, builds a graph, runs **graph mappers** and **project mappers**
(cli/Sources/TuistGenerator/Mappers, TuistKit's generator factories), then writes
`.xcodeproj`/`.xcworkspace` and `Derived/` files. Semel replaces the writing with formula
emission and keeps the meaning. In the order Tuist applies them:

| # | Tuist step (4.219.0) | What it does | Semel | Milestone |
|---|---|---|---|---|
| 1 | Manifest loading + `ManifestModelConverter`, glob unfolding (`FileListGlob+Unfold`, `ResourceFileElement.from`) | Paths resolved (`relativeToManifest`/`Root`/`CurrentFile`); globs expanded against disk; resource files collapsed to their opaque folder (`.xcassets`, `.bundle`, …) | `TuistManifestLoader`; the converter expands globs over the trees of the folders they start in (`FolderSubtreeManifest`), so a file added or removed re-runs it | **M1** |
| 2 | `DefaultSettingsProvider` + `ConfigGenerator` | Project level: XcodeProj `projectDefault` → project `base` → configuration. Target level: `targetDefault(platform, product, swift)` (+ `SWIFT_VERSION` 5) → derived (`PRODUCT_BUNDLE_IDENTIFIER`, `INFOPLIST_FILE`, `SDKROOT`, `PRODUCT_NAME`, `MACH_O_TYPE`, device family, `SUPPORTS_*`, deployment targets) → target `base` → configuration; `$(inherited)` joining (`SettingsHelper.extend`); `.essential`/`.none` filters | `TuistBuildSettings` (the tables ported for iOS/macOS apps, frameworks, static libraries), then Xcode's evaluation of the two levels; the emitter reads the result as the Xcode converter reads an evaluated target | **M1** (other products M3–M5) |
| 3 | `GenerateInfoPlistProjectMapper` + `InfoPlistContentProvider` | `.extendingDefault`/`.dictionary` → `Derived/InfoPlists/<T>-Info.plist`, `INFOPLIST_FILE` set | `TuistGeneratedInfoPlist`: the same entries become `InfoPlistBuilder`'s `keys`, its `$(VAR)`s resolved from the target's settings; Xcode's processing keys over them (as `XcodeFormulaEmitter` adds them) and actool's partial plist | **M1** |
| 4 | Linking (`GraphTraverser.linkableDependencies`, `LinkGenerator`) | An app links every static product in its closure, flattened; a static target depending on a static one is not linked to it (a deployment-only copy phase); dynamic frameworks embedded | Static closure: the dependency's module tree on the compile, its objects on the link; a static target's archive is no product (decision 5). Dynamic frameworks: built, signed, embedded under `Frameworks/` (the layer's `AppleFrameworkEmitter`) | static **M1**; dynamic **M3** |
| 5 | `ResourcesProjectMapper` | Static target with resources → companion `<Project>_<Target>.bundle` target; catalogs in the static target's sources for asset symbols; `PACKAGE_RESOURCE_BUNDLE_NAME`; `TuistBundle+<T>.swift` accessor (`BundleAccessorTemplate`) for any target with resources | A bundle tree per static target, the accessor written by a small writer node (as `ResourceBundleAccessorWriter` does for SwiftPM) | **M4** |
| 6 | `SynthesizedResourceInterfaceProjectMapper` | SwiftGen-style `TuistAssets+`, `TuistStrings+`, `TuistPlists+`, `TuistFonts+` from Stencil templates | A writer node per synthesizer rendering the same templates (port the templates; Stencil itself is not needed for the defaults) | **M4** |
| 7 | Asset catalogs, string catalogs, xibs/storyboards, Core Data, `.strings` | Xcode build rules | Already Semel nodes (`AssetCatalogCompiler` with asset symbols, `StringCatalogCompiler`, `IBToolCompiler`, `CoreDataModelCompiler`) — the emitter names them | catalogs + plain/localized resources + folder references **M1**; the rest **M4** |
| 8 | Multi-project workspaces (`Workspace.swift`, `.project(target:path:)`) | Each project loaded recursively; cross-project dependencies are implicit `BUILT_PRODUCTS_DIR` references | One loader per manifest — `Tuist.swift`, `Workspace.swift`, every `Project.swift` the graph reaches — and one formula for the graph (`TuistGraphEmitter`): a target's funcs named for it, for its project too when two projects share the name | **M2** |
| 9 | `Tuist/ProjectDescriptionHelpers` | Compiled into a dylib the manifests import | `SwiftCompiler` + `SwiftLinker` (dynamic, against ProjectDescription) for the Mac; the loader gets a second module/library pair | **M2** |
| 10 | External dependencies (`Tuist/Package.swift`, `.external(name:)`) | `tuist install` resolves with SwiftPM; packages become generated targets — static frameworks unless `PackageSettings.productTypes` says otherwise, their tests dropped | Reuse `semel-swift prepare` vendoring and `SwiftFormulaConverter` (`include funcs`), linking the product's `modules_`/`objects_` trees as the Xcode converter links package products; `PackageSettings.productTypes` read from the loader's run of `Tuist/Package.swift` (immediate mode with `-lPackageDescription` as Tuist does) | **M5** |
| 11 | Test targets, schemes, test plans | `unit_tests`/`ui_tests` products, automatic schemes | `TestBundleRunner`, the Xcode converter's test-bundle layout, `tests: 'true'` | **M6** |
| 12 | Configurations, xcconfigs, `Tuist.swift` generation options, scripts, entitlements, signing | | Configurations are chosen by `configuration:` already; xcconfigs via the Xcode converter's `Xcconfig`; scripts via `ShellScriptPhase`; signing via `CodeSigner` | **M7** |
| 13 | Caching, selective testing, focus, binary cache | | Out of scope: Semel's own cache is the cache | — |

Not imitated: a project that imports a module it does not declare as a dependency builds
in Xcode only because of the shared products folder. Semel treats that as the project's bug
(the compile fails naming the module), as the spike recommended.

## Milestone 1

- **Package** `SemelTuist` (SemelNodeKit, SemelDatabaseModels only; the formula names
  SemelSwift's and SemelApple's nodes by type name): `TuistManifestLoader` (**kind 60**),
  `TuistProjectConverter` (**kind 61**), the dump reader, the model, the settings tables,
  the generated Info.plist, the glob matcher, the formula emitter. Wired into the root
  package, `semelserv`'s composition root, `Semel.xcworkspace`, CI, SwiftLint, AGENTS.md and
  the two source scans.
- **`semel-swift prepare`** recognises a folder with `Project.swift` and no `Package.swift`:
  copies ProjectDescription into `Dependencies/ProjectDescription`, writes
  `include TuistProjectConverter(path: <.>, root: <.>, configuration: 'Debug', sdk: …)`,
  and the namespaces the converter and its nodes read.
- **Builds**: one `Project.swift`; application targets for the SDK's platform and the
  static frameworks and static libraries they reach (Swift sources); source and resource
  globs (`*`, `?`, `**`, `{a,b}`, exclusions); asset catalogs with Xcode's default asset
  symbols; plain resources to the bundle's root and `.lproj` files under their language;
  folder references; Tuist's default settings and the manifest's settings, per
  configuration; the generated Info.plist; SDK dependencies (`.sdk`).
- **Does not build yet** (each said in a notice when a manifest asks for it): helpers,
  workspaces and other projects, dynamic frameworks, extensions, tests, external packages,
  Objective-C/C sources, string catalogs, xibs and storyboards, Core Data models,
  synthesized accessors, scripts, entitlements and signing, multi-platform targets,
  `Tuist.swift` options.
- **Fixture** `EndToEnd/Fixtures/tuist/HelloTuist`: an iOS app (SwiftUI) linking a static
  framework, a catalog with an icon and an accent colour, a plain resource and a localized
  `.strings`, an `.extendingDefault` Info.plist. Built by the roster four times, bytes
  compared.

## Milestone 2

- **The root's layout first.** `TuistProjectConverter` reads the manifests of the root's
  folder, the project's and the root's `Tuist` folder (`layout` port): whether there is a
  `Workspace.swift`, a `Tuist.swift`, a `Tuist/ProjectDescriptionHelpers`. Adding any of
  them later moves a folder manifest and re-runs the converter.
- **Helpers.** `Tuist/ProjectDescriptionHelpers` is compiled as the module
  `ProjectDescriptionHelpers` against ProjectDescription's and linked as
  `libProjectDescriptionHelpers.dylib` against `libProjectDescription.dylib`, with
  `@loader_path` as its runpath, under `host.swift` (decision 4), as
  `ProjectDescriptionHelpersBuilder` builds them. Every `Project.swift` and the
  `Workspace.swift` run with `-lProjectDescriptionHelpers` and the two laid beside
  ProjectDescription; `Tuist.swift` runs without them, as Tuist runs it.
- **One loader, every manifest.** `TuistManifestLoader` (implementationVersion 2) reads a
  `Project.swift`, a `Workspace.swift` or a `Tuist.swift`, by the file's name, and
  publishes a `TuistManifest`: `.project`, `.workspace` (its name and its projects' paths
  and globs) or `.config`.
- **Workspaces and multi-project graphs.** A workspace's project globs are matched against
  the trees of the folders they start in, a match being a folder holding a
  `Project.swift`; then every project a target names with `.project(target:path:)` is
  loaded too, a pass at a time, until none is new. `TuistGraphEmitter` writes one formula
  for the graph, each project's targets resolved by `TuistFormulaEmitter` in that project's
  folder and configuration, the dependencies wired as the generated workspace builds:
  every static framework and static library an application reaches, in any project, is
  compiled against and linked into it, flattened; a static target compiles against the
  static targets it reaches and links none; what the SDK gives a static target is linked
  into what links it. A target's funcs are named for it, and for its project too when
  another project has a target of the same name.
- **`Tuist.swift`.** Two options change what is built and are applied:
  `defaultSwiftVersion`, the language mode of a target whose project names none, and
  `defaultConfiguration`, the configuration built when the formula names none (prepare now
  names none for a Tuist root). Every other value a `Tuist.swift` sets apart from what
  `Tuist()` sets — caching, plugins, generation warnings, `manifestEnvironment` (decision
  3) — changes nothing Semel builds and is named in a notice and the converter's log, by
  its path (`project.tuist.generationOptions.enableCaching`).
- **Prepare** recognises a folder holding a `Workspace.swift` as a Tuist root.
- **Fixture** `EndToEnd/Fixtures/tuist/TuistShop`: a workspace of three projects (`App`,
  `Modules/Feature`, `Modules/Core`) built through a helpers module, Swift 6 from
  `Tuist.swift`, and a chain of static frameworks across projects: the app links
  `Feature`, which depends on `Core` in another project, which depends on `Formatting`
  beside it.
- **Not yet:** a static target's resources (`<Project>_<Target>.bundle`, M4), dynamic
  frameworks across projects (M3), external packages (M5), and the oracle's comparison of
  the fixture, which this milestone could not run (the PR says why).

## Milestone plan

| M | Scope | Depends on |
|---|---|---|
| 1 | One project, app + static framework/library, Swift, catalogs, resources, generated Info.plist, default settings | — |
| 2 | `Tuist/ProjectDescriptionHelpers`; `Workspace.swift` and multi-project graphs (`.project(target:path:)`); `Tuist.swift` | 1 |
| 3 | Dynamic frameworks: built, linked, embedded and signed; `LD_RUNPATH_SEARCH_PATHS`; app extensions | 1 |
| 4 | Resources in full: companion bundles of static targets, `TuistBundle+` accessors, the four synthesizers' generated Swift, string catalogs, xibs/storyboards, Core Data | 1, 3 |
| 5 | External packages: `Tuist/Package.swift` + `PackageSettings` through `prepare`'s SwiftPM vendoring and `SwiftFormulaConverter` | 2 |
| 6 | Unit and UI test targets, hosted tests, `tests: 'true'` | 3 |
| 7 | xcconfigs, scripts, entitlements, device builds and signing, Release configurations checked against the oracle | 3, 4 |
| 8 | Roster: tuist/tuist `examples/xcode/generated_*` pinned as external projects | 4 |

## Oracle comparison (development only)

`tuist generate --no-open` (4.219.0, release binary in a scratch folder, `HOME` pointed at
scratch) + `xcodebuild -sdk iphonesimulator ARCHS=arm64 build` of the fixture, against
Semel's build of the same fixture. Recorded in the PR. Never run in CI or at build time.


## Decisions (the owner's answers to the open questions, 2026-12-11)

1. **One Xcode back end.** SemelApple has one format-neutral layer that turns an Apple
   target — application, extension, framework, static framework or library, bundle, test
   bundle — into Semel build steps: `AppleTarget`, a typed description with every source,
   resource and dependency resolved and the evaluated settings beside it, and
   `AppleTargetEmitter`, which writes its formula. `XcodeFormulaEmitter` and
   `TuistFormulaEmitter` are front ends that fill `AppleTarget`s from their formats;
   Xcode's file rules (`AppleFileRules`) and its settings evaluation
   (`XcodeBuildSettings.evaluated(levels:…)`) are the layer's, used by both. Built before
   M3, so dynamic frameworks, extensions and tests (M3, M6) arrive through what the Xcode
   converter already builds. Milestone 8's first half is therefore done.
2. **One ProjectDescription.** Semel keeps the single release it pins (4.219.0); a project
   written against a newer API fails to compile until Semel moves its pin.
3. **Manifests are hermetic.** No `TUIST_*` variable reaches a manifest: the loader asks the
   runner for none, and the runner makes a tool's environment rather than inheriting the
   server's. A manifest reading `Environment.x` sees its default; a project that relies on
   a `TUIST_*` variable must change to build with Semel (say, a value in `Tuist.swift` or a
   helper instead).
4. **One namespace for building for the Mac.** ProjectDescription — and in M2 the
   project's ProjectDescriptionHelpers — compile and link under `host.swift`
   (`HostBuild` in SemelNodeKit; docs/swift-packages.md, "Building for the Mac"), which
   replaces `tuist.descriptionCompiler` and `tuist.descriptionLinker`. Package macros are
   the next to move there: today a macro is built only in a build for macOS, under the
   platform's namespaces and sharing its compiles with the products; building them under
   `host.swift` in every build needs host variants of the macro closure's compiles in
   `SwiftFormulaConverter`, and a host namespace for clang for swift-syntax's C shims.
5. **A static target's archive is not a product.** A static framework or library is its
   compile: its module reaches what imports it and its objects the application or test
   bundle that links it, and nothing publishes the archive.
