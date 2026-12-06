# A node whose demands do not converge (B-133)

Status: design and "As built", 2026-12-06. Closes B-133's remaining item: non-convergence
is silent.

## What happens today

A `SwiftFormulaConverter` once asked for a target's folder only when its package's lock
held. The folder did not exist, so asking made a name in the package's folder, the
folder's root moved, the lock failed, the failed pass let the demand go, the collector
took the name, the root moved back, the lock held, and the converter asked again: 6,497
runs in ten minutes, each an ordinary run, and `semel build` printed nothing. That
converter is fixed. The shape is not: any node whose demands alternate with what they
cause does the same, and the next one will be found the same way, by someone waiting.

## What can loop at all

A static graph cannot. A wire that would close a cycle is refused
(`WireError.circularReference`), a write of an unchanged value wakes nobody, and a
cascade puts a consumer's ports to pending before the value arrives, so a node does not
run over half of a change. A value comes back round only through a node that **rewires
itself**: its write connects or lets go of a wire on its own dynamic port, that changes
something it reads, and what it reads changes its demand back. Every loop passes through
at least one write that rewires the node it is written for.

That is the observation the design rests on. The engine does not need to remember what
every node has read; it needs to remember what the nodes that rewired themselves read
when they did.

## Decisions

1. **The engine notices.** The alternative is a client that gives up after a while, and
   the engine is a time-free zone: a build that ends because a clock ran out has no value
   to report and no node to name. The loop is a fact about the graph, so it is a value on
   the looping node's ports, like every other failure.
2. **"Seen before" is: this node was rewired from these inputs already.** Kept per node,
   as a count per input, only for writes that connected or disconnected a wire of the
   node's own. The input is everything a run is a function of: every wire by port and
   name with its value, and the state the node carried in (B-172).
3. **Eight times, not twice.** A node is a function of its inputs, so over the same inputs
   it makes the same change. Whether that is a loop depends on whether the graph round it
   answers as it did before, which the engine cannot know without remembering the whole
   graph. One repeat is strong evidence and not proof: an input still on its way to its
   value can take a node past one state twice. Nothing in a settle that converges is known
   to do it eight times; a loop reaches eight in eight of its own rounds.
   `ConvergenceWatch.repeatLimit` is the number, in one place.
4. **Since the graph was last changed from outside.** A push, a removal or a batch ending
   is new information: the same inputs may now be answered differently, and a user who
   saves a file back and forth during a long settle has made no loop. The memory is
   dropped when a request for a pass comes from outside the loop's own task. The window
   is counted in changes, never read off a clock.
5. **The node is stopped, and the graph goes on.** Its error goes on every output port,
   it comes off the schedule, and when its own feedback schedules it again it is refused
   the run and its error stands. Everything it does not reach settles and is built; what
   it does reach carries its error, as below any failure. The wires stay as its last
   write left them: undoing it would be one more rewiring for the graph to answer.
6. **The stop ends with the next change from outside.** A stopped node that was refused a
   run is scheduled again when the memory is dropped, with a fresh count. If it still
   loops it is stopped again after eight rounds, on the same document, which a report
   does not repeat. A stop is therefore never stale: the error stands for as long as
   nothing has changed, and no longer.
7. **The error is typed.** `ErrorCondition.demandsDoNotConverge(type:wires:times:)`: the
   node's type, the wires its last rewiring connected or let go of, by name and sorted,
   and the count. The report names the node as it names any other, by its subject and the
   products it reaches. Protocol version 35.

```
a.txt:
SwiftFormulaConverter does not settle: what it asks for changes what it reads, and what it reads changes what it asks for
  asks for and lets go of: Dependencies/Sparkle/Sources/Sparkle
  stopped at: 8 times over the same inputs
```

## What was weighed and not chosen

- **A count of runs per node per settle, with a ceiling.** One integer per node and no
  hashing. But a converter that walks a tree, or a finder that meets a thousand projects,
  runs often and converges, so the ceiling has no principled value: low enough to catch a
  slow loop, it fails a large build. And it names no demand.
- **The fingerprint of every write.** Catches the same loops, and also counts every
  consumer of a node that republishes one value while it walks: repeats that are not
  loops, which would push the limit up for everyone. It hashes every input of every
  write, the widest ones (a linker's thousands of objects) included, for nothing.
- **The fingerprint of the whole graph.** The only exact test: a deterministic graph that
  returns to a state it has been in will return to it for ever. It costs a hash of the
  graph per write.
- **A client-side timeout on `build`.** A clock in place of a reason; see decision 1.
- **Refusing the repeated rewiring before applying it.** The count is known before the
  write, but whether this write rewires is known only by applying its demands. Stopping
  one write later costs one round and keeps the applier free of the watch.

## What it does not catch

- **A node that diverges through inputs it has never seen** — one that asks for
  `file1`, then `file2`, without end. No state repeats, and from inside it is a build
  still finding work. The progress report shows its counts climbing.
- **A loop while changes keep arriving from outside faster than eight rounds.** Each
  change starts the count afresh. It is caught when the changes stop.
- **A stop across a restart.** The stopped set is memory, as the settle record is. A
  server restarted while a node stands stopped leaves the node its error until one of its
  inputs changes, which is what any failed node waits for.

## Cost

Measured 2026-12-06 on a debug build (`-Onone`), so every time below is an upper bound.

**What a write pays.**

| Write | Added work |
|---|---|
| Rewires nothing | Nothing: the applier appends to an array only where it connects or disconnects, and the watch is not called. |
| Rewires the node | One hash of the input it read, one dictionary update, one lock taken to read the count of outside changes. |
| A pass selecting nodes | One lock, and only while the watch holds anything. |

**How many writes rewire.** In cold builds, between a quarter and two fifths: 13 of 50
writes building the C++ fixture end to end, 169 of 475 across the CLI suite's in-process
builds. A node's first runs are the ones that ask for its inputs, so they are rewirings.
They are also its narrowest: those rewiring writes read 1 to 4 wires on average and 9 at
most. An incremental build rewires almost nothing.

**The hash.** About 200 ns per wire (name and value through `Hasher`):

| Wires on the node | One fingerprint |
|---:|---:|
| 1 | 1.1 µs |
| 10 | 3.0 µs |
| 100 | 19 µs |
| 1,000 | 0.19 ms |
| 10,000 | 2.3 ms |

**Its share of a write.** The whole watch, per rewiring write, took 16 to 27 µs in those
builds, against a mean write of 3 ms in process and 11 to 13 ms end to end (the outputs, the
wires and the cache entry, each a database write): 0.3 % of the time spent writing in the
CLI suite's builds and 0.04 % in the end-to-end fixture. No tool run is in either figure.

**Memory.** One count per node per distinct input it was rewired from, held until the
next change from outside: 18 MiB for 100,000 nodes rewired from three inputs each, about
60 bytes a count. A cold build of a graph that size holds a third of that or less.

**A standing loop.** A stopped node is run again after each change from outside, up to
eight rounds. For the converter above that is about 1.5 s per change (two runs a round,
92 ms a run) until the cause is fixed.

## As built (2026-12-06)

- `SemelCore/Convergence.swift`: `Rewiring`, what one write connected and let go of, and
  `ConvergenceWatch`, the counts and the stopped set.
- `Node.applySpecs` records the wires it connects and disconnects into a `Rewiring` the
  write hands back; `BuildEngine.write` asks the watch only when it is not empty.
- `BuildEngine.signalWorkAvailable` counts the requests made off the loop's task (a task
  local marks the loop's), and `refreshConvergenceWatch` drops the memory when that count
  has moved, before a pass selects and before a rewiring is counted.
- `ErrorCondition.demandsDoNotConverge`, its line in the client's renderer, protocol 35.
- `NonConvergenceBuildTests`: a `build` over a node that flips its demand ends, names the
  node and the file, and exports the product beside it; and after a push that lets the
  node settle, the next build is clean. With the limit out of reach both fail on the
  wait: the first build never ends.
