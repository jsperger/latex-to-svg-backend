# Warm workers for LuaTeX (design, not built)

With a LuaTeX `latex-to-svg-backend-latex-program` (`lualatex`,
`dvilualatex`) the backend compiles the full preamble for every equation:
precompilation is off for LuaTeX (commit `2f879d9`, "Compile the full
preamble with a LuaTeX program"). With an OpenType preamble that costs
about 1.2 s per equation. This document specifies two changes that bring
a new equation under a second without a `.fmt` file:

1. **Warm workers** (phase 1): start the TeX program ahead of time, let it
   load the preamble and the fonts and pass `\begin{document}`, and have it
   wait for the equation. The equation then costs only its own typesetting.
2. **Batches in a warm worker** (phase 2): when more equations wait than
   there are warm workers, give one worker several equations, one per page.

It complements `server-mode.md`, which covers RaTeX and texres servers and
rejects batching; phase 2 answers its objections (see "Batches").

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

Not measured: the memory of a waiting worker. Its log reports 95 fonts
using 60 MB; expect 100–150 MB per worker. Measure it first (step 1 of
"Plan").

## Phase 1: warm workers

### The worker

A worker is one run of the TeX program in its own scratch directory (see
`latex-to-svg-backend--scratch-dir`), started with

    PROGRAM -interaction=nonstopmode -halt-on-error -jobname=equation worker.tex

and the environment of `latex-to-svg-backend--latex-environment`, as a
compile is. `-jobname=equation` keeps the names a compile has today:
`equation.log`, `equation.dvi`, `equation.aux`. `worker.tex` holds

    PREAMBLE
    MACROS
    \begin{document}
    \directlua{texio.write_nl("term", "L2S-READY") io.stdout:flush()
               io.read("l")}
    \input{body}
    \end{document}

PREAMBLE and MACROS are the `:preamble` and `:macros` of
`latex-to-svg-backend--latex-inputs`. Fonts that `unicode-math` and
fontspec load at `\begin{document}` are loaded before the worker waits.
`L2S-READY` on its output tells the backend it is waiting (see "Ready").

An equation is given to a worker by writing `body.tex` in its directory:

    PREFIX
    LATEX
    SUFFIX

the toolchain's `:prefix`, the equation and the toolchain's `:suffix` (the
baseline and x-height marks), as the compile writes them after
`\begin{document}` today; then sending one line on its stdin. TeX reads
`body.tex`, ends the document and exits; the rest is today's chain:
`dvisvgm` on `equation.dvi` (the toolchain's `:convert`), the store, the
metadata, the cleanup.

A worker serves one equation: TeX cannot start a second DVI file. It is
then gone, and the pool starts another (see "The pool").

### Errors

TeX reports an error in `body.tex` with an `l.N` line of `body.tex`, the
innermost file. `latex-to-svg-backend--latex-formula-error` reads the first
`! ` line and the `l.N` after it, so it works unchanged with OFFSET the
number of lines of PREFIX (today OFFSET counts the preamble, the macros and
`\begin{document}` too). Check that a `! ` line raised in `worker.tex`
after `\input{body}` (`Missing $ inserted` at `\end{document}`, say) still
gives no LINE, as today: its `l.N` names `worker.tex`, so LINE must be
taken only when TeX's file is `body.tex`. TeX prints the file in the
`(./body.tex` of its log; match the last opened file before the error.

A worker that exits before `L2S-READY` failed on the preamble or the
macros: the same fault a failed dump is today. Handle it the same way
(`latex-to-svg-backend--format-failed`): keep its log, warn once, fail every
request waiting for its pool with a `setup` failure naming the log, and
start no worker for that pool until one of its inputs changes. Without
that, a broken preamble would start workers in a loop.

### The pool

A pool is the set of workers for one key:

    (PROGRAM PREAMBLE MACROS PACKAGE-FILES MACRO-FILES TOOLCHAIN-STAMP)

the TeX program (see `latex-to-svg-backend--tex-command`), the texts and
file stamps of `latex-to-svg-backend--latex-inputs`, and the stamp of the
TeX installation (see `latex-to-svg-backend--toolchain-stamp`). A request
whose key matches takes a worker of the pool; a change of any part is a new
pool, and the old pool's waiting workers are killed. Two buffers with
different macros have two pools.

- **Size.** A new option, `latex-to-svg-backend-warm-workers` (integer,
  default 1; 0 turns warm workers off), is how many waiting workers a pool
  keeps. A pool is filled on its first request, not at load: the backend
  cannot know a buffer's macros before it asks.
- **Refill.** When a worker takes an equation, the pool starts a new
  worker, so the next equation finds one waiting.
- **Slots.** A warming worker uses a CPU for about a second, like a
  compile, so it takes a slot of `latex-to-svg-backend-jobs`: starting
  workers goes through `latex-to-svg-backend--schedule` behind the queued
  compiles, and a waiting worker frees its slot when it prints
  `L2S-READY`. Waiting workers do not count against the slots.
- **Lifetime.** A pool whose workers wait for
  `latex-to-svg-backend-warm-worker-ttl` seconds (default 300) is killed;
  the next request is a full compile and fills it again. Workers are killed
  by `latex-to-svg-backend-flush-format` and
  `latex-to-svg-backend-invalidate-format` too, and do not ask to be killed
  when Emacs exits (`set-process-query-on-exit-flag` nil).

### Dispatch

A LuaTeX request, in `latex-to-svg-backend--compile`:

1. With a waiting worker in its pool: take it, write `body.tex`, send the
   line, run the chain from the TeX stage's sentinel.
2. With a worker of its pool still warming: take it as well. The line
   waits in the pipe until TeX reads it, so the equation is ready as soon
   as the worker is, never later than a full compile started now.
3. Otherwise: the full compile of today, and the pool starts filling.

Point 2 makes "wait for a warm worker or compile cold" a non-question for
the first equation: a worker started now and a full compile started now
end together.

### Cancellation

`latex-to-svg-backend--stop` kills the process of a compile under its key.
A worker that took an equation is that process, and is killed as a compile
is. A waiting worker belongs to no key and is not touched.

### Code

- A new file, `latex-to-svg-backend-warm.el`, required by
  `latex-to-svg-backend-latex.el`: the pool table, starting, readiness,
  taking and killing workers.
- `latex-to-svg-backend--run-process-chain` starts each stage itself. The
  TeX stage of a warm compile is a process already running: add a stage
  form that adopts a running process (wait for its exit, check its output
  file) instead of starting one. The sentinel, logging and DONE are
  unchanged.
- `latex-to-svg-backend--compile` computes OFFSET from PREFIX alone for a
  warm compile.
- Only for LuaTeX (`latex-to-svg-backend--luatex-p`): `\directlua` is
  LuaTeX's. pdfTeX keeps its `.fmt` file; a warm worker on top of it would
  save the fonts and `\begin{document}` too, but needs a way to wait
  without Lua (`\read` from the terminal is refused in nonstop mode; scroll
  mode would allow it). Not in scope.

### Tests

ERT, with `latex-to-svg-backend-tests--with-fake-processes`:

- a request fills the pool; a second request takes the waiting worker and
  writes `body.tex` with PREFIX, LATEX and SUFFIX, and sends one line;
- a request taken by a warming worker completes when the worker does;
- a change of the preamble, macros, package files or TeX stamp kills the
  waiting workers and starts a new pool;
- a worker that exits before `L2S-READY` fails the waiting requests with a
  `setup` failure, warns once, and starts no worker until an input changes;
- an error in LATEX gets the LINE and COLUMN of today; an error at
  `\end{document}` gets none;
- cancelling a taken worker kills it; a waiting one stays;
- the TTL kills an idle pool; flushing kills every pool;
- warming workers take slots, waiting ones do not;
- with `latex-to-svg-backend-warm-workers` 0, or a non-LuaTeX program,
  nothing changes.

End to end, skipped without `dvilualatex`: the SVGs of a corpus through a
warm worker equal those of full compiles. Extend
`dev/latex-to-svg-backend-benchmark.el` with a warm LuaTeX run.

## Phase 2: batches in a warm worker

Phase 1 hides the warm-up from one equation at a time; it does not reduce
the work. Opening a document with 30 new equations still costs 30 warm-ups
(about 36 s of CPU), spread over the slots. A batch gives one worker
several equations, one page each, so they share one warm-up.

### The worker

`body.tex` holds a list of equations, each in its own page and group:

    \typeout{L2S-PAGE 1}
    \begin{l2spage}PREFIX LATEX_1 SUFFIX\end{l2spage}
    \typeout{L2S-PAGE 2}
    \begin{l2spage}PREFIX LATEX_2 SUFFIX\end{l2spage}
    ...

`standalone`'s `multi=l2spage` option makes each `l2spage` environment a
page; it goes in the worker's `\documentclass` options. Then `dvisvgm
--page=1- -o equation-%p.svg` writes one SVG per page in one run, each
with its own baseline and x-height marks.

To check before building: that `multi` and `varwidth` together give each
page the size of its equation, as one equation per document does today;
that a page's SVG equals the SVG of the same equation alone.

### When to batch

When a request finds no waiting worker in its pool and others of the same
pool are queued, the next ready worker takes up to
`latex-to-svg-backend-warm-batch-size` of them (default 8) in queue order.
With several workers ready, the queue is split between them, so a batch
does not stop equations running in parallel. A request alone is never
batched: a single new equation keeps phase 1's latency.

### Errors

`server-mode.md` rejects batches because an error in one equation affects
the others, must be traced back to its equation, and stops the batch. Here:

- `-halt-on-error` stays. TeX stops at the first error; the `L2S-PAGE N`
  line before the `! ` line names the equation. Equations before it are
  complete pages; the failed one and those after it go back to the front
  of the queue, the failed one alone, so its error is recorded exactly as
  a single compile would record it, with LINE and COLUMN from its own
  `body.tex`.
- The pages before the error are kept only if `equation.dvi` is readable
  after TeX's fatal error ("bad output DVI file produced"). To check. If it
  is not, the whole batch goes back to the queue, each equation alone,
  which is never slower than phase 1.
- Isolation: the group of each `l2spage` keeps local definitions to their
  equation. A global one (`\gdef`, `\global`, a counter) reaches the
  equations after it on the same page list, which a single compile does
  not do. The frontend sets the counters each numbered equation needs
  (`\setcounter` prefix), so numbering is safe; a `\gdef` in an equation is
  rare. Accept it, document it, and run an equation alone when it contains
  `\gdef`, `\global`, `\xdef` or `\newcommand` outside a group (a cheap
  text check), so that case is exact too.

### The first preview

A batch delays its first page until the whole batch is typeset. With the
measured costs (0.06 s of TeX per equation, `dvisvgm` for all pages at
once), a batch of 8 ends about 0.6 s after the line, against 1.2 s per
equation today, so the first page of a batch is still faster than a full
compile. The batch size bounds the delay.

### Code and tests

- Workers take a list of equations; the TeX stage's output is the list of
  page SVGs; the store moves each to its key's cache file.
- `latex-to-svg-backend--latex-formula-error` gains the page markers: find
  the last `L2S-PAGE N` before the first `! ` line.
- Tests: a batch of N stores N SVGs; an error in equation K keeps 1..K-1,
  reruns K alone and records its failure with LINE and COLUMN, and queues
  K+1..N again; a batch never takes a lone request; an equation with
  `\gdef` runs alone; the queue is split between ready workers.

## Plan

1. Measure a waiting worker's memory with the Plex preamble, and its
   warm-up time through Emacs's pipes, not a named pipe. Set the default of
   `latex-to-svg-backend-warm-workers` from it.
2. Phase 1, behind `latex-to-svg-backend-warm-workers`, LuaTeX only, with
   its tests. Release.
3. Check the two open points of phase 2 (`multi` with `varwidth`; the DVI
   after a fatal error), then phase 2, behind
   `latex-to-svg-backend-warm-batch-size` (0 turns it off).
4. Report the lua-uni-algos fault (zauguin/lua-uni-algos) with the
   reproduction above. It does not block this design, which dumps nothing.

## Not pursued

- **Repairing LuaTeX `.fmt` files** (see "Why not a `.fmt` file"): fragile,
  per package, and the fonts, which are the cost, cannot be kept.
- **A LuaTeX that writes the SVG itself** from the boxes it typesets, as
  the texres server of `server-mode.md` renders in memory: it needs a DVI
  or SVG writer in Lua and the glyph outlines of every font. Too much for
  what phase 2 leaves (`dvisvgm`, 0.14 s per run).
- **Fork**: LuaTeX's Lua has no `os.fork`, so a worker cannot be cloned
  after warming, as the texres prototype forks its engine.
