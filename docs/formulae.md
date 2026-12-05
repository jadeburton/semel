# Formulae

A `.fmla`, or formula file, declaratively describes one or more products and what each
product comprises.

Formula files describe the build graph's structure and identity. They should avoid holding
much configuration, such as compiler arguments: that is kept in separate configuration files
and referenced from formula files.

## For-each

A *for-each* makes one wire per file. `{f: <*.c>} "%%f%%.o": …` iterates the paths the
pattern matches, sorted. Literal paths may stand beside patterns.

- `*` and `?` match within one name, so `<src/*.c>` is the `.c` files in `src` and none
  below it.
- A `**` segment matches zero or more folders, so `<src/**/*.c>` is every `.c` file at any
  depth under `src`, `src` itself included, and `<src/**>` is every file under it.
- A wildcard never enters a hidden folder or matches a hidden file. A folder written out
  before the first wildcard is taken as written.
- `%%f.0%%` is what the first `*` matched, in the file's own name when a `**` comes before
  it.

The `clang` prelude's `sources:` folder is read with `**`, so
`clang.executable(sources: <src>, …)` compiles `src/lib/*.c` too.

An `except` clause takes the same kind of items and leaves out every path they match. The
files a folder should not contribute are then named, rather than all the others:

```
objectFiles: [{f: <*.c> except <lua.c>, <onelua.c>, <ltests.c>} "%%f%%.o": clang.compiled(file: f, settings: settings())]
```

## Products that are folders

A product name may contain slashes, so a folder can be a set of products under one name:
`product 'Hello.app/Hello'`, `product 'Hello.app/Info.plist'`.

Sometimes a tool decides the file set itself: an asset catalog compiles to `Assets.car` plus
one PNG per icon size. Its node then puts a *tree* on one port — a manifest of files with
their content and modes — and a product named with a trailing `/` publishes every entry of
it:

```
product 'Hello.app/' = AssetCatalogCompiler(...).files
```

The files appear once the tree has, the way a wildcard's matches appear once the folder has
been read. Two products at one path are an error.

A folder that collects what several tools wrote takes one tree product, merged first:

```
product 'Hello.app/' = TreeMerger(input: ['assets': assets().files, 'strings': strings().files]).files
```

Files a formula names are put into a tree with `TreeBuilder`, each under its wire's name and
with the mode of the file it came from. A linked executable stays executable, and a pushed
file keeps the mode it was pushed with, so a whole app bundle is one tree product.
`include 'apple'` spells it:

```
product 'Hello.app/' = apple.bundle(
    executable: swift.executable(sources: <Sources>, name: 'Hello', settings: settings()),
    name: 'Hello',
    infoPlist: apple.infoPlist(base: <Info.plist>, catalog: <Assets.xcassets>, appIcon: 'AppIcon', settings: settings()),
    pkgInfo: <PkgInfo>,
    resources: apple.resources(catalog: <Assets.xcassets>, appIcon: 'AppIcon', strings: <Resources>, settings: settings())
)
```
