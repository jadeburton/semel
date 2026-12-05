# Dependencies

Semel never fetches anything: every file a build needs has to be inside the input file
system, found by one rule. For a tree of Swift packages, `semel-swift prepare` puts the
dependencies there and writes what the build needs:

```sh
semel-swift prepare path/to/Packages --platform ios-simulator
cd path/to && semel 'build Packages'        # products land in path/to/semel-out/Packages
```

- [Choosing the platform](#choosing-the-platform)
- [Locks](#locks)
- [Locked folders](#locked-folders)
- [A second `prepare`](#a-second-prepare)

## Choosing the platform

The report starts with what the build is for, read back from the `semel.config` the build
reads:

```
Platform: ios-simulator, SDK iphonesimulator 26.5, target arm64-apple-ios17.0-simulator (semel.config written)
```

`prepare` never overwrites `semel.config` or `semel.fmla`, so the platform is decided once:

- with `--platform`, that platform;
- without it, the `semel.config` already there decides, and the line ends
  `(from the semel.config already there)`;
- with neither, `macos`.

A `--platform` the files already there do not build for stops the run before anything is
written. The error names the file, the platform it holds and the remedy: delete it to write
it for the platform asked for, or omit `--platform` to keep it.

For a project, the formula's converter carries the platform as its `sdk:`. A second line
names it (`Converter: sdk iphonesimulator (semel.fmla written)`), and `--platform` must agree
with it too.

## Locks

Beside each copy, `prepare` writes a lock to check in with it:
`Dependencies/GRDB.swift.semel-lock`.

- **`content`** is the Merkle root of the vendored folder as Semel sees it once pushed. Every
  build compares the two. A dependency that has moved since it was vendored stops the build,
  naming the expected and the found hash, rather than being quietly rebuilt against.
- **`version`, `revision` and `origin`** are recorded and never enforced by a build. Which
  version a copy should be is the package manager's question, and `prepare` is where it is
  asked.

To accept a change, run `prepare` again, or put the found hash on the `content` line. A
vendored folder with no lock beside it builds, with a notice saying nothing checks it.

## Locked folders

A folder is locked when a lock is in `input:` beside it:
`Dependencies/GRDB.swift.semel-lock` beside `Dependencies/GRDB.swift`, the rule a build finds
a lock by. The lock is a write barrier.

### What the barrier refuses

A batch that changes anything below a locked folder — a push, an `rm`, a link — lands only
if it also brings the lock the folder then matches, or removes the lock. Otherwise the
outermost `commit` refuses it whole: every path it touched is put back, nothing is built
from it, and it says why:

```
❌ Packages/Dependencies/GRDB.swift is locked, and the batch changes it without a lock it matches: nothing of the batch is committed
  lock: Packages/Dependencies/GRDB.swift.semel-lock
  expected: sha256:9c1f…
  found: sha256:47d0…
  paths: Packages/Dependencies/GRDB.swift/GRDB/Core/Database.swift
  input: as it was before the batch; nothing the batch pushed or removed is there
  re-lock with: semel-swift prepare
```

`input:` is as it was before the batch, and no batch is open. The refusal carries at most
fifty of the paths and counts the rest, and the prompt names five and counts every other
(`… and 20055 more`). So a whole package pushed against its lock is refused in one reply
like any other.

### What the folder lacks

The engine may hold the tree the lock records: it has accepted the copy as its lock
describes it, here or at another path. Then the refusal also names, after `found:`, what the
folder lacks against that tree and what it holds that the tree does not. These are bounded
and counted as the paths are, and a folder on one side only is named once with a trailing
`/`:

```
  not pushed: Packages/Dependencies/Charts/LICENSE
  not in the lock: Packages/Dependencies/Charts/Extra.swift
```

A lock's `content` is a hash `prepare` took of the disk. A copy the engine has never held as
its lock describes it cannot be compared name by name, and the refusal says
`not compared: the engine holds no copy of the tree the lock records, …` instead.

### A push that reaches a locked folder

A push that reaches a locked folder pushes it whole, from the disk, as `push <folder>` does,
and says so first.

For example, `push **/*.*` matches no name without a dot, such as Charts' `LICENSE`, and a
part of a locked folder can only be refused. So the push prints
`Pushing Packages/Dependencies/Charts whole: it is locked` and sends the folder.

A file named below a locked folder, and the folder's lock pushed alone, widen the same way.
Nothing outside the locked folder is added.

### What a push says

A push says what it did once its batch's fate is known.

- Outside `begin` … `commit`, a long push ends `Pushed 20002 files and 1 folder` when its
  batch commits. When the barrier refuses it, the refusal is led by
  `❌ push: 20002 files and 1 folder sent, and none of it committed`.
- Inside a batch it says `Sent 20002 files and 1 folder, pending the commit`, and `commit`
  says `Committed.` or prints the refusal.

A push outside `begin` … `commit` is a batch of its own, so `push` and `build` are refused
the same way. `build` then stops with
`Not built: the push was refused, and nothing was exported.`

A lock that does not parse refuses the batch, naming its line: a folder with a broken lock
is locked shut, not open.

### Re-vendoring

`prepare` writes a copy and its lock together, so a `build` after it pushes both in one
batch and lands. Removing the lock unlocks the folder.

That holds for a copy that lost files too, such as a release that renamed or dropped some.
A push that brings a lock `input:` does not hold as the disk has it also removes, in the
same batch, what `input:` holds below that lock's folder and the disk does not. It says so:

```
Locked anew: Packages/Dependencies/Charts; with the push, taking out 5 files and 1 folder the copy no longer holds: …
```

`semel-watch` does the same on a change to a lock. The removal is part of the push's batch:
if the barrier refuses it, the push says `sent, and none of it committed`, and the removal
is taken back too.

That is the one removal a push makes. A push that brings no new lock only adds, below a
locked folder or anywhere else.

### Changing vendored code on purpose

Take the lock out: `rm` it, and delete it from disk. That is a visible change to review.
`prepare` puts the copy back as the lock describes it.

`checkpoint` and `restore` go through the barrier too: a restore across a re-vendor brings
the old lock back with the old copy.

## A second `prepare`

A second `prepare` touches only what moved. SwiftPM resolves again, and each pin it chose is
compared with the lock beside the copy.

A copy is left as it is, with its lock, when its lock records the same version, revision and
origin, and its folder still folds to the lock's `content`. Its root does not move, and
nothing built from it rebuilds.

A copy is copied and locked again when:

- its pin moved;
- it has no lock, or a lock that does not parse;
- it changed since its lock was written.

The report has one line per package copied, then a count of the rest:

```
GRDB.swift 6.29.3 → 7.0.0, re-vendored
33 unchanged
```

Comparing costs little beside resolution itself: folding all thirty-four of CodeEdit's
copies (808 MB) against their locks takes under two seconds.
