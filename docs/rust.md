# Rust crates in a Swift package

A package's binary target may be a Rust crate's library: an `.xcframework` a script builds
with cargo. Semel can build the crate instead. It needs a Rust toolchain (`rustup`) with the
Apple targets the builds name.

## `semel.rust`

A `semel.rust` beside the package's `Package.swift` says:

- which target;
- where the crate is, and which of its files are sources;
- for a crate with UniFFI bindings, the binary that generates them and where the generated
  Swift belongs.

```
binaryTarget=chat_coreFFI
crate=rust
sources=Cargo.toml,Cargo.lock,uniffi.toml,uniffi-bindgen.rs,src/
library=chat_core
bindgen=uniffi-bindgen
bindgenFeatures=bindgen
swiftBindings=Sources/ChatCore/Generated
```

## Vendoring

`semel-swift prepare` vendors every crate's dependencies with `cargo vendor --locked` into
`Dependencies/Cargo`, and locks the folder as it locks a Swift package (see
[Dependencies](dependencies.md)).

## What is built

The converter puts a `CargoLibrary` where the binary target's slice would be. Cargo, offline
and pinned to the lock, builds the static library for the Rust target of the platform's
triple (`aarch64-apple-ios-sim` for an arm64 simulator). rustc records the sandbox as
`/semel`, so two runs write the same bytes.

With `bindgen`, a `UniffiBindgen` runs the crate's own binary on the Mac over the library and
publishes:

- the Swift, which the target holding `swiftBindings` compiles in place of the checked-in
  copy;
- the header and module map the library carries.
