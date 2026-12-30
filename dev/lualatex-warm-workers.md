# Warm workers for LuaTeX (design, not built)

[Implementation plan](../docs/superpowers/plans/2026-12-29-lualatex-warm-workers.md)

The LaTeX engine compiles the full preamble on each LuaTeX cache miss
(commit `2f879d9`). With Plex fonts the measured TeX run took 1.22 s.
The target is a subsecond preview for an uncached edit with a worker
already waiting. A cold start, a busy queue or a rapid series of edits
can take longer. Phase 1 does not make every equation subsecond: the
first equation of a pool, opening a document of new equations and edits
faster than a warm-up plus a claim (about 1.4 s) still cost a cold
compile or what remains of a warm-up. The README must say so.

1. **Phase 1** prepares a single-use process in advance. It moves work
   into idle time and may waste a warm-up if the user stops editing.
2. **Phase 2** would amortize one preamble across multiple pages when
   opening a document. It remains a separate, opt-in proposal pending
   the checks below. See also `server-mode.md`.

This design applies to the LaTeX engine with a LuaTeX command that
produces `equation.dvi`, such as `dvilualatex`. Eligibility requires the
toolchain's `:engine` to be `latex` as well as `--luatex-p`: texres also
calls `--compile`, with its own toolchain, and never gets a worker. A
LuaTeX program name alone does not guarantee DVI output. Keep the
configured output mode and only refill after this configuration has
produced a usable DVI. No change to pdfTeX, RaTeX, texres or the public
request API.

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
    \directlua{io.write(string.char(10), "TOKEN", string.char(10)) io.stdout:flush()
               if io.read("l") == nil then os.exit(1) end}
    \input{body.tex}
    \end{document}

PREAMBLE and MACROS are the `:preamble` and `:macros` of
`latex-to-svg-backend--latex-inputs`. TOKEN is the readiness marker (see
"Ready"). Fonts that `unicode-math` and fontspec load at
`\begin{document}` are loaded before the worker waits.

At claim, write `body.tex` in the worker directory using `utf-8-unix`.
TeX does not read it before the line is sent, so a claim of a warming
worker need not wait for readiness to write it. Share the cold writer's
exact concatenation `PREFIX + LATEX + "\n" + SUFFIX`. An extra blank
line before LATEX can change TeX layout and error offsets. The newline
after LATEX protects the marks from a trailing `%`. Close the file
before sending `go\n` once, which happens after both readiness and
claim. EOF must abort the worker without trying to load a missing body.

On success use the existing DVI check, `dvisvgm` flags, store, metadata,
notification and cleanup. Each worker serves one equation and exits.

### Ready

Track readiness separately from ownership. The startup timer runs until
the complete marker arrives, even after a claim; a claim also sets the
shorter claim deadline (see "Startup timeout" below).

| State | Slot owner | Event and next state |
|---|---|---|
| Warming | Worker | Marker → ready, claim → claimed and warming |
| Ready | None | Claim → delivering |
| Claimed and warming | Equation | Marker → delivering, never release the slot here |
| Delivering | Equation | Install the chain and send the line → running |
| Running | Equation | TeX exits → existing conversion or failure path |
| Retired | None for this worker | Ignore late events |

Remove a worker from selection on claim. Cancel its TTL, record the claim
and register the process before any operation that can run a sentinel.
On marker receipt, cancel the startup timer and stop scanning. Keep
capturing the output. An unclaimed marker releases the worker slot and
wakes the scheduler. A claimed marker starts delivery directly. The
idle TTL starts on entry to ready.

- **Marker.** TOKEN is a random string made per worker (16 hex digits from
  `random`, say `L2S-READY-3f9a...`), to minimize accidental matches in
  preamble output. The worker writes it on a line of its own,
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
- **Claim deadline.** A claimed warming worker has a request waiting, and
  30 s is far worse than a cold compile (1.2 s). A claim therefore sets a
  deadline of `latex-to-svg-backend-warm-worker-claim-timeout` seconds
  (default 3, to be revised to about twice the measured warm-up). A
  worker not ready by then takes the failed-claim path of "Failures": it
  is retired as a transient failure and the request runs its cold START
  in the same slot. A stalled worker thus costs the request at most the
  claim deadline plus a cold compile.
- **Exit races.** A single owner handles exit throughout startup and
  delivery. Check `process-live-p`, install the adopted stage's completion
  handler before sending, and catch send errors. Defer an exit observed
  during the send until its result is known. Resolve cancellation first,
  then either commit the handoff or take the cold path once. Never replay
  an equation after confirmed delivery.

### Scheduling and slots

Today `latex-to-svg-backend--fill-slots` gives a request a slot (pushes
its key on `latex-to-svg-backend--running`) and only then calls its START,
which calls `latex-to-svg-backend--compile`. Choosing a worker inside
`--compile` would be too late: a warming worker already holds a slot, and
the request would hold a second one. So workers enter the scheduler:

- **Slots are held by owners.** `latex-to-svg-backend--running` holds
  owners, each an equation key (as today) or a worker. A warming worker
  holds a slot during startup. A ready worker holds
  none: it is blocked on its stdin. A claimed worker's compile holds one
  slot, under its equation key, as any compile does.
- **FIFO dispatch.** Examine only the head, even when all slots are busy.
  With a free slot prefer a matching ready worker, then the oldest matching
  warming worker, then cold. At capacity transfer a matching warming
  worker's slot if possible. Otherwise wait. Replace its owner in place
  before calling START. Transfer never adds a slot. A nonmatching head
  blocks later claims until it starts.
- **Speculation never blocks demand.** When the head cannot start
  because every slot is busy, and a slot is held by an unclaimed warming
  worker of another pool, retire that worker (reason `preempted`: no
  failure, no retry, no refill opportunity) and give its slot to the
  head. Retire the youngest such worker first, since it has done the
  least work. This matters only with few slots; with the default
  `latex-to-svg-backend-jobs` it is rare.
- **Queue data.** Extend `--schedule`'s existing `(key start engine)` job
  with optional dispatch information from `--enqueue`. Keep zero-argument
  START for ordinary jobs. Only eligible LaTeX jobs supply a warm start
  callback. Use the requesting buffer's captured inputs, command and
  execution context even when dispatch runs in another buffer's sentinel.
  A coalesced waiter adds no job.
- **Reentrancy.** Drain demand before speculative work. A synchronous
  sentinel or callback requesting another drain sets a flag for the outer
  drain. Recheck the head and capacity on each pass. Never call
  `--compile-done` to release a speculative slot or transfer ownership.
  It removes pending waiters.

With one slot, a matching warm-up transfers immediately. A ready worker
waits behind a running compile. Five requests from an empty pool run cold
in order. A warm-up for another pool is preempted, so the request starts
cold at once.

### Refill

`latex-to-svg-backend-warm-workers` is the per-pool target (candidate 1,
0 disables). The first uncached request compiles cold. Successful storage
of a cold or warm SVG records one refill opportunity for that pool.
Coalesce repeated successes. Defer the drain to the next event-loop turn
so a synchronous burst can finish enqueueing. Start refills only when no
request is queued or running, subject to slots and the global cap.
Recheck demand before each start. Already warming workers may finish or
be claimed during a burst.

Process opportunities newest first. Count ready and unclaimed warming
workers toward the target. Keep outstanding demand while waiting for a
slot, consume it once the target is met, and drop it if blocked by the
global cap with no eligible victim. A completed refill, eviction, TTL,
cancellation or flush creates no opportunity. Only the bounded retries
below can restart a failed refill without another successful render.
Drop empty pools with no outstanding work, retry or failure mark.
This prevents an expired pool from recreating itself indefinitely.

A cancelled claim consumes a worker. A later edit may compile cold.
Compare targets 0, 1 and 2 under repeated cancellation before selecting
the shipping default.

### Pools and memory

A pool is the set of workers for one key:

    (COMMAND PREAMBLE MACROS PACKAGE-FILES MACRO-FILES BINARY-STAMP CONTEXT)

Capture the full argv, `--latex-inputs` and the effective launch context
(`exec-path`, `process-environment` and cache root) at enqueue. Today a
cold compile reads `exec-path` and `process-environment` when it starts,
in the requesting buffer (`--with-requester`), not at enqueue. An
eligible cold compile uses the enqueue snapshot too, so a cold miss and
the refill it triggers see the same environment; other compiles are
unchanged. Compare by
value. Keep environment values private and in memory. Never print them in
diagnostics or write them into cache keys. Use the same snapshot for
refill and adoption. Skip warming when the executable cannot be resolved.

For LuaTeX, `--toolchain-stamp` with a nil format stamp tracks **only the
binary**. Compare it with `--format-fresh-p` without package arguments.
Check both sets of declared file stamps separately before refill and
claim. Retire stale workers and suppress stale refills. Keep the existing
cold request semantics. Recheck freshness at delivery for a worker
claimed during startup. If stale, use the same cold handoff as a failed
claim without charging a retry to the pool. Undeclared inputs, font
updates and distribution changes that leave the binary untouched (a
`tlmgr update`, say) require manual invalidation; the TTL bounds how long
a worker can outlive them.
Changing worker eligibility must never change the persistent SVG key.

- **No buffer owns a pool.** Buffers whose inputs are equal share their
  pool; a buffer closing or changing its macros does not kill it, since
  another buffer may use it. A changed input is a new key, so the old pool
  is not used by that buffer any more; it ends by the TTL or by eviction.
- **Recency.** Update a monotonic sequence number on each eligible
  distinct compile request, including a first cold miss. Background work
  cannot make a pool more recent.

- **Global bound.** Distinct macros in several buffers make several pools,
  so a per-pool target alone does not bound memory:

  | Pools | Idle memory (100–150 MB per worker, unmeasured) |
  |---:|---:|
  | 1 | 100–150 MB |
  | 5 | 500–750 MB |
  | 10 | 1–1.5 GB |

  `latex-to-svg-backend-warm-workers-max` (candidate 2) caps all
  unclaimed warming and ready processes. Claimed processes count against
  `latex-to-svg-backend-jobs`. Reserve capacity before spawning. At the
  cap evict only a ready worker of an older, different pool, oldest first.
  If all are warming or none qualifies, skip this refill.
- **TTL.** Kill a ready worker after
  `latex-to-svg-backend-warm-worker-ttl` seconds (default 300). Check its
  deadline at claim too, since Emacs can delay a timer.
- **Invalidation.** `latex-to-svg-backend-flush-format` resets every pool.
  `latex-to-svg-backend-invalidate-format` resets all variants of the
  current preamble, including old macro and file stamps. Cancel pending
  refills, timers and failure marks, retire unclaimed workers and free
  their slots. Claimed jobs finish. Invalidate the old pool generation
  before deleting processes so late events and in-flight completions
  cannot recreate it. Start workers with `:noquery t`.
- **Settings.** Treat limits as session options. At the next scheduler
  pass reconcile lowered limits, trimming ready then warming workers in
  recency order. Either count at zero disables speculation and cancels
  retries. Never cancel foreground jobs to meet a new limit.

### Failures

Before delivery, failures affect speculation only. Keep retry state in
memory per pool generation. Limit each pool to one pending retry timer.

| Event | Action |
|---|---|
| Nonzero normal exit before the marker with a formula fault in `equation.log` | Disable this pool for the session. Reuse the existing fault classifier, including its disk-error exclusion. |
| Spawn error, unexpected startup exit (including status zero), startup signal, startup timeout, claim deadline or failed handoff | Stop and clean up. Retry after 5 s, then 30 s. Disable on the third consecutive failure. |
| Cancellation, expiration, eviction, preemption, disable or reset | Retire without failure or retry. |
| Confirmed delivery | Use the normal chain outcome, including errors, missing DVI and converter failures. |

During backoff or suppression retire other unclaimed workers, discard
refill opportunities and serve requests cold. Ignore stale retry timers.
A retry becomes one idle refill opportunity. A completed readiness
handshake resets startup failures. An unexpected exit while ready
retires the worker without automatic refill, so a program that repeatedly
prints the marker and exits cannot loop. Count repeated delivery failures
separately until a successful send. A different key starts clean.
A reset or restart clears suppression.

If a live claim fails before delivery, detach the old process, retire it
and run its ordinary cold START **once in the same equation slot** via
`--start-compile`. Preserve `--pending` and the original request context.
Do not enqueue a duplicate, call `--compile-done` or invoke callbacks
during this switch. Check ownership by process identity before detaching.
A cancelled or superseded claim cannot retry. Only the final chain may
store a result, notify waiters or record a formula failure.

Retirement is idempotent. Mark terminal and cancel timers before
`delete-process`, which can run the sentinel synchronously. Release only
the slot owned by this worker. Dispose of its buffer and directory once,
including partial startup and write failures. After handoff the existing
chain owns cleanup.

### Errors

Reuse `--latex-formula-error` with OFFSET equal to the newline count
of PREFIX. For warm input, accept coordinates only if the first error
belongs to `body.tex` and the adjusted line lies inside LATEX. Account
for nested file opens **and closes** before the error. A font definition
file can open and close before an undefined command on the same line.
When the source is ambiguous, in a nested file, or back in `worker.tex`
at `\end{document}`, preserve the message and omit both coordinates.
Keep cold parsing unchanged.

### Cancellation

`latex-to-svg-backend--stop` kills the process of a compile under its key.
A claimed worker is that process even before readiness. Cancellation
removes its registration before deletion and releases the equation slot
once via `latex-to-svg-backend--compile-done`. Unclaimed workers survive. A
request cancelled while it is queued never claims a worker.

### Code

- A new file, `latex-to-svg-backend-warm.el`, required by
  `latex-to-svg-backend-latex.el`: pools, workers and their states, the
  filter, the timers, eviction, failures.
- `latex-to-svg-backend-core.el`: owners in `--running`; `--fill-slots`
  uses optional dispatch callbacks supplied by the LaTeX engine and
  performs the slot transfer; an idle hook from which refills start.
- `latex-to-svg-backend--run-process-chain` starts each stage itself. The
  TeX stage of a warm compile is a process already running: add a stage
  form that adopts a running process (wait for its exit, check its output
  file). Share exit checks, logging and DONE with ordinary stages.
  Keep a single sentinel that delegates after handoff.
- `latex-to-svg-backend--compile` writes `body.tex` instead of
  `equation.tex` for a warm compile and computes OFFSET from PREFIX alone.
- Only for LuaTeX (`latex-to-svg-backend--luatex-p`): `\directlua` is
  LuaTeX's. pdfTeX keeps its `.fmt` file; a warm worker on top of it would
  save the fonts and `\begin{document}` too, but needs a way to wait
  without Lua (`\read` from the terminal is refused in nonstop mode; scroll
  mode would allow it). Not in scope.

### Tests

ERT, with `latex-to-svg-backend-tests--with-fake-processes`:

- scheduling, with `latex-to-svg-backend-jobs` 1: the cases of
  "Scheduling and slots"; that a slot is never held twice and always freed
  once (`--running` is empty at the end of every test);
- readiness: a marker split over two chunks is found; the preamble
  printing `L2S-READY` without the token does not count; a marker without
  its newline is not yet ready; the startup timeout kills the worker; a
  claimed worker that stalls falls back cold at the claim deadline;
- preemption: with one slot, a request of another pool retires a
  warming worker and starts cold at once, with no failure recorded;
- a worker that exits between being chosen and being sent the line: the
  request compiles cold;
- a request claims a ready worker: `body.tex` holds PREFIX, LATEX and
  SUFFIX, one line is sent, the SVG and metadata are stored;
- failures: all rows of "Failures"; a claimed worker that
  fails before delivery preserves waiters during cold fallback. Check
  backoff times and that a new key bypasses suppression. Clear it with
  `invalidate-format`;
- pools: two buffers with equal inputs share a pool; closing one keeps it;
  a changed binary stamp or declared file stamp retires its workers; a
  texres toolchain never gets a worker; the global maximum evicts the
  least-recently-used pool's ready worker and never a claimed one; the TTL;
- errors: an error in LATEX gets the LINE and COLUMN of today; an error at
  `\end{document}` gets none;
- cancellation: a claimed worker is killed and its slot freed once; a
  waiting worker stays;
- with `latex-to-svg-backend-warm-workers` 0, or a non-LuaTeX program,
  nothing changes.

End to end, require `dvilualatex` and `dvisvgm`: the SVGs of a corpus (inline,
display, `align`, a numbered equation, a colored one) through a warm
worker equal those of full compiles after stripping only generator header
comments. Compare metadata, baseline, x-height, dimensions and paths.
Include trailing comments, Unicode, multiline errors and a nested input.
Run base and Plex fixtures separately and report missing dependencies.

### Benchmarks

Through Emacs, not from the shell, extending
`dev/latex-to-svg-backend-benchmark.el`. Compare cold LuaTeX, phase 1 and,
later, phase 2, under the same `latex-to-svg-backend-jobs`. Record median
and p95 latency, CPU time, peak resident memory of all TeX processes and
the ready hit rate (ready claims divided by distinct eligible cache
misses). Report warming transfers, cold starts, retries, cancellations
and unused workers separately. Time from request to callback and verify
the cached image on re-query. Count speculative CPU through the final
refill. Use fresh cache roots, unique inputs, repeated runs and fixed
preamble, fonts and converter. Record sample counts and tool versions.

| Workload | Primary metric |
|---|---|
| First equation after starting Emacs | cold latency |
| One edit after 60 s idle | warm latency |
| Edits every 250 ms for 10 s | latency of the latest valid preview |
| Opening 30 new equations | first preview, total time |
| Opening 100 new equations | throughput, peak memory |
| Editing while a burst runs | cancellation and replacement latency |
| One slot, another pool warming | delay to first preview |
| A document with invalid equations | recovery time, unaffected previews |

Run on an otherwise idle machine and note its load with each result.

## Phase 2: batches (held)

Phase 1 moves work into idle time. From an empty pool, opening a
document with 30 new equations still costs 30 cold compiles plus refill.
The single-run wall times above do not measure aggregate CPU time. A
batch gives one worker several equations, one page each, so they share
one warm-up. The design below is a direction; it is not to be built
until the requirements of this section have answers, and it starts
opt-in: `latex-to-svg-backend-warm-batch-size` defaults to 0 (no
batches).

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
   (phase 1), a burst may find no ready worker: phase 2 must say where the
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
   compile records it. Requeue later members. If markers, page count,
   conversion or outputs are ambiguous, discard unverified pages and
   rerun outstanding members singly once. Never rebatch those retries.
   Validate the page-to-key mapping before publishing any SVG.
6. **Latency.** A batch delays its first page until the whole batch is
   typeset. Single-equation timings already include TeX shutdown and
   converter startup. The first-preview time of a batch must be
   measured, not extrapolated (see "Benchmarks"), before choosing a batch
   size.

## Plan

1. Measure resident memory and readiness through Emacs pipes with Plex.
2. Follow the [phase 1 implementation plan](../docs/superpowers/plans/2026-12-29-lualatex-warm-workers.md).
   Start disabled. Require passing lifecycle tests and corpus equivalence
   before release. A ready hit is about 0.23 s by construction, so its
   latency decides nothing. Enable by default only if, end to end through
   Emacs, the median latency of "one edit after 60 s idle" and of the
   latest valid preview in "edits every 250 ms" is below one second and
   better than cold, and the p95 of "opening 30 new equations" and "one
   slot, another pool warming" is no worse than cold. Document measured
   memory, cancellation and burst costs. Otherwise retain opt-in.
3. Prototype phase 2 separately. Resolve all six requirements before
   proposing production changes. Keep batching disabled by default.

The lua-uni-algos report is independent of this work.

## Not pursued

- **Repairing LuaTeX `.fmt` files** (see "Why not a `.fmt` file"): fragile,
  per package, and the fonts, which are the cost, cannot be kept.
- **A LuaTeX that writes the SVG itself** from the boxes it typesets, as
  the texres server of `server-mode.md` renders in memory: it needs a DVI
  or SVG writer in Lua and the glyph outlines of every font. Too much for
  what remains (`dvisvgm`, 0.14 s per run).
- **Fork**: LuaTeX's Lua has no `os.fork`, so a worker cannot be cloned
  after warming, as the texres prototype forks its engine.
