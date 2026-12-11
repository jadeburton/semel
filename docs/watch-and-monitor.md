# Building as you save: `semel-watch` and `semel-monitor`

`semel-watch` pushes a tree into the engine as you save it. `semel-monitor` shows what each
settle did, at the top right of the screen.

## `semel-watch`

```sh
semel-watch /path/to/repo Packages --into ./out --except 'Packages/**/Tests/**'
```

`semel-watch` takes the base and the folders `build` would take. At the prompt,
`watch Packages --into ./out` starts one for the session's base; `unwatch` or `quit` stops
it.

**At launch** it mirrors the folders once, in one batch: it removes with `rm` what `input:`
holds below them and the disk no longer has, and pushes them. It asks which sources outside
the folders their formulas read, as `build` asks, and pushes in the same batch those the disk
holds otherwise, with the line `build` prints:

```
hello/hello.fmla reads ../semel.machine.config, which has changed
```

It watches each of those sources from then on, and the launch line names them beside the
folders. `--no-initial` watches them and pushes nothing. A source in a
[locked folder](dependencies.md#locked-folders) is neither pushed nor watched.

**From then on** it waits for two quiet seconds after each burst of saves — an editor's
save, a `git checkout`, a generator's output. Then it runs one `begin`, a `push` of what
changed and an `rm` of what went, and `commit`: one settle, and its summary, per burst.

It follows the formula's inputs as `build` does. With `--into` it exports what is up to
date after each settle; after one with errors, the error report's summary line says what it
exported. `--verbose` adds the engine's facts under each error.

### What it watches

What it watches is what `push` would push. `--only` and `--except` narrow that with the
wildcards a for-each takes. The export folder and `semel-out` are never pushed, and neither
is what a [`.semelignore`](commands.md#leaving-paths-out-semelignore) leaves out: a save
below such a path is no batch. An edit to a `.semelignore` mirrors and pushes its folder,
so what a new line names is removed from `input:` and what a removed line named is pushed.
A `.semelignore` that does not read leaves the batch unplanned, and says which line.

A [locked folder](dependencies.md#locked-folders) is not watched unless an `--only` names
it. The launch line says which folders are locked, and that `semel-swift prepare` is how
they change.

A change to a lock brings its folder with it, so a re-vendor lands in one batch. A batch the
lock refuses at `commit` is reported as the error it is, and nothing is built or exported
from it. The next burst of saves is a batch of its own.

## `semel-monitor`

```sh
semel-monitor --only App
```

Run `semel-monitor` beside a watcher to see what a save built without looking at a
terminal. It subscribes to the engine's events and changes nothing. The monitor never starts
an engine, and reconnects by itself when one comes back.

### Cards

For each settle that moved a product or broke one, the monitor shows a card at the top right
of the screen:

- what changed — `3 products changed, 1 appeared` — with up to three names, as the error
  report names them;
- what ran — `3 computed · 9 from cache`.

A settle that moved nothing shows nothing.

- A result card goes after eight seconds, or stays while the pointer is over it.
- An error card leads with the first error's line as the report prints it. It stays until
  clicked, or until a later settle gives its products a value.
- Five cards at most are on screen, the older folded into the bottom card.

While a settle runs, one card updates in place: `Building · 12 running · 48 ahead`, the
running nodes by type and name in turn, a bar of how many of the scheduled nodes have
started, and the running totals. It becomes the settle's card when the settle ends, or goes
if the settle moved nothing.

### The menu bar item

The menu bar item, Semel's own glyph of three nodes and two wires, says whether an engine is
running:

- hollow with none;
- filled when connected;
- swept round, with the pending count beside it, while a settle runs;
- red while an error card is held.

It holds *Pause notifications*, *Products…* and *Show window*.

### The live window

*Show window*, or a click on the running card, opens the live window. It shows the nodes
running now with their type, name and how long each has run, and the bar and the settle's
counts. Under them are the last settle's products, marked as the products window marks them,
and its errors. It is drawn from the events the engine already sends, and asks it for
nothing.

### The products window

A click on a card, or *Products…*, opens the products window:

- `output:` as `ls` lists it, its folders on the left and the selected folder's products on
  the right;
- the products the settle touched marked `appeared`, `changed` or `in error`, each with its
  size;
- the errors, in the report's own lines, under *Errors*.

It reads `output:` again after every settle while it is open.

Select products or a folder, and *Export…* asks for a destination in a save panel and writes
them exactly as `export <folder> --into <dir>` does. *Copy paths* copies their `output:`
paths.

That is the whole of the monitor's relation to the disk: it knows nothing of where anyone
else exported, and offers no *Reveal in Finder*.

### Options

- `--only <folder>` keeps the cards to the products under that folder of `output:`.
- `--print` writes each card as lines on standard output instead, for a script. A running
  settle is written as `running: <headline>`, at most once a second and only when the
  running nodes changed. It reads `click`, `products` and `show` on standard input as the
  clicks a person would make, and writes the window it would open after `window:` or
  `live:`.
