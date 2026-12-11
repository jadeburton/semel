# The prompt and its commands

`semel` opens an interactive prompt against the engine, `semelserv`, which holds the graph
and does the work. `help` lists the commands at the prompt. This page is the reference for
all of them.

- [The engine and its home](#the-engine-and-its-home)
- [The progress line](#the-progress-line)
- [Navigation](#navigation)
- [File operations](#file-operations)
- [Paths](#paths)
- [Build engine](#build-engine)
- [Errors and explanations](#errors-and-explanations)
- [The cache](#the-cache)
- [Session](#session)
- [Scripting](#scripting)

## The engine and its home

When no engine is running, `semel` starts one: the `semelserv` beside its own executable,
links resolved. It leaves it running for the next `semel`, and `semel stop` ends it. The
engine's log is `semelserv.log` beside the graph.

Everything the engine persists — the graph database and the object store — lives under
`~/Library/Application Support/semel`, whatever directory it was launched from. The banner
prints the database path, and the base directory the session reads the disk from (`base`).

Environment variables change where and how hard the engine works:

| Variable | What it sets |
|---|---|
| `SEMEL_HOME` | The root everything is persisted under. Tests give each server a home of its own this way. |
| `SEMEL_SOCKET` | The daemon's socket. |
| `SEMEL_JOBS` | How many nodes the engine computes at once — every running tool is a process. The core count unless set. |
| `SEMEL_MACHINE_JOBS` | How many tools every engine of the user runs at once between them, through lock files in the user's temporary folder. The core count unless set: one engine per agent's worktree shares the machine rather than each taking all of it. |
| `SEMEL_PROGRESS` | `full` for the progress dashboard, `0` to turn the progress line off. |
| `NO_COLOR` | Turns colour off in the error report. |

The banner prints the first four.

## The progress line

While `wait`, `build` or `commit` blocks at a terminal, one line shows where the settle
stands: nodes running, nodes pending, nodes done. It is redrawn in place and erased before
the settle summary prints. `watch` shows it after a bare `push` until a key is pressed.

`SEMEL_PROGRESS=full` makes it a dashboard: the same line, then one line per node
computing now — its type, its name, how long it has been running. A pipe never sees either,
and `SEMEL_PROGRESS=0` turns it off at a terminal.

## Navigation

| Command | Description |
|---------|-------------|
| `ls [path]` (`list`) | List nodes in the current directory, each with its state right-aligned in one column (below) |
| `cd [path]` | Change current directory |
| `pwd` | Print current location |

The states `ls` shows:

- in `output:`, a product is `[up to date]`, `[pending]` or `[in error]`;
- in `input:`, a source is `[not pushed]` or `[removed]`, and says nothing when it is there;
- `[unreferenced]` is a name nothing reads.

Use `-i` / `--input` or `-o` / `--output` flags to target the input or output file system:

```
ls -o
cd -i sources/
```

## File operations

| Command | Description |
|---------|-------------|
| `push <path> ...` | Push files or directories from disk into the input file system |
| `put <path> ...` | Push, and in the same batch remove what the input file system holds there and the disk no longer has |
| `rm <path> ...` (`remove`) | Remove files or directories from the input file system |
| `cp [-i\|-o] <src> [dest]` (`copy`) | Copy a file out of the internal file system to disk |
| `export <folder> --into <dir>` | Copy every product under `<folder>` of the output file system into `<dir>`, keeping the tree below it |

Paths support wildcards (`*`, `**`, `?`):

```
push src/**/*.swift
rm build/**
```

**`push`.** Several paths are one push and one report. A push only adds: a file gone from
disk stays in `input:` until `rm` removes it, and the push names it (`Not on disk, kept`).

**`put`** is that push and that `rm` in one batch, so the engine settles once. Below each
folder it pushes, it removes what `input:` holds and the disk no longer has; a path it names
outright that is gone from the disk is removed too. It says what it takes out before the
push's own lines:

```
> put App
Taking out 1 file and 1 folder the disk no longer has: App/Retired/, App/old.swift
Push folder: App
Push file: App/file1.swift
Push file: App/file10.swift [no change]
…
```

What it reaches is what `push` reaches: a pattern matching a folder puts that folder whole.
`put .` puts the base as one folder, so a file gone from its top level is taken out too. A
path still on the disk is never removed, a dot-named one the walk skips included, unless a
[`.semelignore`](#leaving-paths-out-semelignore) leaves it out. The name is HTTP's: a PUT
replaces what is at a path, where a push adds to it.

A folder holding something a push leaves out — a build's export folder (`semel-out`, or
an `--into` folder inside the tree), a named pipe, socket or device, a link to nothing or
to a folder above it, a folder the disk will not list — is refused whole, since `input:`
could not be made to look like the disk there. Nothing is sent or taken out; put a folder
below it instead, or `push`, which leaves them out without a word:

```
> put .
put: . holds what a push cannot send: semel-out/ (a build's export folder); nothing was put
```

A push is a batch of its own, so one that changes a locked folder without its lock is
refused whole. A path or pattern reaching into a locked folder, or naming its lock, pushes
that folder whole. See [locked folders](dependencies.md#locked-folders).

**`rm`** is the one way a source leaves `input:`. However many files it names, it is one
batch and one settle. Nothing that reads a removed file runs a tool over it: a node a
formula still names says the file `has been removed`. What only the removed files held is
deleted in that settle.

### Leaving paths out: `.semelignore`

A push takes everything below the folder it is given except dot-named names. A tree that
keeps large files no build reads beside its sources — a release's symbol maps, recordings, a
tool's cache — would have every engine it is pushed to hash and store them, and keep them,
since a push only adds. A file named `.semelignore` in any folder of the tree lists paths
below that folder to leave out:

```
# android/.semelignore
# Release symbol maps: written by each release build, read by no formula.
/mappings/
```

A path left out is not there for a push, exactly as if it were not on disk: `push`, `put`,
`build`'s pushes and its follow of a formula's inputs, `semel-watch`, and the fold
`semel-swift prepare` records in a lock all read the tree the same way. A formula that names
one finds it missing.

The syntax is a small subset of `.gitignore`'s, and every line outside it is an error:

| Line | Means |
|------|-------|
| blank, or starting with `#` | nothing |
| `name` (no `/` but a trailing one) | that name at any depth below the file's folder |
| `/path`, or `a/b` (a `/` at the start or in the middle) | anchored to the file's folder |
| trailing `/` | folders only |
| `*` | any run of characters within one name, a leading dot included |
| `**` as a whole segment | any number of folders: `**/build`, `a/**/b`; `a/**` is everything below `a` |

Leading and trailing white space is not part of a pattern. Refused, naming the file, the line
and why: `!` (there is no negation), `\` (there are no escapes), `?` and `[`, `**` inside a
name, an empty segment (`a//b`) and `.` or `..` as a segment. With no negation, a folder
that is left out is never entered, and nothing below it can be brought back — which
`.gitignore` does not allow either. A file that does not read refuses the push whole:

```
> push app
push: app/android/.semelignore: line 2: '!mappings/42/' starts with '!', and a .semelignore leaves paths out only: no line brings one back; nothing was sent
```

The rules in a folder are its own file's after those of the folders above it, up to the
base. A pattern matches the path a push names, never what a link points at: a link whose own
path matches is left out, and one that does not is pushed and walked as always. The
`.semelignore` itself is pushed, as any source is, and no pattern leaves it out.

A locked folder (`F` beside `F.semel-lock`) starts afresh: the files above it do not reach
inside it, since its lock records the copy as `prepare` folded it alone, and only the
`.semelignore` files inside it count — for the push and for the lock alike. A pattern above
it can still name the folder itself, which leaves it out whole; leave its lock out with it,
or the barrier refuses the lock for a folder `input:` does not hold.

A push of a folder takes out of `input:`, in its batch, what the server holds there that a
`.semelignore` now leaves out, and says so before its own lines — the file is a statement
about what is not a source, as a new lock is about its folder:

```
> push app
Taking out 1 folder a .semelignore leaves out: app/android/mappings/
```

A path named outright that is left out is said to be (`push: …: left out by
app/android/.semelignore line 2: mappings/`), and taken out when the server holds it.
`semel-watch` pushes nothing below a path left out, and an edit to a `.semelignore`
mirrors and pushes its folder, so what a new line names goes and what a removed line named
comes back. What is taken out is given back by the object store at the next idle
([`collect`](#collect)).

**Why not `.gitignore`.** Projects ignore in Git exactly the files a build must not commit
but often must read: the vendored copies `semel-swift prepare` writes into `Dependencies/`,
generated sources, local settings files. Leaving those out of `input:` would break the
builds that need them, so what a push leaves out is said in a file of Semel's own.

## Paths

A path is one of two kinds.

**A path on disk** is what `push` sends, and the folder `build` and `watch` take. It is a
place under the base:

- relative, it is read from the current directory;
- absolute or from `~`, it is that place, written as it is or with symbolic links resolved
  (`/var/…` and `/private/var/…` alike);
- a place outside the base is refused, `..` past the base's root included, rather than read
  as the file of that name inside it;
- the base itself, or `.` at its root, pushes everything at the root.

**A path in the internal file system** is what `rm`, `cp`, `ls`, `cd` and `export` take. It
is read from the current directory, a leading `/` being the root, with `.` and `..` folded
as a shell folds them.

A destination on disk — `--into`, `cp`'s destination — is read from the directory `semel`
was started in. A path with a space is quoted at the prompt: `push "my folder"`.

## Build engine

| Command | Description |
|---------|-------------|
| `build <folder> [--into <dir>] [--no-follow] [--verbose]` | `push <folder>`, `wait`, `errors` in one word, then `export` (below) |
| `wait` | Block until the build has settled: every scheduled node processed, nothing asking for another pass |
| `watch` | Show the progress line without committing to a wait (below) |
| `watch <folder> [--into <dir>] [--only <pattern>]... [--except <pattern>]... [--verbose]` | Start a [`semel-watch`](watch-and-monitor.md) for the session's base and that folder, as a child of the prompt. One per session — a second replaces the first |
| `unwatch` | Stop the watcher `watch <folder>` started; `quit` stops it too |
| `n` / `nudge` | Force-reschedule all nodes for re-evaluation |
| `check` | Walk the graph and report every invariant that does not hold (below) |
| `d` / `debug [<cache key>]` | Dump the full graph state, or the key material a cache entry was keyed on |
| `t` / `tools [prefix] [--platform <p>]` | List the installed tools as config settings, one block per namespace |
| `reset [--cache]` | Discard everything derived and rebuild it from the input file system |

### `build`

`build` is `push <folder>`, `wait` and `errors` in one word, then `export` — to `--into`, or
to `semel-out/<folder>` under the base.

The report ends with a summary line counting the errors and the products the graph holds:

- `no errors · 5 products up to date`
- `1 error · 2 of 5 products up to date`
- `1 error · no products`, when there are none

With errors, the summary also says what became of the export: `nothing exported` when a
product is not up to date, and `exported to <dir>` when every product is. With `--into`,
the products that are up to date are exported: `3 of 5 products exported`. The exit status
is non-zero whenever there are errors.

`build` follows the formula's inputs within your tree. A source the settle reports as not
pushed — the `semel.machine.config` beside the folder, or a path dependency beside a
package — is pushed with a line saying which formula asked, and the build waits again.
From then on `build` keeps it current: a file or folder outside the built folder that its
formulas read, and that has changed on disk since it was pushed, is pushed again, with a
line saying which formula reads it. What nothing in the build reads is left alone.
`--no-follow` pushes the folder alone. `--verbose` adds the engine's facts under each
error.

### `watch` with no folder

`watch` alone shows the progress line until any key is pressed, which leaves the settle
running and says where it stood, or until the settle ends, which prints its summary and
`Settled.` as `wait` would. It needs a terminal on standard input; in a script it says so
and returns.

### `watch <folder>`

It pushes what you save, after two quiet seconds. With `--into` it exports what is up to
date after each settle, and says what it exported on the error report's summary line. Its
lines interleave with the prompt's; the settle summaries and error reports are the
prompt's own.

### `check`

`check` reports an invariant that does not hold: a wire whose endpoint is gone, a product
nothing produces, a manifest disagreeing with its folder. It repairs nothing; `reset` is the
repair.

Ask it of a settled graph (`wait`, or after `build`). A node the engine is still wiring has
no wires yet, and the reply says how many nodes were still scheduled.

### `debug`

Given a cache entry's key, `debug` dumps the key material that entry was keyed on: the text
whose sha256 is that key. Two machines that disagreed about a build can then diff two texts
rather than two hashes.

### `tools`

A prefix narrows the list to namespaces starting with it (`tools clang`). It is a report
only: the machine's half of the configuration is written outside Semel, by `semel-clang` or
`semel-swift prepare`.

### `reset`

`reset` copies the discarded graph aside first. The cached builds are kept, so the rebuild
is a pass of cache lookups; `--cache` discards those too.

## Errors and explanations

| Command | Description |
|---------|-------------|
| `e` / `errors [<product>] [--verbose]` | What is in error, and why, product first |
| `explain <path>` (`why`) | Why the last settle did what it did to a product |

### `errors`

The report has one heading per set of products that share the same errors, by file name,
three named and the rest counted, in path order. A tree product is named by its folder:

```
IceCubesApp.app:
libConversations.a, libExplore.a, libLists.a and 2 more:
```

Under a heading, each error is listed in the order of its first line:

- the diagnostic as the tool wrote it, with `input:/` written as the path below the base so
  a terminal makes it a link;
- what it belongs to: `target:`, `product:`, `package:`, `resource:`, `formula:`,
  `project:`, `source:`;
- where the engine can state one, the thing to change: `re-lock with:`, `missing:`, `set:`,
  `register:`, `write with:`, `vendor with:`.

An error printed under an earlier heading is its first line and `(above)` under a later
one. Errors no product needs come last, under `no product:`, a heading left out when the
graph holds no products. What carries a failure downstream is never listed.

The summary line ends it:

- `1 error · 2 of 7 products up to date`
- `3 errors · no products up to date`
- `1 error · no products`

With no errors it is the whole answer: `no errors · 5 products up to date`.

A removed `semel.machine.config` is said as the machine's configuration gone, with the
command that writes it again: `write with: semel-swift prepare <folder>`.

Given a product (`output:/Packages/libModels.a`, `-o Packages/libModels.a`, or relative to
the current directory) or a tree product's folder, `errors` shows that product's heading
and its errors alone, filtered by the server. A product no error stops says
`libModels.a has no errors.`, and a path that is no product is an error naming it.

`--verbose` adds the engine's facts under each cause: the node, its ports and how many
nodes carry it. The report is in colour at a terminal unless `NO_COLOR` is set. Every error
the prompt prints starts with ❌.

### `explain`

`explain` takes a product: `output:/hello/hello`, `-o hello/hello`, or a path relative to
the current directory. It lists the nodes upstream of it that ran and the ones the cache
answered, each with the wires whose values changed for it, down to the pushed files that
changed.

The record is the last settle's only, kept in memory. A restart forgets it, and `explain`
says so.

## The cache

| Command | Description |
|---------|-------------|
| `cache` | List every cached build, largest first |
| `cache limit [<size>]` | Show the cache limit, or set it |
| `cache server <host:port>` / `cache server --none` | Name the [shared cache](shared-cache.md) this engine reads from and writes to, or none |
| `cache identity <name>` / `cache identity --none` | The name this engine gives the shared cache when it connects |
| `collect` | Delete every object in the store that nothing refers to |

### `cache`

Each line is one cached build:

- the bytes it alone holds in the store — an object another entry or a pushed file also
  holds is not its to give back;
- its cost, its node type and its key;
- whether a node of the graph holds values from it, or the last settle used it.

Above them, `cache` says what the cache holds against its limit and, when the home names a
shared cache, where it is, how the connection stands and what it has done. Below them, it
says what the last trim evicted.

### `cache limit`

A size is a number of bytes, or one with `K`, `M` or `G` after it (`512M`, `20G`), in binary
units. The limit is 10 GB until one is set.

It is a setting of the engine, not of a build: it is kept in `semel.engine.config` beside
the graph, read by `semelserv` when it starts, and enters no build's input and no cache key.

After every settle the engine evicts until the cache is under its limit. It takes first the
entries with the lowest cost per byte among those the last settle did not use, then among
those it did, and never an entry a node of the graph holds values from. It says what it
evicted, and the collector gives the bytes back. A limit below what the cache holds evicts
at once.

### `cache server` and `cache identity`

Both are kept in `semel.engine.config`, as `cache.server` and `cache.identity`. A server is
put in force at once: the engine connects on a thread of its own. Until it has, or while the
server is unreachable, every lookup is a local miss. With none, the engine is its local
cache alone.

The identity is asserted, not authenticated. Changing it connects again under the new name.

### `collect`

`collect` deletes every object that no port, cached build, artifact snapshot or archived
graph refers to, and no tree or content-root document that a referenced object is. It says
how many went and how many stayed.

The engine runs the same collection itself at idle, once after launch and then whenever the
store has grown, or the sources removed from `input:` have let go of, 64 MB between them. An
object younger than a minute is never collected.

## Session

| Command | Description |
|---------|-------------|
| `base [path]` / `base --forget` | Show or set the external base directory `push`, `build` and `export` read the disk from |
| `begin` … `commit` | Hold the engine between several pushes so it settles once, on the `commit` |
| `checkpoint [<name>]` | Name the tree `input:` holds, and print its hash |
| `checkpoints` | Every checkpoint, by name, with the hash it names |
| `restore <name>` | Make `input:` the checkpoint's tree again |
| `q` / `quit` / `exit` | Exit, stopping the watcher `watch <folder>` started |

### `base`

A base that is set is remembered in `semel.base` in the Semel home. The next `semel` starts
from it while the directory exists, and the banner's `Base:` line says `(remembered)`.
Otherwise it starts from the current directory. `--forget` removes the file and leaves this
session's base as it is.

### `begin` … `commit`

Every `push` already holds the engine for its own files; a batch is for a script whose tree
arrives over several commands. `commit` also waits for the settle, and `wait` refuses while
a batch is open.

The outermost `commit` refuses the whole batch, and puts `input:` back as it was before
`begin`, when the batch changed a [locked folder](dependencies.md#locked-folders) without
bringing the lock the folder then matches. No batch is open after a refusal.

### Checkpoints

A checkpoint names the tree `input:` holds — its content root, one hash — as `latest` unless
a name is given. A checkpoint is a value, not a moment: two checkpoints of one tree are one
hash, whenever they were taken, and nothing lists them by time.

Checkpoints are kept in the graph's database. Every object below one is already in the
store, so recording one copies nothing.

`restore` pushes files, links and modes where they differ, and removes what the checkpoint
lacks, in one batch. It goes through the locks like any other batch, and waits for the
settle it causes, which every node downstream answers from the cache.

## Scripting

Commands can be prefixed with `semel` (e.g. `semel ls`) for scripting.

Given arguments, `semel` runs each one as a command line instead of opening the prompt, and
exits non-zero if any command reported an error. That makes it a build step:

```sh
semel 'base /path/to/repo' 'build Packages --into ./out'
```

The errors that count include one a `wait` in this run reported at settle, printed through
the idle-time report rather than an explicit `errors`. The daemon does not repeat that report
across runs, so a bare `push`/`wait` against a graph already broken the same way prints
nothing.

A scripted run starts from the remembered base as the prompt does. Its own `base` replaces
it and is remembered in turn, so a script that means the directory it runs in says
`base .` first.
