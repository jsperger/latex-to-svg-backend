# LuaTeX warm workers implementation plan

> **For agentic workers:** Use `superpowers:executing-plans` to implement this plan task by task. Check off each step as you go.

**Goal** — Give an uncached Markdown edit a subsecond median preview when
a compatible LuaTeX worker is already waiting.

**Architecture** — The FIFO scheduler can transfer an existing warm-up
slot to the oldest request. A single-use process waits after the preamble,
then joins the existing DVI conversion and cache path. Successful renders
trigger bounded speculative work only when foreground demand drains.

**Tech stack** — Emacs Lisp with lexical binding, ERT, Emacs process pipes,
LuaTeX and dvisvgm.

**Spec** — [Warm workers for LuaTeX](../../../dev/lualatex-warm-workers.md).
Implement phase 1 only. Keep the batching prototype outside this change.

## Global constraints

- Support Emacs 29.1 and later. Keep the public API and SVG keys unchanged.
- Limit warm dispatch to toolchains whose `:engine` is `latex`, with
  `--luatex-p` and a successful DVI pipeline; texres toolchains never get
  a worker. Preserve cold rendering, coalescing and engine fallback.
- Begin with target 0. Evaluate target 1, global maximum 2, startup timeout
  30 s, claim deadline 3 s and ready TTL 300 s. Either count at zero
  disables workers.
- Speculation never blocks demand: a head that cannot start preempts an
  unclaimed warming worker of another pool.
- Use direct argv, pipes, private scratch directories and UTF-8 Unix files.
  Never persist environment snapshots. No new runtime dependencies.
- Before real builds or benchmarks check `uptime`, `memory_pressure -Q`
  and `ps -Amo rss,pcpu,etime,comm | head -15`. Measure one worker first.
  Set job counts explicitly within the shared machine's resource budget.

## Review focus

1. A split marker or a marker after claim must deliver exactly once.
2. A coalesced claim that loses its process must keep both waiters.
3. Cancelling then requesting the same key must survive the old sentinel.
4. A delayed timer after invalidation must never resurrect a worker.
5. A closed nested input must not hide the equation's error coordinates.
6. A stalled claimed worker must fall back cold at the claim deadline.

## Files and verification

All paths are relative to the repository root. Function names beginning
with `--` below have the prefix `latex-to-svg-backend`. Use the existing
`tests/latex-to-svg-backend-tests.el` for fake processes and add
`tests/latex-to-svg-backend-warm-integration.el` for real tools. Keep core
independent of the LaTeX module. The new warm module requires core only.
LaTeX supplies the command, freshness checks and compile continuations.

For each task add the named ERT tests first, run the matching selector
and confirm the intended failure, then implement and rerun. For example,
for task 2 use the following command, replacing `warm-protocol` with the
specified selector for subsequent tasks.

```sh
emacs -Q -batch -L . -l ert -l tests/latex-to-svg-backend-tests.el \
  --eval '(ert-run-tests-batch-and-exit "warm-protocol")'
```

End each task with the checks CI runs: byte-compile with warnings as
errors, checkdoc, then the full offline suite. Expect zero warnings and
zero unexpected results. Review the diff and commit the task separately.

```sh
emacs -Q -batch -L . --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile latex-to-svg-backend-core.el \
  latex-to-svg-backend-latex.el latex-to-svg-backend-warm.el \
  latex-to-svg-backend-ratex.el latex-to-svg-backend-texres.el \
  latex-to-svg-backend.el tests/latex-to-svg-backend-tests.el \
  tests/latex-to-svg-backend-warm-integration.el
emacs -Q -batch -L . -l ert -l tests/latex-to-svg-backend-tests.el \
  -f ert-run-tests-batch-and-exit
git diff --check
```

Run checkdoc as `.github/workflows/ci.yml` does, with
`latex-to-svg-backend-warm.el` in its file list. Delete the `.elc` files
afterwards. Leave out files that do not exist yet.

### Task 1 — Prove the pipe protocol and measure one worker

**Files** — Create `tests/latex-to-svg-backend-warm-integration.el`.
Extend `dev/latex-to-svg-backend-benchmark.el` and
`.github/workflows/ci.yml`.

- [ ] Add the integration file to CI's byte-compile list. Add a step to
  the `render` job that runs it, and `texlive-luatex` to that job's apt
  packages (Debian needs it for `dvilualatex` and luaotfload). The Plex
  fixture skips in CI; the base fixture must run there.
- [ ] Add `warm-probe-pipe` to the integration suite. Start one worker
  with the literal spec template. Require a complete token within 30 s,
  a live blocked process and no completed DVI before release. Write
  `$x$` with the backend marks, send one line and require exit 0,
  readable DVI and an SVG with paths. Test EOF without a body separately.
- [ ] Run the integration command below with selector `warm-probe`.
  Implement `latex-to-svg-backend-benchmark-warm-probe ()` to return a
  plist with `:ready-ms`, `:rss-kib`, `:tex-ms` and `:svg-ms`. Use
  `make-process`, a deadline and `accept-process-output`. Read RSS
  for the waiting PID via `ps -o rss= -p PID` on macOS. Clean up with
  `unwind-protect`. Reuse production serialization once task 2 lands.
- [ ] Rerun for the base and Plex preambles. Record versions, load,
  actual command, output mode and single-worker memory in the spec.
  Stop if the blocking protocol or DVI check fails. Record missing
  dependencies as skips and leave defaults disabled without measurements.

```sh
emacs -Q -batch -L . -L dev -l ert -l tests/latex-to-svg-backend-warm-integration.el \
  --eval '(ert-run-tests-batch-and-exit "warm-probe")'
```

### Task 2 — Build the single-use worker

**Files** — Create `latex-to-svg-backend-warm.el`. Modify
`latex-to-svg-backend-latex.el`, the offline tests, the probe and
`.github/workflows/ci.yml`.

- [ ] Add `latex-to-svg-backend-warm.el` to CI's byte-compile and
  checkdoc lists in the same commit that creates it.
- [ ] Extend `--with-fake-processes` in the test namespace to inject filter
  chunks, capture stdin, signal send errors and advance fake timers.
  Keep synchronous deletion and allow a saved sentinel to fire twice.
  Isolate all pool tables, process maps and timers per test.
- [ ] Add `warm-protocol-split` and `warm-protocol-timeout`. Split the marker
  at every byte. Assert zero transitions before the last newline, one
  after duplicate markers, complete preserved output and one timeout
  after 30 s without a marker. Check EOF, missing binary and failed writes.
  Assert that a claim before readiness writes `body.tex` at once and
  sends the line only after the marker.
- [ ] Define `--warm-worker` as a struct with pool generation, state,
  owner, process, directory, buffer, token, scan position, deadlines,
  timers and event handler. Implement `--warm-start (worker context)`,
  `--warm-filter (process chunk)`, `--warm-sentinel (process event)` and
  idempotent `--warm-retire (worker reason)`. Use one sentinel throughout.
  Install the filter at spawn and append chunks without inserting newlines.
- [ ] Factor `--latex-body (toolchain latex)` returning a string shared
  by both writers. Verify byte equality with the current cold body,
  including empty prefix, trailing comment and non-ASCII input.
  Rerun `warm-protocol` and `warm-probe` using the shared template.

### Task 3 — Transfer slots without reordering requests

**Files** — Modify `latex-to-svg-backend-core.el` and offline tests.

- [ ] Add `warm-slots-fifo`, `warm-slots-transfer` and `warm-slots-preempt`
  for all four one-slot examples in the spec. Add a full queue with an
  unmatched head and a matching second request. Assert no bypass. With
  two slots and both worker types available, assert ready wins with
  spare capacity. With one slot held by another pool's warming worker,
  assert the head retires it (youngest first), starts cold at once and
  records no failure, retry or refill opportunity.
- [ ] Extend `--schedule (key start &optional engine dispatch)`. Preserve
  the first three queue fields. DISPATCH supplies `:choose` taking
  FREE-P and returning nil or a pair of worker identity and prior slot
  owner (nil for ready), and `:claim` taking WORKER. START stays nullary.
  Keep worker owners unique opaque symbols so equation string comparison
  and deletion never traverse mutable worker structures.
- [ ] In `--fill-slots` peek before popping. Replace a warming owner in
  place or reserve a free slot. Run the selected closure through
  `--start-compile`. Add `--release-worker-slot (owner)` that never
  touches pending waiters. Guard recursive drains and expose a deferred
  idle hook only when no queued or running foreground work remains.
- [ ] Run `warm-slots` with synchronous start failure and cancellation
  from a callback. Assert maximum running count never exceeds the limit,
  final queue and running list empty and ordinary engines unchanged.

### Task 4 — Bound pools and make refills demand-driven

**Files** — Modify `latex-to-svg-backend-warm.el`,
`latex-to-svg-backend-latex.el` and offline tests.

- [ ] Add `warm-pool-context`, `warm-pool-lru` and `warm-pool-reset`.
  Share equal snapshots across two buffers, kill one buffer and change
  argv, binary, package file, macro file, environment and cache root
  independently. Assert each changed input prevents reuse. Assert a
  texres toolchain gets no dispatch callbacks.
- [ ] Implement `--latex-warm-context (inputs toolchain)` returning nil
  or a snapshot per spec. Use `--toolchain-stamp binary nil` and compare
  declared file stamps separately. Check before refill, claim and
  delayed delivery. Test an edit to a declared file during warm-up.
  Define the five customization options in the LaTeX group: target,
  global maximum, startup timeout, claim deadline and TTL.
- [ ] Implement `--warm-dispatch (context)` returning task 3's callbacks,
  `--warm-success (context)` recording one opportunity and
  `--warm-refill ()` draining newest first via the idle hook. Reserve both
  limits before spawn. Do not evict a warming worker to admit a refill.
- [ ] Add `--warm-reset (&optional preamble)` to both format commands.
  Invalidate generations before process deletion. Trim on option changes.
  Test global cap 2 across three pools, all warming, target greater than
  cap, lowering either count to zero, expired TTL before its timer runs,
  stale retry and success events after flush. Advance beyond two TTLs
  with no requests and assert no new spawn. Run `warm-pool`.

### Task 5 — Adopt TeX and preserve callbacks on every exit

**Files** — Modify `latex-to-svg-backend.el`, `latex-to-svg-backend-core.el`,
`latex-to-svg-backend-latex.el`, `latex-to-svg-backend-warm.el` and offline tests.

- [ ] Add `warm-adopt-success`, `warm-adopt-retry` and `warm-adopt-cancel`.
  Drive a first cold success, an idle refill, then claims on either side
  of readiness. Assert one body write, one send, one conversion, one
  sidecar and exactly one outcome per live waiter.
- [ ] At `--enqueue` capture eligible context once per distinct job. An
  eligible cold compile starts with that snapshot, not the sentinel-time
  `exec-path` and `process-environment`; other compiles are unchanged.
  Give `--compile` optional context and worker arguments after TOOLCHAIN.
  Call `--warm-success` only after successful storage in a live generation.
  Restore the captured context in delayed continuations. Exercise a
  fallback into LaTeX, a killed requester and a cache hit.
- [ ] Extend `--run-process-chain` with an optional fifth stage field,
  an adoption function taking the normal stage sentinel. Register the
  process under KEY at claim. Use `--warm-deliver (worker sentinel)`
  to install the exit continuation and send after the body closes.
  Hold synchronous exit events until send returns. Reuse stage output
  validation and ordinary conversion. No second TeX process on success.
- [ ] Implement `--warm-fail (worker reason)` with the spec's failure
  table. Detach only the matching process. Invoke the saved cold START
  via `--start-compile` in the same slot once before delivery on failure.
  Test two waiters, startup timeout after claim, a stall past the claim
  deadline (cold fallback at 3 s, not 30 s), send error, exit during
  send, missing DVI, converter failure, disk trouble and a formula fault.
  Assert retry delays 5 and 30 s, then suppression, and no cold replay
  after delivery. Simulate a ready process exiting unused and assert
  that no refill loop starts.
- [ ] Cancel before readiness, during send and during conversion. Reuse
  the key immediately and fire the old sentinel. Verify the replacement
  remains registered, no stale notification, no leaked scratch files,
  timers or buffers. Run `warm-adopt` and the full offline suite.

### Task 6 — Verify diagnostics and visual equivalence

**Files** — Modify `latex-to-svg-backend-latex.el` and both test files.

- [ ] Add `warm-errors-source` with log fixtures for a closed font input,
  an open nested input, a wrapper line within the formula's numeric
  range, truncated text and a multiline Unicode formula. Check message,
  line and column independently.
- [ ] Extend `--latex-formula-error (dir latex offset &optional body-file)`.
  Apply the source check only for warm jobs. Count prefix newlines and
  omit uncertain locations. Run `warm-errors` and existing parser tests.
- [ ] Add `warm-corpus-base` and `warm-corpus-plex` using fresh cold and
  warm caches, one job and distinct formulas. Seed the pool separately
  and assert actual ready claims. Cover every fixture in the spec.
  Strip only generator comments. Compare SVG content, marks, dimensions,
  paths, metadata and diagnostics. Verify the cached result on re-query.
- [ ] Run the task 1 integration command with selector `warm-`. Require
  both corpora for enabling by default. Record skips and fix differences
  before release. Confirm no live test processes after teardown.

### Task 7 — Measure editing and decide defaults

**Files** — Modify `dev/latex-to-svg-backend-benchmark.el`,
`dev/lualatex-warm-workers.md`, `README.md`, `CHANGELOG.md` and the
LaTeX options if measurements support enabling them.

- [ ] Implement `latex-to-svg-backend-benchmark-warm (rounds jobs target)`
  returning per-workload samples. Exercise the public asynchronous API.
  Use the spec's eight workloads, fresh caches, explicit limits and
  bounded waits. Supply a fixed positive X-HEIGHT. In batch Emacs enable
  rendering on non-graphic displays and verify stored SVGs directly.
  Check actual image placement in a graphical Markdown buffer separately.
  Verify counters against a scripted cold miss, ready
  hit and cancelled transfer before collecting timings.
- [ ] Compare targets 0, 1 and 2 at matched job counts. Begin with one
  job. Include at least 20 ready edits per configuration that supports
  them. Report sample counts, median, p95, first and last preview,
  CPU through refill, peak aggregate RSS, misses by dispatch path,
  discarded work and host load. Treat a timed-out run as a failure.
- [ ] Apply the spec's release criteria: end-to-end medians for the idle
  edit and the 250 ms editing workloads, and p95 no worse than cold for
  opening 30 equations and for one slot with another pool warming. Do
  not decide on ready-hit latency alone. Set the claim deadline from the
  measured warm-up. Document DVI requirements, what phase 1 does not make
  subsecond, startup and memory costs, observed regressions, manual invalidation,
  disabling and the absence of batching. Keep target 0 if evidence
  is incomplete. Run both suites with the selected defaults and repeat
  the offline suite disabled. Review the final diff for unrelated changes.
