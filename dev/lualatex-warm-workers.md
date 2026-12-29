# Warm workers for LuaTeX (design, not built)

With a LuaTeX `latex-to-svg-backend-latex-program` (`lualatex`,
`dvilualatex`) the backend compiles the full preamble for every equation:
precompilation is off for LuaTeX (commit `2f879d9`, "Compile the full
preamble with a LuaTeX program"). With an OpenType preamble that costs
about 1.2 s per equation. This document specifies two changes that bring
a new equation under a second without a `.fmt` file:

1. **Warm workers** (phase 1, ready to build): start the TeX program ahead
   of time, let it load the preamble and the fonts and pass
   `\begin{document}`, and have it wait for the equation. The equation then
   costs only its own typesetting. This is what helps when editing one
   equation.
2. **Batches** (phase 2, held for another design pass): give one worker
   several equations, one per page. This is what would help when opening a
   document full of new equations. It is held because its cancellation,
   metadata and cache correctness are not settled (see "Phase 2").

The two phases have separate release criteria. It complements
`server-mode.md`, which covers RaTeX and texres servers and rejects
batching; phase 2 answers part of its objections.

Revised 2026-12-29 after a review of the first draft: scheduler ownership,
readiness framing, a global memory bound, a failure taxonomy and a
benchmark plan were added to phase 1; phase 2 was reduced to requirements
and made opt-in.

## Why not a `.fmt` file

Three separate faults stop a LuaTeX `.fmt` file from working, each found
by experiment (2026-12-29, TeX Live 2026, LuaTeX 1.24.0, l3kernel rev
81580, lua-uni-algos rev 76195):

1. **The dump crashes.** expl3's `pre_dump` hook re-serializes the Unicode
   data of lua-uni-algos. Dumped on top of `lualatex.fmt`, those tables were
   loaded from the first format by `lua-uni-stage-tables`' `deserialize`;
   `serialize` reads `__first_stage` from their innermost stage, a lazy proxy
   whose `__index` computes `bytes * key + 1`, and fails with "attempt to
   perform arithmetic on a string value" at `lua-uni-stage-tables.lua:141`.
   Every dump fails, `\documentclass{article}\dump` included. It can be
   worked around inside the dump (replace `serialize` before `\dump`), and
   should be reported to lua-uni-algos.
2. **LuaTeX ignores the `%&` line.** It must be given `-fmt=FILE` instead,
   or it loads its own `.fmt` file without the preamble (`\normalsize is not
   defined`).
3. **The Lua state of the preamble is lost.** A `.fmt` file keeps TeX's
   state, not Lua's. Lost in the default preamble:
   - the `shellesc` table, through which `shellesc` (loaded by `standalone`)
     redefines `\write`; the kernel's `\everyjob` writes before luatexbase
     is loaded, so the job stops at once;
   - `luatex85`'s `\pdfglyphtounicode`, which the kernel's `\everyjob` then
     uses in DVI mode: the glyph-to-Unicode table is typeset as text
     (`Missing \begin{document}`);
   - the Lua modules the preamble `require`s: `fontspec`, `lualatex-math`,
     `pdftexcmds`;
   - luaotfload's data of every font loaded before `\dump`.

Faults 1–3 can all be patched for the modules: record the modules
`require`d during the dump and `require` them again in `\everyjob`, and
restore `shellesc` and `\pdfglyphtounicode` by hand. A prototype did, and
six equations came out byte-identical to full compiles, but **only with the
fonts outside the `.fmt` file**, and then a compile took 1.2 s, as without
it. With `\setmainfont` and `\setmathfont` in the `.fmt` file a compile took
0.6 s, but the DVI held code points instead of glyph indices
(`xlink:href='#g0-120572'`, no paths): luaotfload's per-font data is gone.
Restoring it means rebuilding luaotfload's internal state for each font.
Fonts are the cost, so a `.fmt` file without them gains nothing.

## Measurements (2026-12-29, the user's Mac, 12 cores)

`dvilualatex`, the backend's preamble with `unicode-math`, `\setmainfont{IBM
Plex Sans}` and `\setmathfont{IBM Plex Math}`; one inline equation; wall
time of one run.

| Preamble | Full compile |
|---|---:|
| `article`, nothing else | 0.31 s |
| backend's base (`standalone`, `amsmath`, `amssymb`, `xcolor`) | 0.35 s |
| base + `unicode-math` (Latin Modern Math) | 0.75 s |
| base + `fontspec`, Plex Sans | 0.48 s |
| base + `unicode-math`, Plex Math | 1.07 s |
| base + `unicode-math`, Plex Sans and Plex Math | 1.22 s |

`dvisvgm --no-fonts --exact-bbox` takes 0.14 s.

Warm worker, prototyped by hand: the worker file is the preamble, then
`\begin{document}`, `\directlua{io.read("l")}`, `\input{body}`,
`\end{document}`; stdin is a named pipe, and the clock starts when the
line is sent.

| After the line is sent | Time |
|---|---:|
| TeX exits with `equation.dvi` written | 0.057 s |
| ... and `dvisvgm` has written the SVG | 0.226 s |

The SVG was byte-identical to that of a full compile, after its first
three lines (the dvisvgm header).

These numbers show what an already-warm worker gives one equation. They do
not show the latency of continuous editing, where edits may use workers up
faster than they are replaced, nor anything about batches; see
"Benchmarks".

Not measured: the memory of a waiting worker. Its log reports 95 fonts
using 60 MB; expect 100–150 MB per worker. Measure it first (step 1 of
"Plan").

## Phase 1: warm workers

### The worker

A worker is one run of the TeX program in its own scratch directory (see
`latex-to-svg-backend--scratch-dir`), started with

    PROGRAM -interaction=nonstopmode -halt-on-error -jobname=equation worker.tex

and the environment of `latex-to-svg-backend--latex-environment`, as a
compile is, with a pipe on its stdin. `-jobname=equation` keeps the names
a compile has today: `equation.log`, `equation.dvi`, `equation.aux`.
`worker.tex` holds

    PREAMBLE
    MACROS
    \begin{document}
    \directlua{io.write("\string\n", "TOKEN", "\string\n") io.stdout:flush()
               io.read("l")}
    \input{body}
    \end{document}

PREAMBLE and MACROS are the `:preamble` and `:macros` of
`latex-to-svg-backend--latex-inputs`. TOKEN is the readiness marker (see
"Ready"). Fonts that `unicode-math` and fontspec load at
`\begin{document}` are loaded before the worker waits.

An equation is given to a worker by writing `body.tex` in its directory:

    PREFIX
    LATEX
    SUFFIX

the toolchain's `:prefix`, the equation and the toolchain's `:suffix` (the
baseline and x-height marks), as the compile writes them after
`\begin{document}` today; then sending one line on its stdin. TeX reads
`body.tex`, ends the document and exits; the rest is today's chain:
`dvisvgm` on `equation.dvi` (the toolchain's `:convert`), the store, the
metadata (`latex-to-svg-backend--write-metadata`, unchanged: one equation,
one log), the cleanup.

A worker serves one equation: TeX cannot start a second DVI file. It is
then gone, and the pool may start another (see "Refill").

### Ready

A worker has exactly one state at a time, and each move is made once:

    warming ──► ready ──► claimed ──► done
       │          │          │
       ▼          ▼          ▼
     failed     failed     (the compile's outcome)

`claimed` can also be entered from `warming` (see "Dispatch").

- **Marker.** TOKEN is a random string made per worker (16 hex digits from
  `random`, say `L2S-READY-3f9a...`), so no output of the preamble can
  signal readiness by chance. The worker writes it on a line of its own,
  ended by a newline: `texio.write_nl` does not end its line, which a
  filter waiting for a whole line would wait on forever, so `io.write`
  with explicit newlines is used.
- **Filter.** The process filter appends every chunk to the worker's
  output buffer, which is kept whole as the compile's log (today's
  `output-buffer` of `latex-to-svg-backend--run-process-chain`), and
  searches the buffer, not the chunk, for `\nTOKEN\n`, so a marker split
  across chunks is found. The search starts a little before the end of
  the previous chunk, not at the start of the buffer.
- **Startup timeout.** A worker that is not ready after
  `latex-to-svg-backend-warm-worker-startup-timeout` seconds (default 30) is
  killed and handled as a transient failure (see "Failures"). It is
  separate from the idle TTL.
- **Exit races.** A worker can exit between being chosen and being sent
  the line: the sentinel has not run yet, and `process-send-string`
  signals. Check `process-live-p` before sending, and catch the error of
  `process-send-string`; either way the worker is `failed`, and the request
  is dispatched again as though no worker had been found.

### Scheduling and slots

Today `latex-to-svg-backend--fill-slots` gives a request a slot (pushes
its key on `latex-to-svg-backend--running`) and only then calls its START,
which calls `latex-to-svg-backend--compile`. Choosing a worker inside
`--compile` would be too late: a warming worker already holds a slot, and
the request would hold a second one. So workers enter the scheduler:

- **Slots are held by owners.** `latex-to-svg-backend--running` holds
  owners, each an equation key (as today) or a worker. A warming worker
  holds a slot: it uses a CPU for about a second. A ready worker holds
  none: it is blocked on its stdin. A claimed worker's compile holds one
  slot, under its equation key, as any compile does.
- **Choosing a worker is part of scheduling.** When `--fill-slots` takes
  the next queued request whose pool has a worker:
  - a warming worker is claimed by **transferring** its slot: the
    worker's entry in `--running` is replaced by the request's key, and no
    new slot is taken. This happens even when every slot is in use, since
    the slot already exists.
  - a ready worker is claimed when a slot is free, like a compile start.
  - with no worker, the request starts a full compile, as today.
- **Process ownership follows the slot.** A claimed worker's process is
  registered in `latex-to-svg-backend--processes` under the request's key,
  so `latex-to-svg-backend--stop` kills it as it kills a compile.
- **Refill runs only when idle.** Warming a worker costs what a full
  compile costs (about 1.2 s of CPU), and claiming it adds about 0.2 s, so
  during a burst a warm-up is slower than a cold compile. A pool is
  refilled only when the queue holds no request of any pool and a slot is
  free: refill is the lowest priority, behind every request. In a burst,
  phase 1 therefore compiles cold, deliberately; bursts are phase 2's
  problem.

Consequences, and the test with `latex-to-svg-backend-jobs` set to 1:

- one slot, a warming worker, a request arrives: the request takes over
  the worker's slot and finishes when the worker is ready plus about 0.2 s;
  nothing else runs;
- one slot, a full compile running, a request for a pool with a ready
  worker: it waits for the slot, then claims the worker;
- one slot, five requests queued: all five compile cold, in order, and the
  pool is refilled after the fifth;
- one slot, a refill warming, a request of another pool: it waits for the
  slot (the warm-up is not killed), then compiles cold.

### Refill

After a request claims a worker, its pool is refilled up to
`latex-to-svg-backend-warm-workers` (integer, default 1; 0 turns warm
workers off) when the scheduler is idle (see above). A pool is created by
its first request, which compiles cold: the backend cannot know a buffer's
macros before it asks.

With a target of one and a warm-up of 1.2 s, edits faster than that use
the worker up before its replacement is ready. The next request then
claims the warming replacement, and its latency is what remains of the
warm-up: between 0.2 s and a cold compile, never worse than today. Whether
a target of two pays for its memory is a benchmark question (see
"Benchmarks").

### Pools and memory

A pool is the set of workers for one key:

    (PROGRAM PREAMBLE MACROS PACKAGE-FILES MACRO-FILES TOOLCHAIN-STAMP)

the TeX program (see `latex-to-svg-backend--tex-command`), the texts and
file stamps of `latex-to-svg-backend--latex-inputs`, and the stamp of the
TeX installation (see `latex-to-svg-backend--toolchain-stamp`). A request
whose key matches takes a worker of the pool.

- **No buffer owns a pool.** Buffers whose inputs are equal share their
  pool; a buffer closing or changing its macros does not kill it, since
  another buffer may use it. A changed input is a new key, so the old pool
  is not used by that buffer any more; it ends by the TTL or by eviction.
- **A changed TeX installation kills pools.** When a pool's
  TOOLCHAIN-STAMP no longer holds (`latex-to-svg-backend--format-fresh-p`
  fails, checked at dispatch), its workers would typeset with the old TeX:
  they are killed and the request compiles cold.
- **Global bound.** Distinct macros in several buffers make several pools,
  so a per-pool target alone does not bound memory:

  | Pools | Idle memory (100–150 MB per worker, unmeasured) |
  |---:|---:|
  | 1 | 100–150 MB |
  | 5 | 500–750 MB |
  | 10 | 1–1.5 GB |

  A second option, `latex-to-svg-backend-warm-workers-max` (default 2), is
  the most workers alive at once across all pools, warming and ready. A
  refill that would exceed it first evicts a ready worker of the
  least-recently-used pool (the pool whose last claim is oldest); when
  every worker is in a pool used more recently than the one refilling, the
  refill is skipped. Claimed workers do not count: they are compiles.
- **TTL.** A ready worker unclaimed for
  `latex-to-svg-backend-warm-worker-ttl` seconds (default 300) is killed.
  `latex-to-svg-backend-flush-format` and
  `latex-to-svg-backend-invalidate-format` kill every pool, or the current
  buffer's; workers do not ask to be killed when Emacs exits
  (`set-process-query-on-exit-flag` nil).

Defaults are provisional until the memory is measured (step 1 of "Plan").

### Failures

A worker that exits before it is ready is not proof of a broken preamble:
it may have been killed, run out of memory, or found the font cache
locked. So:

| Failure | Handling |
|---|---|
| Preamble or macros error: exit before ready, non-zero status, and `equation.log` has a `! ` line | The pool is marked failed for the session, keyed by its key: no worker starts for it until an input changes or `invalidate-format` / `flush-format`. Requests compile cold. |
| Unexpected end: a signal, or a non-zero exit with no `! ` line | Retry the warm-up with backoff: 5 s, then 30 s; after a third failure, mark the pool failed as above. Requests compile cold meanwhile. |
| Startup timeout | Kill the worker; handle as an unexpected end. |
| Cancelled, evicted, TTL, flushed | Clean up the process and its directory; record nothing. |

A request never gets a failure from a worker it did not use:

- A request that claimed a **warming** worker which then fails (any row
  above) is dispatched again, at the front of the queue. With no worker,
  that is a full compile, so the request's outcome, success or failure, is
  exactly what a full compile gives today, including how a preamble error
  is recorded.
- A **claimed ready** worker has passed the preamble, so a failure after
  the line is sent is the equation's, handled as a compile's today
  (`latex-to-svg-backend--compile-failed`), with the error mapping of
  "Errors".
- The cold compile that created a pool is not affected by its refill:
  the refill starts after it, and its failure changes only the pool.

The preamble-error mark is kept in memory, not on disk as a failed dump's
stamp is, so a restart of Emacs tries again.

### Errors

TeX reports an error in `body.tex` with an `l.N` line of `body.tex`, the
innermost file. `latex-to-svg-backend--latex-formula-error` reads the first
`! ` line and the `l.N` after it, so it works unchanged with OFFSET the
number of lines of PREFIX (today OFFSET counts the preamble, the macros and
`\begin{document}` too). An error raised in `worker.tex` after
`\input{body}` (`Missing $ inserted` at `\end{document}`, say) has an
`l.N` of `worker.tex` and must give no LINE, as today: take LINE only when
the last file TeX opened before the `! ` line, the last `(./NAME` in the
log not yet closed, is `body.tex`.

### Cancellation

`latex-to-svg-backend--stop` kills the process of a compile under its key.
A claimed worker is that process, and is killed as a compile is; its slot
is freed once, by `latex-to-svg-backend--compile-done`. A warming or ready
worker belongs to no request and is not touched by a cancellation. A
request cancelled while it is queued never claims a worker.

### Code

- A new file, `latex-to-svg-backend-warm.el`, required by
  `latex-to-svg-backend-latex.el`: pools, workers and their states, the
  filter, the timers, eviction, failures.
- `latex-to-svg-backend-core.el`: owners in `--running`; `--fill-slots`
  asks the warm module for a worker before starting a request, and
  performs the slot transfer; an idle hook from which refills start.
- `latex-to-svg-backend--run-process-chain` starts each stage itself. The
  TeX stage of a warm compile is a process already running: add a stage
  form that adopts a running process (wait for its exit, check its output
  file) instead of starting one. The sentinel, logging and DONE are
  unchanged.
- `latex-to-svg-backend--compile` writes `body.tex` instead of
  `equation.tex` for a warm compile and computes OFFSET from PREFIX alone.
- Only for LuaTeX (`latex-to-svg-backend--luatex-p`): `\directlua` is
  LuaTeX's. pdfTeX keeps its `.fmt` file; a warm worker on top of it would
  save the fonts and `\begin{document}` too, but needs a way to wait
  without Lua (`\read` from the terminal is refused in nonstop mode; scroll
  mode would allow it). Not in scope.

### Tests

ERT, with `latex-to-svg-backend-tests--with-fake-processes`:

- scheduling, with `latex-to-svg-backend-jobs` 1: the four cases of
  "Scheduling and slots"; that a slot is never held twice and always freed
  once (`--running` is empty at the end of every test);
- readiness: a marker split over two chunks is found; the preamble
  printing `L2S-READY` without the token does not count; a marker without
  its newline is not yet ready; the startup timeout kills the worker;
- a worker that exits between being chosen and being sent the line: the
  request compiles cold;
- a request claims a ready worker: `body.tex` holds PREFIX, LATEX and
  SUFFIX, one line is sent, the SVG and metadata are stored;
- failures: the four rows of "Failures"; a claimed warming worker that
  fails leaves its request compiled cold with today's outcome; the backoff
  times; the session mark cleared by an input change and by
  `invalidate-format`;
- pools: two buffers with equal inputs share a pool; closing one keeps it;
  a TeX stamp change kills it; the global maximum evicts the
  least-recently-used pool's ready worker and never a claimed one; the TTL;
- errors: an error in LATEX gets the LINE and COLUMN of today; an error at
  `\end{document}` gets none;
- cancellation: a claimed worker is killed and its slot freed once; a
  waiting worker stays;
- with `latex-to-svg-backend-warm-workers` 0, or a non-LuaTeX program,
  nothing changes.

End to end, skipped without `dvilualatex`: the SVGs of a corpus (inline,
display, `align`, a numbered equation, a colored one) through a warm
worker equal those of full compiles.

### Benchmarks

Through Emacs, not from the shell, extending
`dev/latex-to-svg-backend-benchmark.el`. Compare cold LuaTeX, phase 1 and,
later, phase 2, under the same `latex-to-svg-backend-jobs`. Record median
and p95 latency, CPU time, peak resident memory of all TeX processes and
the warm-worker hit rate (claims of ready workers / requests).

| Workload | Primary metric |
|---|---|
| First equation after starting Emacs | cold latency |
| One edit after 60 s idle | warm latency |
| Edits every 250 ms for 10 s | latency of the latest valid preview |
| Opening 30 new equations | first preview, total time |
| Opening 100 new equations | throughput, peak memory |
| Editing while a burst runs | cancellation and replacement latency |
| A document with invalid equations | recovery time, unaffected previews |

Run them on an otherwise idle machine; the machine is shared, so note its
load with each result.

## Phase 2: batches (held)

Phase 1 hides the warm-up from one equation at a time; it does not reduce
the work. Opening a document with 30 new equations still costs 30 compiles
(about 36 s of CPU), spread over the slots. A batch gives one worker
several equations, one page each, so they share one warm-up. The design
below is a direction; it is not to be built until the requirements of this
section have answers, and it starts opt-in:
`latex-to-svg-backend-warm-batch-size` defaults to 0 (no batches).

### Sketch

`body.tex` holds a list of equations, each in its own page and group,
between explicit markers:

    \typeout{L2S-BEGIN 1}
    \begin{l2spage}PREFIX LATEX_1 SUFFIX\end{l2spage}
    \typeout{L2S-END 1}
    \typeout{L2S-BEGIN 2}
    ...

`standalone`'s `multi=l2spage` option makes each `l2spage` environment a
page; `dvisvgm --page=1- -o equation-%p.svg` writes one SVG per page in one
run.

Checked by the reviewer with the base `standalone` preamble, two simple
inline equations: `multi=l2spage` with `varwidth` gives two pages; after a
fatal error on page two, page one stays readable and `dvisvgm` converts it.
Not checked: SVG equality with a single compile for the Plex preamble,
display math, `align`, and the baseline and x-height marks. A corpus test
of that is the first requirement.

### Requirements before building

1. **Scheduling.** A batch is formed in `--fill-slots`, from queued
   requests of one pool, before they get individual slots; the batch
   holds exactly one slot for all its members. Since refill is idle-only
   (phase 1), a burst finds no ready worker: phase 2 must say where the
   batch's worker comes from, most simply a worker started for the batch
   (one warm-up shared by N equations instead of N cold compiles).
2. **Cancellation.** One process now serves several keys:
   - cancelling one equation detaches its waiters only;
   - the batch keeps running while any member has a waiter;
   - a cancelled member is never stored as a success with callbacks
     called; its page is discarded, or stored without notifying anyone;
   - the process is killed only when every member is cancelled;
   - the batch frees its one slot exactly once;
   - the same rules hold during conversion and during error recovery
     (members queued again after an error).
3. **Metadata.** `latex-to-svg-backend--write-metadata` takes the first
   matching line of `equation.log`, so with one log for eight equations
   every equation would get the first one's final counter, and numbering in
   later previews would be wrong while every SVG looks right. Parse the log
   once into per-page records between `L2S-BEGIN N` and `L2S-END N`, and
   pair each page's final value with its own initial value and key. A page
   with no metadata line writes no sidecar. Regression test: numbered
   equations with different initial and final counters, plus one without
   metadata, in one batch.
4. **Isolation and the cache.** A batched SVG is stored under the same
   cache key as a single compile, and persists across sessions, so a page
   that depends on the pages before it corrupts the cache. A text check of
   the equation for `\gdef`, `\global`, `\xdef` or `\newcommand` does not
   catch it: a preamble macro can do it with no such command in the
   equation, e.g.

   ```latex
   \newcounter{example}
   \newcommand{\nextvalue}{\stepcounter{example}\arabic{example}}
   ```

   makes two equations using `\nextvalue` render by their position in the
   batch. Hence the opt-in default and a documented contract: enable
   batches only when equations do not depend on each other's state beyond
   the counters the frontend sets. Whether the backend can enforce more
   (reset every LaTeX counter between pages, say) is open.
5. **Errors.** `-halt-on-error` stays; the `L2S-BEGIN N` before the first
   `! ` line names the failed member. Members before it are kept (if the
   corpus confirms the DVI is readable after the fatal error); the failed
   one is queued again alone, so its error is recorded exactly as a single
   compile records it; the members after it are queued again.
6. **Latency.** A batch delays its first page until the whole batch is
   typeset; TeX's shutdown and `dvisvgm`'s start are fixed costs not in the
   single-equation numbers, so the first-preview time of a batch must be
   measured, not extrapolated (see "Benchmarks"), before choosing a batch
   size.

## Plan

1. Measure a waiting worker's resident memory with the Plex preamble, and
   its warm-up time through Emacs's pipes. Set the defaults of
   `latex-to-svg-backend-warm-workers` and
   `latex-to-svg-backend-warm-workers-max` from it.
2. Phase 1, behind `latex-to-svg-backend-warm-workers`, LuaTeX only, with
   scheduler ownership, readiness framing, the global bound and the failure
   handling above, and its tests.
3. Run the benchmarks for cold LuaTeX and phase 1, including rapid edits
   and cancellation. Release phase 1.
4. Prototype batching outside the backend and check SVG, error and
   metadata equality with single compiles over a corpus.
5. Answer the requirements of phase 2, then build it opt-in
   (`latex-to-svg-backend-warm-batch-size` 0 by default).
6. Revisit the defaults after measuring representative Markdown documents.
7. Report the lua-uni-algos fault (zauguin/lua-uni-algos) with the
   reproduction above. It does not block this design, which dumps nothing.

## Not pursued

- **Repairing LuaTeX `.fmt` files** (see "Why not a `.fmt` file"): fragile,
  per package, and the fonts, which are the cost, cannot be kept.
- **A LuaTeX that writes the SVG itself** from the boxes it typesets, as
  the texres server of `server-mode.md` renders in memory: it needs a DVI
  or SVG writer in Lua and the glyph outlines of every font. Too much for
  what remains (`dvisvgm`, 0.14 s per run).
- **Fork**: LuaTeX's Lua has no `os.fork`, so a worker cannot be cloned
  after warming, as the texres prototype forks its engine.
