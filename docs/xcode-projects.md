# Building an Xcode project

An `.xcodeproj` is converted the way a package is: a formula names it.

```
// semel.fmla, beside IceCubesApp.xcodeproj
include XcodeProjectConverter(path: <IceCubesApp.xcodeproj>, root: <.>, configuration: 'Debug', sdk: 'iphonesimulator').formula
```

The converter is an Apple platform node, not part of the engine. It reads the project file
and the xcconfig files it names, evaluates the build settings the way Xcode layers them,
walks the application target's folders, and emits the formula for its bundle.

## Build settings

Settings a build is given on `xcodebuild`'s command line go in `buildSettings`, as the same
`KEY=VALUE` words, over every level of every target:

```
XcodeProjectConverter(path: <App.xcodeproj>, root: <.>, configuration: 'Release', sdk: 'iphoneos', buildSettings: 'TESTER_BUILD=YES')
```

## Tests

With `tests: 'true'`, the test bundles are built too, laid out as Xcode lays them:

- each unit-test bundle the application hosts is in its `PlugIns/`, linked against its
  executable;
- on the simulator, each UI-test bundle is in a runner of its own, `<Bundle>-Runner.app`,
  made from the platform's `XCTRunner.app`.

`xcodebuild test-without-building -xctestrun` runs them from there.

## Sources and headers

A target's sources are its synchronized folders, or the files its sources phase lists.
Swift is compiled as one module. Objective-C, C and C++ go through clang a file at a time.

Each file finds headers the way Xcode's header map finds them: every header the project
references, by name and as `<Product/Header.h>`. On top of that:

- `GCC_PREFIX_HEADER` is forced in;
- the Swift's `SWIFT_OBJC_INTERFACE_HEADER_NAME` is beside them;
- `HEADER_SEARCH_PATHS`, `USER_HEADER_SEARCH_PATHS` (a `/**` entry recursive) and
  `FRAMEWORK_SEARCH_PATHS` are read as folders of the project;
- a file's own `COMPILER_FLAGS` come after the target's.

## Frameworks and libraries

- The frameworks phase's SDK frameworks and libraries are linked by name.
- A framework or library in the project's tree is linked as the files it is.
- A framework target of a referenced project (`PBXReferenceProxy`) is built from that
  project — its `MODULEMAP_FILE`, `SWIFT_INCLUDE_PATHS`, install name and versions read — and
  embedded as a versioned framework where a copy-files phase puts it.
- A command-line tool of the project that a Mac app's copy-files phase copies is built,
  signed by itself and copied there.

## Other inputs

- A lexer description (`.l`) in a sources phase is run through `lex`, and its scanner
  compiled with the target's sources.
- A Core Data model is compiled by `momc` into the bundle's resources.
- The asset catalogs are compiled with `ASSETCATALOG_COMPILER_APPICON_NAME`,
  `…_GLOBAL_ACCENT_COLOR_NAME` and `…_WIDGET_BACKGROUND_COLOR_NAME`, which actool names in
  the plist.
- A generated plist takes every `INFOPLIST_KEY_*` setting that is not empty, with `…_iPad`
  and `…_iPhone` as their `~ipad` and `~iphone` keys.

[FUTURE.md](../FUTURE.md)'s B-77 lists what each roster project asked for, and what is still
not read.
