# A shared cache

`semel-cache` keeps cache entries and the objects they reference under a home folder of its
own, and answers them over TCP, so that machines building the same sources share their
builds. Several agents' engines on one machine can share one the same way.

It is a separate program that links the cache, the transport and the protocol, and never
the engine.

## Running the server

Run it on a machine every engine can reach:

```sh
semel-cache serve  --home /srv/semel-cache --listen 0.0.0.0:7070 --limit 50G --writers all
semel-cache status --home /srv/semel-cache
semel-cache purge  --home /srv/semel-cache <key>      # or --all
```

The arguments of `serve` are written to `semel.cache.config` in the home and read from it at
every start, so `serve --home <folder>` alone starts the server as it last ran.

- **Who writes.** Every client reads. A client that asks to write may only under
  `--writers all`; the default is `none`.
- **Objects on disk.** The server keeps each object compressed with LZFSE, and as it came
  when that does not make it smaller. Linked executables and compiler outputs take a
  quarter of their size or less. A client sends and receives the objects' own bytes;
  answering a fetch of a 100 MB executable takes about a fifth of a second more.
- **The limit.** Past `--limit` the server evicts as the engine's own cache does: what the
  last requests used is kept, then the cheapest build per byte goes first. The limit counts
  what the objects take on disk.
- **The free-space floor.** `--keep-free <size>` (default 10G) is the free space the server
  keeps on the volume holding its home. When the volume has less, the server evicts in the
  same order until the entries hold what the disk allows: what they hold now, plus the free
  space, less the floor. The server's object files are its own copies, so this gives the
  disk back byte for byte; the engine's own cache has no such floor, since its objects share
  blocks with build folders through APFS clones and trimming it frees little. The disk is
  read at most every few seconds, on a put, and once at start. Each trim is logged with its
  reason, the limit or the disk.
- **`status`** prints the entries, the bytes on disk against the limit and the same objects'
  bytes before compression, the volume's free space against the floor, and the hits and
  misses since the server started.
- **`purge`** removes a poisoned entry by its key, or everything, through the running server
  when there is one.

## Pointing an engine at it

From the prompt — the setting is the home's, kept in `semel.engine.config` beside the graph,
and applied at once:

```
cache server 192.168.1.20:7070
cache identity ci-runner
```

Or by writing the file before `semelserv` starts, as a CI machine would:

```
cache.server    192.168.1.20:7070
cache.identity  ci-runner
```

## What the engine does with it

**On a local miss** the engine asks the shared cache for the entry. It fetches the objects it
lacks into its own store, hashing each before it is kept, writes the entry into its local
cache and uses it.

**Every build it runs itself** is queued for the server and written on a thread of its own,
so a slow or stopped server never holds up a settle. The queue keeps at most a thousand
entries or 64 MB of them, and drops its oldest past that.

**Any failure on the way** — the server unreachable, an object gone, a hash that does not
verify — is a local miss, and the build runs.

**A hit that is slower to fetch than to build** is built instead. The engine weighs the
entry's recorded cost against the link's measured round trip and rate, assuming 100 MB/s
until a large object has been fetched.

**While the server is unreachable** the engine asks it nothing. It connects again on its
own, a quarter of a second after the first failure and up to every five seconds after.

A server run with `--writers none` serves this engine's lookups and takes none of its
builds.

## What `cache` shows

`cache` heads its list with the shared cache:

```
Shared cache: 192.168.1.20:7070 as ci-runner, connected, read and write.
  Lookups: 412 hits, 3 misses, 0 failed, 12 declined, 0 while down; 58.2 MB fetched (0.4 ms a request).
  Writes: 37 entries sent (4.1 MB), 0 queued, 0 dropped, 0 failed.
```

| Figure | Meaning |
|---|---|
| `hits` | Answered by the shared cache |
| `misses` | The shared cache had nothing for them |
| `failed` | Broke on the way |
| `declined` | Cheaper to build than to fetch |
| `while down` | Asked of a connection that was not up |
| `queued` | Waits to be written |
| `dropped` | What the full queue let go |

The last failure, when there was one, is said on a line of its own.
