# Warm workers for LuaTeX (phase 1 implemented)

[Implementation plan](../docs/superpowers/plans/2026-12-29-lualatex-warm-workers.md)

With warming disabled the LaTeX engine compiles the full preamble on each LuaTeX cache miss
(commit `2f879d9`). With Plex fonts the measured TeX run took 1.22 s.
The target is a subsecond preview for an uncached edit with a worker
already waiting. A cold start, a busy queue or a rapid series of edits
can take longer. Phase 1 does not make every equation subsecond: the
first equation of a pool, opening a document of new equations and edits
faster than a warm-up plus a claim (about 1.6 s with Plex) still cost a
cold compile or what remains of a warm-up. The README must say so.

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

Memory of one waiting worker, and its warm-up (2026-12-29, one worker at a
time, load average 7–9):

| Preamble | Ready after | Resident | macOS footprint |
|---|---:|---:|---:|
| base | 0.4 s | 166 MiB | 125 MB |
| base + `unicode-math` | 0.8 s | 234 MiB | 183 MB |
| base + `unicode-math`, Plex Sans and Plex Math | 1.4 s | 507–515 MiB | 454 MB |

The font memory in TeX's log (95 fonts, 60 MB) is a small part of this.

An earlier template with fixed scratch names was run through Emacs pipes with
the backend's own marks and `dvisvgm` flags. Eleven cases gave the SVG of a
full compile: with the base preamble inline, display, `align`, a trailing
`%`, a color, non-ASCII text, `ngerman` and `french`; with Plex inline,
`align` and `ngerman`. At a load average of 15–17 the DVI came 0.02–0.07 s
after the line was sent, and the SVG about 0.25 s after that.

### Pipe probe (2026-12-30)

Emacs 32.0.50, LuaTeX 1.24.0 (TeX Live 2026), dvisvgm 3.6 on the
same Mac, load 5.13. One serial sample each via the plan's `warm-probe`
ERT command, with the DVI argv in “The worker” below. Setup ran a separate
cold compile with the existing font database. Both output times start at
release. RSS comes from `ps -o rss=` immediately before release.

| Preamble | Setup | Ready | RSS | DVI | SVG |
|---|---:|---:|---:|---:|---:|
| Base | 381 ms | 371 ms | 177 MiB | 28 ms | 243 ms |
| Base + German babel | 633 ms | 488 ms | 195 MiB | 30 ms | 259 ms |
| Plex | 1584 ms | 1502 ms | 515 MiB | 55 ms | 254 ms |

### Editing bursts (simulated)

`latex-to-svg-frontend` requests a preview after 0.05 s without input,
cancels the request before it, and expects failures (`:tentative`). While
the user types, a cancelled or failing request is therefore the normal
case, not the exception. A simulation with Plex times (warm-up 1.40 s, cold
1.60 s, ready hit 0.23 s, 12 s of edits, median over nine nearby intervals)
compared two refill rules, each edit cancelling the one before:

| Edit every | Refill rule, target | Edits shown | Edit to a preview at least as new, median | Last edit |
|---:|---|---:|---:|---:|
| 0.25 s | after a success, when idle, 1 | 4% | 7.3 s | 1.61 s |
| 0.25 s | "Refill" below, 1 | 6% | 5.3 s | 1.03 s |
| 0.5 s | after a success, when idle, 1 | 8% | 7.0 s | 1.61 s |
| 0.5 s | "Refill" below, 1 | 26% | 1.4 s | 1.16 s |
| 1 s | after a success, when idle, 1 | 23% | 5.4 s | 1.61 s |
| 1 s | "Refill" below, 1 | 67% | 0.8 s | 1.16 s |
| 1 s | "Refill" below, 2 | 100% | 0.24 s | 0.24 s |
| 2 s | either rule, 1 | 100% | 0.24 s | 0.24 s |

Every simulated render succeeds, which favors the first rule: in real use
that rule also gets no new worker after a formula with an error. No rule
makes continuous typing at four edits a second live, because each edit kills
the render of the one before. See "Front ends" for what would.

## Phase 1: warm workers

### The worker

A worker is one run of the TeX program in its own scratch directory (see
`latex-to-svg-backend--scratch-dir`), started with

    PROGRAM -interaction=nonstopmode -halt-on-error -file-line-error -jobname=equation ./l2s-worker-ID.tex

and the environment of `latex-to-svg-backend--latex-environment`, as a
compile is, with a pipe on its stdin and `:noquery t`. `-jobname=equation` keeps the names
a compile has today: `equation.log`, `equation.dvi`, `equation.aux`.
`-file-line-error` makes an error name its file (see "Errors").
Generate a fresh 16-digit hexadecimal ID for each worker. Store both
relative paths on the worker and use the literal `./` for both the main
file and the body. A bare name lets `TEXINPUTS` select another file,
even on a successful run. Fixed names in the scratch directory also
shadow project inputs. For example, a formula containing `\input{body.tex}`
would recursively read itself if the backend wrote it to `body.tex`.
Keep the cache key independent of ID. `./l2s-worker-ID.tex` holds

    \def\latextosvgbackendwait{\directlua{io.write(string.char(10), "TOKEN", string.char(10)) io.stdout:flush() if io.read("l") == nil then os.exit(1) end}\input{./l2s-body-ID.tex}}
    PREAMBLE
    MACROS
    \begin{document}
    \latextosvgbackendwait

The wait is a macro defined **before** the preamble, so its characters are
read with their ordinary category codes. Written after
`\begin{document}` it breaks with packages that make them active: with
`\usepackage[ngerman]{babel}`, `"` is active and the Lua chunk is a syntax
error, so no worker ever becomes ready.

PREAMBLE and MACROS are the `:preamble` and `:macros` of
`latex-to-svg-backend--latex-inputs`. TOKEN is the readiness marker (see
"Ready"). Fonts that `unicode-math` and fontspec load at
`\begin{document}` are loaded before the worker waits.

At delivery, write `./l2s-body-ID.tex` in the worker directory using `utf-8-unix`.
It holds the cold writer's exact concatenation, `PREFIX + LATEX + "\n" +
SUFFIX + "\end{document}"` and a newline, shared by both. An extra blank line before
LATEX can change TeX layout and error offsets. The newline after LATEX
protects the marks from a trailing `%`. Keep `\end{document}` in the body.
With it in the main file, an unclosed `align` meets the end of a
file and reports "File ended while scanning use of \align" instead of
"\begin{align} ... ended by \end{document}".

Close the file before sending `go\n` once, which happens after both
readiness and claim. A claimed worker can return to its pool only before
the body write begins (see "Cancellation").
EOF must abort the worker without trying to load a missing body.

On success use the existing DVI check, `dvisvgm` flags, store, metadata,
notification and cleanup. Each worker serves one equation and exits.

### Ready

Track readiness separately from ownership. The startup timer runs until
the complete marker arrives, even after a claim. A worker is
**undelivered** until delivery starts, immediately before the body write.

| State | Slot owner | Event and next state |
|---|---|---|
| Warming | Worker | Marker → ready, claim → claimed and warming |
| Ready | None | Claim → delivering |
| Claimed and warming | Equation | Marker → delivering, never release the slot here. Cancel → warming, the slot back to the worker in place. Overdue → see "Claim deadline" |
| Delivering | Equation | Write the body, install the chain, send the line → running |
| Running | Equation | TeX exits → existing conversion or failure path |
| Retired | None for this worker | Ignore late events |

Remove a worker from selection on claim. Cancel its TTL, record the claim
and register the process before any operation that can run a sentinel.
On marker receipt, cancel the startup timer and stop scanning. Keep
capturing the output. An unclaimed marker releases the worker slot and
wakes the scheduler. A claimed marker starts delivery directly. The
idle TTL starts on entry to ready.

- **Marker.** TOKEN is `L2S-READY-ID` with the worker's random ID
  substituted, to minimize accidental matches in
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
  30 s is far worse than a cold compile. A fixed limit does not work
  either: a preamble that takes 4 s to load would miss a 3 s limit every
  time and pay for both. So the limit scales with the pool. A warming worker
  is **overdue** once it is older, counted from its start, than

      max(latex-to-svg-backend-warm-worker-claim-timeout, 2 × ESTIMATE)

  and never later than the startup timeout. The option defaults to 3 s.
  ESTIMATE is the pool's last warm-up time, or the TeX time of its last
  cold compile while no worker has been ready yet; a proven pool always has
  one. An overdue worker cannot be claimed until it is ready. When a claimed
  worker becomes overdue, its request runs its cold START in the slot it
  holds. The worker goes on warming if another slot is free, and is retired
  otherwise. Neither counts as a failure: only the startup timeout says a
  worker is stuck. A request thus waits at most the limit plus a cold
  compile, and one stuck worker delays no later request again.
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
  warming worker that is not overdue, then cold. At capacity transfer the
  slot of such a warming worker if possible. Otherwise wait. Replace its
  owner in place before calling START. Transfer never adds a slot. A
  nonmatching head blocks later claims until it starts.
- **Speculation never blocks demand.** When the head cannot start
  because every slot is busy, and a slot is held by an unclaimed warming
  worker the head cannot take over, retire that worker (reason `preempted`:
  no failure, no retry, no refill opportunity) and give its slot to the
  head. Retire the youngest such worker first, since it has done the
  least work. This holds for **every** head: a RaTeX, texres or pdfTeX
  request has no dispatch callbacks, and must not wait behind a LuaTeX
  warm-up. So core calls a hook of its own,
  `latex-to-svg-backend--preempt-function`, nil or a function of no
  arguments that retires one such worker and returns non-nil when it did.
  This matters only with few slots; with the default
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
in order. A warm-up for another pool, or for a request of another engine,
is preempted, so the request starts at once.

### Refill

`latex-to-svg-backend-warm-workers` is the per-pool target (candidate 1,
0 disables). The first uncached request compiles cold. A pool is **proven**
once one of its SVGs, cold or warm, has been stored: only then is this
preamble known to give a usable DVI. Refill follows the use of a worker, not
the outcome of a render. An opportunity is recorded when

- the pool becomes proven;
- a worker of the pool is delivered, whether the formula then succeeds,
  fails or is cancelled;
- a request of a proven pool starts cold, except as the fallback of a
  failed claim, whose retry "Failures" governs.

A success-only rule leaves a user who types without a worker: a half-typed
formula fails, or is cancelled, and the next edit is cold.

Coalesce repeated opportunities. Defer the drain to the next event-loop turn
so a synchronous burst can finish enqueueing. Start a refill only when the
queue is empty and a slot is free; running requests do not block it, and a
later request can preempt it. Recheck before each start.

Process opportunities newest first. Each opportunity allows one start per
missing worker, up to the smaller of the target and the global cap. Count
all undelivered workers in that pool, including claims. A new opportunity
updates the remaining count to the current shortfall. Repeated requests
do not add their counts together.

Keep unused starts while waiting for a slot. Deduct one before each launch.
Recheck the target and global cap before starting each worker. Drop unused
starts if the pool is full, the cap blocks another launch with no eligible
victim, or a ready worker exits unexpectedly. Expiration, preemption,
eviction, return and flush never restore a spent start. For example, if
one slot fills a target of three, each worker may expire before the next
is ready. The pool still stops after three starts. Only the bounded
retries below can restart a failed refill without another request.
Drop empty pools with no outstanding work, retry or failure mark.
This prevents an expired pool from recreating itself indefinitely.

Compare target 1 with cap 1, and target 2 with cap 2, under repeated
cancellation before selecting the shipping default.

### Front ends

The backend cannot make fast typing live on its own: it does as it is told
when an edit cancels a render that needs 0.1 s more. Overleaf's editor never
stops a compile for an automatic one. It lets it finish, and then compiles
the newest text only. In the simulation above, at four edits a second and
target 1, that policy showed 22% of the edits instead of 6%, and the longest
wait for a newer preview fell from 11 s to 2.8 s. The last edit took 2.4 s
instead of 1.0 s, since it waits for the render before it. A front end can
choose it today: keep the running request, remember only the newest text,
and request that from the callback. This is a change to
`latex-to-svg-frontend`, not to this backend, and phase 1 does not depend on
it. Describe the choice in the README next to `latex-to-svg-backend-cancel`.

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
Check both sets of declared file stamps separately before refill and claim,
and before a cancelled claim returns its worker. Retire stale workers and
suppress stale refills. Keep the existing cold request semantics. Recheck
freshness at delivery for a worker claimed during startup. If stale, use the
same cold handoff as a failed claim without charging a retry to the pool.
Undeclared inputs, font updates and distribution changes that leave the
binary untouched (a `tlmgr update`, say) require manual invalidation; the
TTL bounds how long a worker can outlive them. Changing worker eligibility
must never change the persistent SVG key.

- **No buffer owns a pool.** Buffers whose inputs are equal share their
  pool; a buffer closing or changing its macros does not kill it, since
  another buffer may use it. A changed input is a new key, so the old pool
  is not used by that buffer any more; it ends by the TTL or by eviction.
- **Recency.** Update a monotonic sequence number on each eligible
  distinct compile request, including a first cold miss. Background work
  cannot make a pool more recent.

- **Global bound.** Distinct macros in several buffers make several pools,
  so a per-pool target alone does not bound memory:

  | Waiting workers | Base | `unicode-math` | Plex |
  |---:|---:|---:|---:|
  | 1 | 166 MiB | 234 MiB | 0.5 GiB |
  | 2 | 0.3 GiB | 0.5 GiB | 1 GiB |
  | 5 | 0.8 GiB | 1.1 GiB | 2.5 GiB |

  `latex-to-svg-backend-warm-workers-max` (candidate 1) caps all
  undelivered workers. Reserve capacity before spawning. At the
  cap evict only a ready worker of an older, different pool, oldest first.
  If all are warming or claimed, or none qualifies, skip this refill. With
  a cap of 1, switching between two preambles moves the one worker.
- **TTL.** Kill a ready worker after
  `latex-to-svg-backend-warm-worker-ttl` seconds (default 300). Check its
  deadline at claim too, since Emacs can delay a timer.
- **Invalidation.** `latex-to-svg-backend-flush-format` resets every pool.
  `latex-to-svg-backend-invalidate-format` resets all variants of the
  current preamble, including old macro and file stamps. Invalidate the
  generation first. Cancel speculative refills and retries, clear failure
  marks, retire unclaimed workers with their timers and free their slots.

  Active claims keep their equation slots, waiters and original absolute
  startup and claim deadlines. Check the process and claim identity for
  foreground events even after the pool has gone. A timely marker still
  delivers once if the inputs are fresh. The first deadline or terminal
  event before readiness detaches and retires the worker and runs the
  saved cold START once in the same slot. A worker from a reset pool
  cannot return to warming, even with spare capacity. Cancelling the last
  waiter retires the claim without fallback. Delivered jobs finish normally.
  No old event or completion, including a cold fallback, may prove, refill,
  retry or otherwise change a pool, even a new one with the same key.
- **Exit.** With a worker always waiting, quitting Emacs would leave its
  scratch directory behind every time, until the daily cleanup. A function
  on `kill-emacs-hook` retires every worker. After a crash the pipe closes,
  the worker exits, and `latex-to-svg-backend--gc-scratch` deletes the
  directory as it does today.
- **Settings.** Treat limits as session options. At the next scheduler
  pass reconcile lowered limits, trimming ready then warming workers in
  recency order. Either count at zero disables speculation and cancels
  retries. Never cancel foreground jobs to meet a new limit.

### Failures

Before delivery, failures affect speculation only. Keep retry state in
memory per pool generation. Limit each pool to one pending retry timer.

| Event | Action |
|---|---|
| Nonzero normal exit before the marker with a formula fault in `equation.log` | Disable this pool for the session. Reuse the fault classifier as "Errors" extends it, since a worker's log has the `FILE:LINE:` form, including its disk-error exclusion. |
| Spawn error, unexpected startup exit (including status zero), startup signal, startup timeout or failed handoff (including a body that cannot be written) | Stop and clean up. Retry after 5 s, then 30 s. Disable on the third consecutive failure. |
| Expiration, eviction, preemption, overdue without a free slot, disable or reset of unclaimed workers | Retire without failure or retry. Active claims follow "Invalidation". |
| Cancellation of an undelivered claim | Return the worker to its pool (see "Cancellation"). |
| Confirmed delivery | Use the normal chain outcome, including errors, missing DVI and converter failures. |

During backoff or suppression retire other unclaimed workers, discard
refill opportunities and serve requests cold. Ignore stale retry timers.
A retry becomes one refill opportunity. Reset startup failures on a
readiness marker only when no starts remain and every other waiting worker
has also reported readiness. If the first worker starts but the second
always fails, the pool retries after 5 s and 30 s and stops on the third
failure. An unexpected exit while ready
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

Retirement is idempotent. Store its reason, mark terminal and cancel
timers before `delete-process`, which can run the sentinel synchronously:
an intended kill must never read as a crash. A directory whose TeX was
killed, or got its line, is never used again. Release only
the slot owned by this worker. Dispose of its buffer and directory once,
including partial startup and write failures. After handoff the existing
chain owns cleanup.

### Errors

Saving diagnostics is best effort for every engine. In `--compile-failed`
guard log path creation, reading and writing against `file-error`. If
saving fails, report it once to the waiters and return `:log nil` even
if a partial or older log exists. Neither the outcome nor its warning
should look up that path again. Preserve the original fault classification, tentative
and fallback rules, and call each live waiter's callback exactly once
when its request ends. Cleanup must still release the slot and scratch
directory. A log error after delivery never triggers a cold replay.

With `-file-line-error` TeX writes `./l2s-body-ID.tex:4: Undefined control
sequence.` where it wrote `! Undefined control sequence.`, and names the
innermost open file (`./nest.tex:2:`). No tracking of the files opened and
closed in the log is needed. Reuse `--latex-formula-error` with OFFSET equal
to the newline count of PREFIX, and for a warm job:

- accept as the first error either `! ` or `FILE:LINE: ` at the start of a
  line, FILE ending in an extension, and leave the location out of MESSAGE.
  Apply the disk-error exclusion ("I can't write on file") after that;
- give LINE only when FILE exactly matches this worker's saved relative
  body path and the line less OFFSET lies inside LATEX. Errors in other
  files, the marks or `\end{document}` have neither coordinate;
- take COLUMN from the `l.N` line as today, only when N is that same line.

Messages then match those of a cold compile, except for line numbers TeX
puts in the text ("on input line 6"). Keep cold parsing unchanged.

### Cancellation

`latex-to-svg-backend--stop` kills the process of a compile under its key.
A claimed worker is that process even before readiness. What happens
depends on delivery:

- **Undelivered.** The worker has read nothing of the equation. Return it to
  its pool: put the worker back in the slot in place of the key, unregister
  the process, and drain the queue. An edit every half second then keeps
  one warm-up going instead of killing one each time. Retire it instead when
  its pool was reset, its inputs are stale or a limit was lowered.
- **Delivered**, from the start of delivery on. Kill it, as today, and
  release the equation slot once via `latex-to-svg-backend--compile-done`.

Core knows nothing of workers, so the warm module puts a function on the
process at claim, as the process property `latex-to-svg-backend-release`,
and removes it at delivery. `--stop` calls it instead of `delete-process`
when it is there. Unclaimed workers survive. A request cancelled while it is
queued never claims a worker.

### Code

- A new file, `latex-to-svg-backend-warm.el`, required by
  `latex-to-svg-backend-latex.el`: pools, workers and their states, the
  filter, the timers, eviction, failures.
- `latex-to-svg-backend-core.el`: owners in `--running`; `--fill-slots`
  uses optional dispatch callbacks supplied by the LaTeX engine and
  performs the slot transfer; the preemption hook; the release property
  in `--stop`; a hook run when the queue is empty and a slot is free, from
  which refills start.
- `latex-to-svg-backend--run-process-chain` starts each stage itself. The
  TeX stage of a warm compile is a process already running: add a stage
  form that adopts a running process (wait for its exit, check its output
  file). Share exit checks, logging and DONE with ordinary stages.
  Keep a single sentinel that delegates after handoff.
- `latex-to-svg-backend--warm-event-function`, nil or an internal function
  called with each start, claim, delivery, return and retirement and its
  reason. The benchmark counts with it. It never gets environment values.
- `latex-to-svg-backend--compile` writes `./l2s-body-ID.tex` instead of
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
  claimed worker that becomes overdue leaves its request to a cold compile,
  records no failure, and cannot be claimed again until ready; the limit
  follows a slow pool's estimate;
- preemption: with one slot, a request of another pool, and a RaTeX
  request, retire a warming worker and start at once, with no failure
  recorded;
- refill: a delivered formula that fails, and one cancelled after
  delivery, are each followed by one refill; an unproven pool gets none;
  a refill starts while a request runs, and not while one is queued;
- a worker that exits between being chosen and being sent the line: the
  request compiles cold;
- a request claims a ready worker: its generated body holds PREFIX, LATEX and
  SUFFIX, one line is sent, the SVG and metadata are stored;
- failures: all rows of "Failures"; a claimed worker that
  fails before delivery preserves waiters during cold fallback. Check
  backoff times and that a new key bypasses suppression. Clear it with
  `invalidate-format`. Fail the cache log write after delivery with two
  waiters. Check both outcomes, nil log paths, cleanup and no replay;
- reset a claimed warm-up with two waiters, then withhold the marker.
  Advance through both original deadlines and fire old events again.
  Require one cold start, both callbacks and no stale pool activity.
  Repeat with a timely marker and with cancellation before the deadline;
- pools: two buffers with equal inputs share a pool; closing one keeps it;
  a changed binary stamp or declared file stamp retires its workers; a
  texres toolchain never gets a worker; the global maximum evicts the
  least-recently-used pool's ready worker and never a claimed one; the
  TTL; quitting Emacs deletes the scratch directories;
- errors: an error in LATEX gets the LINE and COLUMN of today; an error at
  `\end{document}` gets none;
- cancellation: an undelivered worker returns to its pool with its slot,
  and the next request claims it; a delivered one is killed and its slot
  freed once; a waiting worker stays;
- with `latex-to-svg-backend-warm-workers` 0, or a non-LuaTeX program,
  nothing changes.

Before real probes, corpus runs and timed workloads, run one ordinary
`dvilualatex` compile per toolchain and font setup in a private scratch
directory. Use the same font cache as the subsequent runs. Allow 300 s
for this setup, including any first-use luaotfload database generation.
Require exit zero and readable DVI. Record elapsed setup time separately,
clean up on every exit and report a setup timeout as a failure. Keep
the production startup timeout and the probe's marker deadline at 30 s.
This preparation belongs only to the test and benchmark harness. Leave
the backend cache and worker pools empty for the first measured request.

End to end, require `dvilualatex` and `dvisvgm`: the SVGs of a corpus (inline,
display, `align`, a numbered equation, a colored one) through a warm
worker equal those of full compiles after stripping only generator header
comments. Compare metadata, baseline, x-height, dimensions and paths.
Include trailing comments, Unicode, `ngerman` and `french` babel, multiline
errors, an unclosed environment and a nested input. Compare error messages
after replacing the numbers of "on input line N". Include two file
lookup cases. Put a different valid body first on `TEXINPUTS` under the
generated body's basename and require the requested SVG. Separately,
load a project's `body.tex` from a formula via `\input@path` and require
the same SVG as cold. Check the content in both cases even on exit zero.
Run base and Plex fixtures separately and report missing dependencies.

### Benchmarks

Extend `dev/latex-to-svg-backend-benchmark.el`. Check
`latex-to-svg-backend-available-p` before timing. Without SVG support
report the missing capability and collect no samples. In batch Emacs
use the public API with `:x-height 10 :color "#000000"` on requests and
re-queries. Leave the obsolete `latex-to-svg-backend-render-on-non-graphic`
unset. Verify stored SVGs and returned images, then check actual placement
separately in a graphical Markdown buffer. Report font setup separately
from the first backend request in a fresh Emacs.

Compare cold LuaTeX, phase 1 and, later, phase 2 under the same
`latex-to-svg-backend-jobs`. Record median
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
| Edits every 2 s for 20 s, one in four with an error | delay to a preview at least as new |
| Edits every 250 ms and every 1 s for 10 s | the same, reported only |
| Opening 30 new equations | first preview, total time |
| Opening 100 new equations | throughput, peak memory |
| Editing while a burst runs | cancellation and replacement latency |
| One slot, another pool warming | delay to first preview |
| A document with invalid equations | recovery time, unaffected previews |

In the editing workloads each edit cancels the one before, as
`latex-to-svg-frontend` does. Latency over the finished renders alone
misleads: when 2 of 41 edits are shown, their median can look good. So
measure, for **every** edit, the delay until its outcome or that of a newer
edit arrives, and report with it the share of edits that got an outcome and
the delay of the last one.

Run on an otherwise idle machine and note its load with each result.

### Phase 1 benchmark results (2026-12-30)

One serial run of each workload per configuration on the same shared
Mac as the pipe probe. Emacs 32.0.50, LuaTeX 1.24.0 in DVI mode and
dvisvgm 3.6. Each configuration ran in a fresh batch Emacs with one
compile slot and equal target and global maximum. Each workload started
with a new backend cache. The base preamble and the Plex extension are
the fixtures above. Repeat with a different target and preamble as needed.

```sh
emacs -Q -batch -L . -L dev -l dev/latex-to-svg-backend-benchmark.el \
  --eval '(prin1 (latex-to-svg-backend-benchmark-warm 1 1 1))'
```

For Plex, load `tests/latex-to-svg-backend-warm-integration.el` instead
of the benchmark file and bind `latex-to-svg-backend-preamble-packages`
to `latex-to-svg-backend-tests--plex` around the call.

The target-two rows predate a fix: a pool then never held more than one
waiting worker, so they measure a target of one. Repeat them before
drawing conclusions about target two.

**Default decision.** Keep the target at zero. With one worker the Plex
edit after a minute idle fell from 1,459 to 221 ms and the median of ten
edits two seconds apart fell from 1,452 to 217 ms. All ten got outcomes.
Target two gave 223 and 218 ms respectively. At 250 ms intervals with
one worker, 38 of 40 Plex edits were cancelled and the final edit still
took 1,423 ms. At one-second intervals only three of ten finished.

Opening 30 Plex equations with target one took 43.29 seconds, down from
44.27. All 30 started cold. The single preamble switch took 1,455 ms
versus 1,452 ms cold. With the base preamble the first preview took
583 ms versus 543 ms and switching took 536 ms versus 531 ms.
Load varied, so these differences may be noise. One run per configuration
cannot establish a p95 across document opens or switches. A single slot
also limits refill opportunities. Raising the target to two does not
guarantee two waiting workers or establish a memory bound for a busier
configuration.

With target two the same Plex open took 45.23 seconds. Peak observed
waiting memory for Plex was 540 MiB at target one and 543 MiB at two.
The median of 20 explicitly ready Plex hits was 199 ms at target one
and 193 ms at two. No run required a retry or a cold restart after a
claim. Before timing, separate font setup for targets zero, one and two
took 374, 371 and 357 ms for base and 1,294, 1,299 and 1,390 ms for Plex.

The control run confirmed one cold start, a cancelled warming claim
returned to its pool and one ready hit. A separate graphical Emacs with
`markdown-mode` displayed a 73 × 26 pixel SVG at the equation position
after a ready claim. The benchmark times callbacks, excluding placement.

The `ready` workload waits for a ready worker before each of 20 edits.
`idle` measures one edit 60 seconds after a seed. Editing runs submit
ten edits at two-second intervals (every fourth invalid), ten at one
second or forty at 250 ms, cancelling unfinished requests. `burst` queues
ten equations, then replaces an edit after 250 ms. `other` switches
preambles during warm-up. `invalid` opens twelve equations with every
fourth invalid. Opening throughput is the equation count divided by
total seconds.

<details>
<summary>One-job timings and resource use by workload</summary>

All times are milliseconds. Outcomes count callbacks, including expected
formula errors, over submissions. The difference counts cancellations.
Median and nearest-rank p95 use each submission's delay to its own or
a newer outcome. First and total run from the workload start to the
first and final callback. Last measures only the final submission.
A single observation gives no estimate of variation between runs.

CPU sums the last observed CPU time per TeX or converter process through
the final refill. RSS and waiting RSS are peak concurrent MiB for all
children and undelivered workers respectively. Sampling every 20 ms can
miss short processes, final CPU time and memory peaks. For seeded runs
CPU includes preparing the first worker. Paths count cold starts, ready
hits, warming transfers and cancellations while queued, in that order.
Returns count reusable cancelled claims. Preemptions and workers unused
at teardown show discarded warm-ups. Load is the one-minute average
at workload start.

| Fonts | Target | Workload | Outcomes | Median | p95 | First | Last | Total | CPU | RSS | Waiting | Paths | Returns | Preemptions | Unused | Load |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| base | 0 | first | 1/1 | 542 | 542 | 543 | 542 | 543 | 525 | 156 | 0 | 1/0/0/0 | 0 | 0 | 0 | 2.4 |
| base | 0 | idle | 1/1 | 559 | 559 | 559 | 559 | 559 | 529 | 182 | 0 | 1/0/0/0 | 0 | 0 | 0 | 2.4 |
| base | 0 | edits-2s | 10/10 | 541 | 569 | 563 | 536 | 18538 | 4947 | 168 | 0 | 10/0/0/0 | 0 | 0 | 0 | 2.0 |
| base | 0 | edits-250ms | 1/40 | 5392 | 9768 | 10268 | 515 | 10268 | 9755 | 155 | 0 | 40/0/0/0 | 0 | 0 | 0 | 2.3 |
| base | 0 | edits-1s | 10/10 | 552 | 648 | 542 | 545 | 9548 | 5357 | 170 | 0 | 10/0/0/0 | 0 | 0 | 0 | 2.4 |
| base | 0 | open-30 | 30/30 | 7896 | 15141 | 513 | 15694 | 15698 | 14926 | 175 | 0 | 30/0/0/0 | 0 | 0 | 0 | 2.8 |
| base | 0 | open-100 | 100/100 | 27006 | 51559 | 560 | 54347 | 54357 | 51834 | 177 | 0 | 100/0/0/0 | 0 | 0 | 0 | 3.4 |
| base | 0 | burst | 11/12 | 3696 | 6208 | 585 | 5958 | 6210 | 5918 | 174 | 0 | 11/0/0/1 | 0 | 0 | 0 | 3.5 |
| base | 0 | other | 1/1 | 531 | 531 | 531 | 531 | 531 | 508 | 180 | 0 | 1/0/0/0 | 0 | 0 | 0 | 3.5 |
| base | 0 | invalid | 12/12 | 3236 | 5912 | 537 | 5912 | 5914 | 5618 | 172 | 0 | 12/0/0/0 | 0 | 0 | 0 | 3.5 |
| base | 1 | first | 1/1 | 582 | 582 | 583 | 582 | 583 | 943 | 169 | 169 | 1/0/0/0 | 0 | 0 | 1 | 3.3 |
| base | 1 | idle | 1/1 | 201 | 201 | 201 | 201 | 201 | 890 | 172 | 171 | 0/1/0/0 | 0 | 0 | 1 | 3.3 |
| base | 1 | edits-2s | 10/10 | 207 | 231 | 167 | 214 | 18216 | 5287 | 175 | 175 | 0/10/0/0 | 0 | 0 | 1 | 3.4 |
| base | 1 | edits-250ms | 2/40 | 5142 | 9518 | 190 | 518 | 10270 | 10353 | 170 | 170 | 37/1/2/0 | 1 | 0 | 1 | 3.3 |
| base | 1 | edits-1s | 10/10 | 200 | 235 | 170 | 202 | 9204 | 5323 | 173 | 170 | 0/10/0/0 | 0 | 0 | 1 | 2.9 |
| base | 1 | open-30 | 30/30 | 7952 | 14878 | 496 | 15390 | 15408 | 15052 | 173 | 153 | 30/0/0/0 | 0 | 0 | 1 | 2.8 |
| base | 1 | open-100 | 100/100 | 26364 | 49888 | 510 | 52412 | 52463 | 50234 | 182 | 163 | 100/0/0/0 | 0 | 0 | 1 | 2.6 |
| base | 1 | burst | 11/12 | 3750 | 6057 | 546 | 5810 | 6062 | 6061 | 172 | 164 | 11/0/0/1 | 0 | 0 | 1 | 3.2 |
| base | 1 | other | 1/1 | 536 | 536 | 536 | 536 | 536 | 849 | 177 | 161 | 1/0/0/0 | 0 | 1 | 1 | 3.7 |
| base | 1 | invalid | 12/12 | 3088 | 5747 | 523 | 5747 | 5751 | 5852 | 176 | 146 | 12/0/0/0 | 0 | 0 | 1 | 3.7 |
| base | 1 | ready | 20/20 | 179 | 212 | 503 | 170 | 10822 | 10505 | 176 | 176 | 0/20/0/0 | 0 | 0 | 1 | 3.6 |
| base | 2 | first | 1/1 | 532 | 532 | 533 | 532 | 533 | 845 | 169 | 159 | 1/0/0/0 | 0 | 0 | 1 | 3.1 |
| base | 2 | idle | 1/1 | 204 | 204 | 204 | 204 | 204 | 856 | 171 | 171 | 0/1/0/0 | 0 | 0 | 1 | 3.1 |
| base | 2 | edits-2s | 10/10 | 196 | 204 | 163 | 202 | 18204 | 4967 | 172 | 172 | 0/10/0/0 | 0 | 0 | 1 | 2.5 |
| base | 2 | edits-250ms | 4/40 | 4129 | 8503 | 168 | 503 | 10257 | 10401 | 165 | 164 | 34/1/5/0 | 2 | 0 | 1 | 3.5 |
| base | 2 | edits-1s | 10/10 | 200 | 212 | 164 | 182 | 9185 | 5314 | 175 | 172 | 0/10/0/0 | 0 | 0 | 1 | 3.3 |
| base | 2 | open-30 | 30/30 | 7834 | 14542 | 495 | 15034 | 15051 | 14567 | 178 | 158 | 30/0/0/0 | 0 | 0 | 1 | 3.6 |
| base | 2 | open-100 | 100/100 | 25365 | 47734 | 497 | 50209 | 50257 | 47900 | 179 | 161 | 100/0/0/0 | 0 | 0 | 1 | 3.3 |
| base | 2 | burst | 11/12 | 3240 | 5481 | 495 | 5234 | 5486 | 5544 | 172 | 159 | 11/0/0/1 | 0 | 0 | 1 | 3.6 |
| base | 2 | other | 1/1 | 493 | 493 | 493 | 493 | 493 | 784 | 162 | 162 | 1/0/0/0 | 0 | 1 | 1 | 3.3 |
| base | 2 | invalid | 12/12 | 3090 | 5577 | 592 | 5577 | 5582 | 5688 | 178 | 154 | 12/0/0/0 | 0 | 0 | 1 | 3.3 |
| base | 2 | ready | 20/20 | 168 | 195 | 497 | 168 | 10108 | 9911 | 175 | 174 | 0/20/0/0 | 0 | 0 | 1 | 3.1 |
| plex | 0 | first | 1/1 | 1465 | 1465 | 1466 | 1465 | 1466 | 1446 | 496 | 0 | 1/0/0/0 | 0 | 0 | 0 | 3.8 |
| plex | 0 | idle | 1/1 | 1459 | 1459 | 1459 | 1459 | 1459 | 1426 | 512 | 0 | 1/0/0/0 | 0 | 0 | 0 | 3.8 |
| plex | 0 | edits-2s | 10/10 | 1452 | 1517 | 1441 | 1462 | 19462 | 14039 | 518 | 0 | 10/0/0/0 | 0 | 0 | 0 | 6.6 |
| plex | 0 | edits-250ms | 1/40 | 6323 | 10699 | 11201 | 1447 | 11201 | 10581 | 496 | 0 | 40/0/0/0 | 0 | 0 | 0 | 5.1 |
| plex | 0 | edits-1s | 1/10 | 6001 | 10502 | 10502 | 1500 | 10502 | 10400 | 513 | 0 | 10/0/0/0 | 0 | 0 | 0 | 7.3 |
| plex | 0 | open-30 | 30/30 | 22582 | 42690 | 1453 | 44266 | 44269 | 43275 | 540 | 0 | 30/0/0/0 | 0 | 0 | 0 | 6.6 |
| plex | 0 | open-100 | 100/100 | 74829 | 139727 | 1551 | 147230 | 147248 | 144316 | 541 | 0 | 100/0/0/0 | 0 | 0 | 0 | 4.5 |
| plex | 0 | burst | 11/12 | 9772 | 16387 | 1479 | 16137 | 16389 | 16090 | 534 | 0 | 11/0/0/1 | 0 | 0 | 0 | 2.2 |
| plex | 0 | other | 1/1 | 1452 | 1452 | 1452 | 1452 | 1452 | 1424 | 521 | 0 | 1/0/0/0 | 0 | 0 | 0 | 2.5 |
| plex | 0 | invalid | 12/12 | 9202 | 17037 | 1446 | 17037 | 17038 | 16751 | 543 | 0 | 12/0/0/0 | 0 | 0 | 0 | 2.6 |
| plex | 1 | first | 1/1 | 1448 | 1448 | 1448 | 1448 | 1448 | 2670 | 517 | 517 | 1/0/0/0 | 0 | 0 | 1 | 2.4 |
| plex | 1 | idle | 1/1 | 221 | 221 | 221 | 221 | 221 | 2642 | 509 | 509 | 0/1/0/0 | 0 | 0 | 1 | 2.3 |
| plex | 1 | edits-2s | 10/10 | 217 | 252 | 185 | 215 | 18218 | 15065 | 540 | 540 | 0/10/0/0 | 0 | 0 | 1 | 2.3 |
| plex | 1 | edits-250ms | 2/40 | 6047 | 10424 | 198 | 1423 | 11176 | 12894 | 514 | 510 | 34/1/5/0 | 4 | 0 | 1 | 2.2 |
| plex | 1 | edits-1s | 3/10 | 3930 | 8432 | 186 | 1428 | 10434 | 12659 | 532 | 532 | 7/1/2/0 | 0 | 0 | 1 | 2.2 |
| plex | 1 | open-30 | 30/30 | 22313 | 41846 | 1446 | 43281 | 43293 | 43723 | 538 | 526 | 30/0/0/0 | 0 | 0 | 1 | 2.3 |
| plex | 1 | open-100 | 100/100 | 73110 | 137982 | 1436 | 145498 | 145540 | 143852 | 541 | 512 | 100/0/0/0 | 0 | 0 | 1 | 2.1 |
| plex | 1 | burst | 11/12 | 9652 | 16148 | 1459 | 15901 | 16153 | 17094 | 546 | 516 | 11/0/0/1 | 0 | 0 | 1 | 3.1 |
| plex | 1 | other | 1/1 | 1455 | 1455 | 1455 | 1455 | 1455 | 2675 | 517 | 517 | 1/0/0/0 | 0 | 1 | 1 | 3.0 |
| plex | 1 | invalid | 12/12 | 9178 | 17083 | 1441 | 17083 | 17088 | 18158 | 538 | 509 | 12/0/0/0 | 0 | 0 | 1 | 3.3 |
| plex | 1 | ready | 20/20 | 199 | 223 | 1549 | 189 | 29873 | 30510 | 532 | 531 | 0/20/0/0 | 0 | 0 | 1 | 2.8 |
| plex | 2 | first | 1/1 | 1532 | 1532 | 1533 | 1532 | 1533 | 2829 | 498 | 489 | 1/0/0/0 | 0 | 0 | 1 | 2.9 |
| plex | 2 | idle | 1/1 | 223 | 223 | 223 | 223 | 223 | 2674 | 539 | 539 | 0/1/0/0 | 0 | 0 | 1 | 2.9 |
| plex | 2 | edits-2s | 10/10 | 218 | 260 | 186 | 231 | 18234 | 15320 | 534 | 534 | 0/10/0/0 | 0 | 0 | 1 | 2.2 |
| plex | 2 | edits-250ms | 2/40 | 6084 | 10460 | 190 | 1460 | 11212 | 13204 | 517 | 517 | 34/1/5/0 | 4 | 0 | 1 | 2.7 |
| plex | 2 | edits-1s | 3/10 | 4003 | 8505 | 200 | 1503 | 10506 | 12808 | 510 | 510 | 7/1/2/0 | 0 | 0 | 1 | 2.8 |
| plex | 2 | open-30 | 30/30 | 23044 | 43707 | 1611 | 45218 | 45230 | 45604 | 525 | 492 | 30/0/0/0 | 0 | 0 | 1 | 2.9 |
| plex | 2 | open-100 | 100/100 | 74486 | 139144 | 1546 | 146445 | 146498 | 144931 | 541 | 514 | 100/0/0/0 | 0 | 0 | 1 | 2.8 |
| plex | 2 | burst | 11/12 | 9436 | 15958 | 1447 | 15711 | 15963 | 16933 | 520 | 520 | 11/0/0/1 | 0 | 0 | 1 | 5.9 |
| plex | 2 | other | 1/1 | 1447 | 1447 | 1447 | 1447 | 1447 | 2685 | 506 | 503 | 1/0/0/0 | 0 | 1 | 1 | 5.0 |
| plex | 2 | invalid | 12/12 | 9200 | 16966 | 1455 | 16966 | 16971 | 17931 | 521 | 514 | 12/0/0/0 | 0 | 0 | 1 | 4.6 |
| plex | 2 | ready | 20/20 | 193 | 216 | 1439 | 189 | 29394 | 30078 | 544 | 543 | 0/20/0/0 | 0 | 0 | 1 | 4.1 |

</details>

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

1. **Scheduling.** A batch is formed in `--fill-slots`, from queued requests
   of one pool, before they get individual slots; the batch holds exactly
   one slot for all its members. Since refill waits for an empty queue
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
5. **Errors.** `-halt-on-error` stays. Put each member in a file of its
   own, `eq-N.tex`, so `-file-line-error` names the failed member; the
   `L2S-BEGIN N` before the error must agree. Members before it are kept (if the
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

1. Memory and readiness are measured (see "Measurements"). Repeat them from
   the probe of the implementation plan.
2. Follow the [phase 1 implementation plan](../docs/superpowers/plans/2026-12-29-lualatex-warm-workers.md).
   Start disabled. Require passing lifecycle tests and corpus equivalence
   before release. A ready hit is about 0.3 s by construction, so its
   latency decides nothing. Enable by default only if, end to end through
   Emacs with the Plex preamble:
   - the median of "one edit after 60 s idle" and of "edits every 2 s" is
     below one second and better than cold;
   - the p95 of "opening 30 new equations" and "one slot, another pool
     warming" is no worse than cold;
   - the waiting workers of the chosen defaults hold at most 600 MiB.

   With the base preamble, whose cold compile already takes about 0.5 s,
   require only that nothing gets slower. Edits every 250 ms and every 1 s
   are reported, not required: see "Editing bursts". Document measured
   memory, cancellation and burst costs. Otherwise retain opt-in.
3. Prototype phase 2 separately. Resolve all six requirements before
   proposing production changes. Keep batching disabled by default.

The lua-uni-algos report is independent of this work.

## Ideas from Overleaf and Apheleia

Read on 2026-12-29: [Overleaf](https://github.com/overleaf/overleaf) at
`e039ad2` (its compile service, `services/clsi`, and the editor's
`compiler.ts`) and [Apheleia](https://github.com/radian-software/apheleia)
at `3a83764`. The ideas are used, not the code: Overleaf is under the AGPL.

| Idea | Where it is from | Here |
|---|---|---|
| Never stop a compile for an automatic one; then compile only the newest text | Overleaf, `compiler.ts` | "Front ends" |
| Time limits that scale with the measured compile, with a floor and a cap | Overleaf, `getMaxOverhead` | "Claim deadline" |
| After a failure of the fast path, take the full path | Overleaf turns incremental compiles off after a server error | Cold fallback, in "Failures" |
| Discard the directory of a killed or timed-out compile | Overleaf, `doCompile` | "Failures" |
| Mark an intended kill before making it | Overleaf, `killedPids`; Apheleia, `:interrupted` | Retirement reasons |
| Keep per-request state in a closure, never in a global | Apheleia, issue 226 | The enqueue snapshot |
| Clean up on every exit path through one `ensure` function | Apheleia | Idempotent retirement |
| A hook that reports how each process ended | Apheleia, `apheleia-formatter-exited-hook` | `--warm-event-function` |
| `-file-line-error` | Overleaf, as an option | "Errors" |

Looked at and left out:

- **Batching.** Neither has anything like phase 2. Overleaf compiles a whole
  document in one run, and its editor's waiting (2.5 s after an edit, at
  most 5 s) groups edits, not equations. That delay is far too long here.
- **Caching.** Overleaf caches PDF pieces by the hash of their content and
  keeps the last two outputs. The cache here is already keyed by content
  and each SVG is one equation, so there is nothing to split.
- **Reusing the compile directory and its `.aux`.** This speeds up repeated
  runs of one document. An equation needs one run, and a clean directory
  keeps it independent.
- **Rate limits and refusing work when busy.** These protect a shared
  server. The slots and the cap do that here.
- **Interrupting politely** (Apheleia sends SIGINT and waits 0.1 s). That
  blocks Emacs, and a killed TeX leaves only a directory to delete.

## Not pursued

- **Repairing LuaTeX `.fmt` files** (see "Why not a `.fmt` file"): fragile,
  per package, and the fonts, which are the cost, cannot be kept.
- **A LuaTeX that writes the SVG itself** from the boxes it typesets, as
  the texres server of `server-mode.md` renders in memory: it needs a DVI
  or SVG writer in Lua and the glyph outlines of every font. Too much for
  what remains (`dvisvgm`, 0.14 s per run).
- **Fork**: LuaTeX's Lua has no `os.fork`, so a worker cannot be cloned
  after warming, as the texres prototype forks its engine.
