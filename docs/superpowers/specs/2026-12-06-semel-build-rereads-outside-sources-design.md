# `build` keeps the sources it reads outside the folder current (B-110, residual 1)

Status: design and "As built", 2026-12-06. Follows
`2026-09-26-semel-clone-and-build-design.md` and closes its last residual.

## What happens today

`build <folder>` pushes the folder, and follows what the settle reports **missing**: a
source a node needs and nobody has pushed is pushed from the tree, with the line
`hello/hello.fmla needs ../clang.cfg`. From then on that file is held, and `build` never
looks at it again. A toolchain moves, the machine file beside the folder is rewritten,
and the next `semel build hello` reports no errors over products built from the old one.

Nothing was rebuilt, because the engine was never told. The same holds for an edit in a
package beside the built folder that the first build followed into. The user has to know
which files the first build pushed for them, and push those by hand.

## The question

How far does `build` reach, unasked, into sources outside the folder it was given?

## Decision

**`build` re-pushes the sources outside the folder that the folder's projects read, where
the disk differs from what the engine holds.** Read means: reachable upstream, through
wires, from the builder of a formula in the folder. Said each time, as the first follow
is:

```
hello/hello.fmla reads ../semel.machine.config, which has changed
Push file: semel.machine.config
```

The rules are the follow's own, carried over:

- **Only what the graph reads.** The first follow pushed what a node reported missing by
  name. This pushes what a node is wired to by name. Both are the graph's statement, and
  neither is a guess about what lies beside the project. A folder beside it that nothing
  in this build reads stays where it is, however much of it has changed, and whoever
  pushed it.
- **Only under `base`.** A path in the input file system is one by construction.
- **Only what exists, and only what differs.** A source gone from the disk stays held: a
  push only adds. A source the engine holds as the disk has it is not sent and not named.
- **A folder is pushed as a folder.** When the graph reads a folder (its manifest, its
  subtree, its root), a new file in it is a change the graph should see, so the folder is
  compared and pushed whole, as `push <folder>` does it: one request for its roots, and
  only the files that differ are sent. A file read from a folder nothing reads is pushed
  alone.
- **Never a folder that contains the built folder.** A node that reads the tree's root —
  to list it — does not make `build hello` a push of the whole tree. Files read singly
  from such a folder are still compared singly.
- **Never what a node only holds.** The project finder holds every builder in the graph
  and reads none of them; a walk through it would reach every project there is. A wire
  into a holding port is not followed.
- **Before the first wait.** A stale machine file would otherwise cost one settle built
  against it and a second against the new one. The read set is the graph's as the last
  build left it. It is asked again in each round of the follow, so a source a round
  newly wired, held from long ago and since changed, is caught in the next.
- **`--no-follow`** turns it off with the rest.
- **Client side.** The server says what is read; the client reads the disk. The daemon
  never does.

## What was weighed and not chosen

- **Every held source outside the folder that changed.** Simple: no walk, one comparison
  of the tree. But it is the mirror `semel-watch` is, under another verb: `build hello`
  would push another project's edits and build them, and a large unrelated tree beside
  the project would be folded from the disk on every build. The first follow's rule was
  "only what the graph asked for", and this would be the first place `build` breaks it.
- **Only what `build` itself followed, remembered by the client.** Narrowest, and no new
  request. But the memory is the client's and the truth is the graph's: a file the user
  pushed by hand, a graph reset, a second client, a formula that no longer reads the
  file, and the two disagree. The residual would stay for anyone whose first push was not
  a follow.
- **Only `semel.machine.config`.** The example in the backlog, and a special case of the
  rule above: it would leave a dependency beside the folder exactly as stale.
- **Have the machine file's writers push it.** Right for those commands and worth doing
  on its own, but it closes one file, not the residual, and not a file edited by hand.
- **Removing what the disk no longer has.** A push only adds; `semel-watch` mirrors.

## Cost

Measured 2026-12-06 on a debug build, so the times are upper bounds.

**What a build adds.**

| | |
|---|---|
| Requests | `sourcesRead` twice (before the first wait, and in the follow's first round); one `folderChildren` for all the files read outside; one `contentRoots` per folder read outside |
| Disk | Each file read outside is hashed. Each folder read outside is folded, as a push of it folds it; a folder that has changed is folded again by its push |
| Server | The walk below, in one read snapshot |

**The walk.** Two queries a node — its row, its incoming wires — over the part of the
graph upstream of the folder's builders:

| Graph | One walk |
|---|---:|
| C++ fixture, 17 to 45 nodes | 1 to 5 ms |
| Swift fixture, 13 to 47 nodes | 2 to 3 ms |
| 3,000 products over one shared file: 6,008 nodes, 9,003 wires | 244 ms (41 µs a node) |

On that last graph a `build` that changes nothing took 13.3 s, of which the two walks
are 0.49 s, 3.7 %. The same build with `--no-follow` took 9.6 s; the rest of the
difference is the follow as it already was, and was not measured apart.

The walk is linear in the graph it covers, and a build walks it twice. It is the cost to
watch on a very large graph: the second walk could be dropped for a settle that scheduled
nothing, and the two queries a node could be one over the wire table. Neither is done
here, because at the sizes measured the walk is a few percent of a build that does
nothing else.

## As built (2026-12-06)

- `SemelCore/SourcesRead.swift`: `SourcesRead.outside(folder:)`, one read snapshot. It
  starts from the `ProjectBuilder`s whose formula file is below the folder, walks the
  wires upstream, and keeps the `StaticFile`s holding a value and the pinned `Folder`s of
  `input:` that are not below the folder. A source below a read folder is left to that
  folder; a folder containing the built one is dropped.
- Protocol 36: `sourcesRead(folder:)`, answered by `sourcesRead` with a JSON array of
  `ReadSource` (path, file or folder) in the body.
- `FilePlugin.sourcesChangedOnDisk`: the comparison a push makes, made before one. Files
  by hash and mode against `folderChildren` of their folders, one request; a folder by
  its root against `contentRoots`.
- `CommandInterpreter.build`: after the push of the folder and before the first `wait`,
  and again in each round of the follow, for the sources not yet compared in this build.
  Each changed source gets its line and its own `push`.
- `semel-watch` calls the follow without this: it mirrors its folders itself, and a
  comparison in each round would compare what it has just mirrored.
- `BuildRereadsOutsideSourcesTests`, nine builds over a live loop: a changed file and a
  changed or grown folder are pushed again and the product follows; an unchanged file is
  neither pushed nor named; a file nothing reads, a file another project reads and a
  folder containing the built one are left alone; `--no-follow` and a file gone from the
  disk change nothing. With the comparison switched off in `build`, the three tests that
  expect a push fail on the stale product and the other six pass.

## `semel-watch` (2026-12-06)

The watcher followed a source outside its folders in only when a settle reported it
missing, and watched it from then. Started over a graph that already held one, it followed
nothing, so it neither watched the source nor pushed it when it changed.

Now, whenever it mirrors everything — at launch, and after a reconnection — it asks
`sourcesRead` for each watched folder before it plans, one request a folder. In the
mirror's batch, after the folders' pushes and before `commit`, it pushes the sources the
disk holds otherwise, with `build`'s line, and it watches every source answered from then
on. One batch, so one settle: a stale machine file is not built against first. The launch
line names the sources beside the folders, since they are watched as the folders are.
`--no-initial` asks and watches, and pushes nothing.

- **Compared as `build` compares, not mirrored.** A source is added to the filter after
  the plan: as a watched root in it, the mirror would push it changed or not, printing a
  `[no change]` line for each, and remove it when the disk lacks it. At launch the watcher
  removes nothing outside its folders, and a push only adds. After launch it is watched,
  and a save or a removal of it is a batch like any other.
- **Not what lies in a watched folder.** The mirror has just pushed it.
- **Not what lies in a locked folder.** The watcher leaves a locked folder alone, as it
  does one below its folders: a push of one changed without its lock would have the barrier
  refuse the whole launch batch. Asked with one `inputHolds` per folder on the way to each
  source, which is none for a machine file at the base.
- Built on two entry points of `CommandInterpreter`, the ones `build` uses:
  `sourcesRead(outside:)` and `pushSourcesChangedOnDisk(_:readBy:)`.
- `WatcherTests`: a source changed before launch is pushed in the one launch batch and
  named; an unchanged one is neither; a save of one after launch is pushed; `--no-initial`
  watches without pushing; a changed source in a locked folder leaves the launch batch
  committed. Without the change in the watcher, the first, third and fourth fail; without
  the lock check, the fifth fails on the refused batch.

## What it leaves

- **Names appearing in a folder that contains the built folder.** A formula that lists
  its parent sees a new file there only once someone pushes it.
- **A wire into a holding port.** Nothing upstream of a builder has one today (only the
  project finder declares one, and no node reads the finder), so the rule that such a
  wire is not followed has no test that fails without it.
- **A folder with no formula in it** has no builder, so it reads nothing here, and nothing
  is compared.
