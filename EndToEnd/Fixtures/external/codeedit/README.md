# The `codeedit` overlay

Two files from [CodeEdit](https://github.com/CodeEditApp/CodeEdit) at commit
`fa2aebd86373211c78626074b53ab75010767575`, at their paths in that checkout, laid over the
clone by the end-to-end harness before `prepare` (`Projects.codeEdit`, B-77). The commit
does not compile under Swift 6.4 (Xcode 27.2) — in Xcode as well as in Semel — and no
later commit fixes it. Each change is the smallest that compiles and means what the
original meant under the compilers it was written for:

- `CodeEdit/Features/Editor/TabBar/Tabs/Views/EditorTabsOverflowShadow.swift` — the
  `.background(…)` call passes `alignment: .center`. Answers `error: ambiguous use of
  'opacity'` (line 38): a `LinearGradient` is both a `View` and a `ShapeStyle`, each has
  an `opacity(_:)`, and `background` takes either. Naming the alignment, which is the
  default, leaves only the overload that takes a view, so the gradient is the same view
  at the same opacity, centred as before.
- `CodeEdit/Features/CodeEditUI/Views/KeyValueTable.swift` — the initializer's first two
  lines read `self._key = State(wrappedValue: key ?? "")` and the same for `value`, in
  place of `self.key = key ?? ""`. Answers `error: variable 'self.keyColumnName' used
  before being initialized` (lines 40 and 41): Swift 6.4 no longer reads an assignment
  to a `@State` property before every stored property is set as the initialization of
  its storage, which is what earlier compilers made of it. The new lines write that
  initialization out.

`LICENSE.md` is CodeEdit's own, unchanged, laid over the checkout's identical copy: the
files are under its MIT license. This `README.md` is the overlay's and is not laid over
the clone.
