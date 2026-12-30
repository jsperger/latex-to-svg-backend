# LuaTeX warm workers implementation plan

> **For agentic workers:** Use `superpowers:executing-plans` to implement this plan task by task. Check off each step as you go.

**Goal** — Give an uncached Markdown edit a subsecond median preview when
a compatible LuaTeX worker is already waiting.

**Architecture** — The FIFO scheduler can transfer an existing warm-up
slot to the oldest request. A single-use process waits after the preamble,
then joins the existing DVI conversion and cache path. Each use of a worker,
whatever becomes of its formula, allows one bounded speculative refill. A
cancelled claim returns its worker until the worker has been sent its line.

**Tech stack** — Emacs Lisp with lexical binding, ERT, Emacs process pipes,
LuaTeX and dvisvgm.

**Spec** — [Warm workers for LuaTeX](../../../dev/lualatex-warm-workers.md).
Implement phase 1 only. Keep the batching prototype outside this change.

## Global constraints

- Support Emacs 29.1 and later. Keep the public API and SVG keys unchanged.
- Limit warm dispatch to toolchains whose `:engine` is `latex`, with
  `--luatex-p` and a successful DVI pipeline; texres toolchains never get
  a worker. Preserve cold rendering, coalescing and engine fallback.
- Begin with target 0. Evaluate target 1 with global maximum 1, and target 2
  with maximum 2. Startup timeout 30 s, claim timeout 3 s (a floor: the
  limit scales with the pool) and ready TTL 300 s. Either count at zero
  disables workers.
- Speculation never blocks demand, of any engine: a head that cannot start
  preempts an unclaimed warming worker it cannot take over.
- A Plex worker holds about 0.5 GiB. Never run more than two in a test.
- Use direct argv, pipes, private scratch directories and UTF-8 Unix files.
  Never persist environment snapshots. No new runtime dependencies.
- Before real builds or benchmarks check `uptime`, `memory_pressure -Q`
  and `ps -Amo rss,pcpu,etime,comm | head -15`. Measure one worker first.
  Set job counts explicitly within the shared machine's resource budget.

## Review focus

1. A split marker or a marker after claim must deliver exactly once.
2. A coalesced claim that loses its process must keep both waiters.
3. Cancelling an undelivered claim must return the worker and its slot once;
   cancelling a delivered one must survive the old sentinel when the same
   key is requested again.
4. Invalidation must preserve active claim deadlines and prevent stale
   timers and completions from recreating a pool.
5. Only the generated body may supply equation coordinates. Its name
   must neither shadow project files nor allow `TEXINPUTS` to replace it.
6. An overdue worker must leave its request to a cold compile, count as no
   failure and not be claimed again before it is ready.
7. A failed or cancelled formula must still be followed by one refill, and
   no requests must mean no refills.
8. A failed diagnostic log write must preserve every live waiter.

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
emacs -Q -batch -L . -L dev --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile latex-to-svg-backend-core.el \
  latex-to-svg-backend-latex.el latex-to-svg-backend-warm.el \
  latex-to-svg-backend-ratex.el latex-to-svg-backend-texres.el \
  latex-to-svg-backend.el tests/latex-to-svg-backend-tests.el \
  tests/latex-to-svg-backend-warm-integration.el
emacs -Q -batch -L . -l ert -l tests/latex-to-svg-backend-tests.el \
  -f ert-run-tests-batch-and-exit
git diff --check
```

`-L dev` lets the integration file `require` the benchmark, which holds the
probe. CI's byte-compile step needs it too.

Run checkdoc as `.github/workflows/ci.yml` does, with
`latex-to-svg-backend-warm.el` in its file list. Delete the `.elc` files
afterwards. Leave out files that do not exist yet.

### Task 1 — Prove the pipe protocol and measure one worker

**Files** — Create `tests/latex-to-svg-backend-warm-integration.el`.
Extend `dev/latex-to-svg-backend-benchmark.el` and
`.github/workflows/ci.yml`.

- [x] Add the integration file, and `-L dev`, to CI's byte-compile step. Add
  a step to the `render` job that runs it, and `texlive-luatex` to that
  job's apt packages (Debian needs it for `dvilualatex` and luaotfload). The
  Plex fixture skips in CI; the base fixture must run there.
- [x] Add `warm-probe-font-setup`. Test success and a simulated timeout,
  including cleanup and stopping before the marker probe on failure.
  Implement `latex-to-svg-backend-benchmark-prepare-fonts ()` in the
  benchmark. Run a separate cold `$x$` compile with the fixture's preamble
  and shared font cache in private scratch space. Require exit zero and
  readable DVI within 300 s. Kill a timed-out process, clean up with
  `unwind-protect` and report setup failures separately.
- [x] Run that helper once per toolchain and font setup before probing,
  corpus tests or benchmarks, including when a selector runs alone.
  Record setup time as `:font-setup-ms` outside all measured samples.
  Leave backend caches and pools empty. Keep production unchanged.
- [x] Add `warm-probe-pipe` to the integration suite. Start one worker
  with the literal spec template, the wait macro before the preamble. Require
  a complete token within 30 s of spawn, a live blocked process and no
  completed DVI before release. Write `$x$` with the backend marks and `\end{document}`,
  send one line and require exit 0, readable DVI and an SVG with paths. Test
  EOF without a body separately.
- [x] Add `warm-probe-babel`: the same with `\usepackage[ngerman]{babel}`,
  whose active `"` breaks a Lua chunk written after `\begin{document}`.
  Skip when babel-german is not installed. Add `texlive-lang-german` to the
  CI packages so it runs there.
- [x] Run the integration command below with selector `warm-probe`.
  Implement `latex-to-svg-backend-benchmark-warm-probe ()` to return a
  plist with `:font-setup-ms`, `:ready-ms`, `:rss-kib`, `:tex-ms` and `:svg-ms`.
  Use `make-process`, a deadline and `accept-process-output`. Read RSS
  for the waiting PID via `ps -o rss= -p PID` on macOS. Clean up with
  `unwind-protect`. Reuse production serialization once task 2 lands.
- [x] Rerun for the base and Plex preambles. Compare with the spec's
  "Measurements" (0.4 s and 166 MiB, 1.4 s and about 510 MiB) and record
  versions, load, command and output mode there. Investigate a memory
  difference over a quarter before going on.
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

- [x] Add `latex-to-svg-backend-warm.el` to CI's byte-compile and
  checkdoc lists in the same commit that creates it.
- [x] Extend `--with-fake-processes` in the test namespace to inject filter
  chunks, capture stdin, signal send errors and advance fake timers.
  Keep synchronous deletion and allow a saved sentinel to fire twice.
  The fake process is a vector, so stub `process-put` and `process-get` too.
  Isolate all pool tables, process maps and timers per test.
- [x] Add `warm-protocol-split` and `warm-protocol-timeout`. Split the marker
  at every byte. Assert zero transitions before the last newline, one
  after duplicate markers, complete preserved output and one timeout
  after 30 s without a marker. Check EOF, missing binary and failed writes.
  Assert that a claim before readiness writes nothing, and that the marker
  then writes the generated body and sends the line, in that order.
- [x] Add `warm-protocol-paths`. Generate a fresh 16-digit hexadecimal ID
  per worker. Assert distinct names across two workers, the exact argv
  path `./l2s-worker-ID.tex`, `\input{./l2s-body-ID.tex}` in the main
  file, `L2S-READY-ID` as the marker and an unchanged SVG key.
- [x] Define `--warm-worker` as a struct with pool generation, state,
  owner, process, directory, both relative paths, buffer, token, scan
  position, deadlines, timers and event handler. Implement `--warm-start (worker context)`,
  `--warm-filter (process chunk)`, `--warm-sentinel (process event)` and
  idempotent `--warm-retire (worker reason)`, which stores REASON before
  `delete-process`. Use one sentinel throughout. Retire all workers from
  `kill-emacs-hook`. Report each start, claim, delivery, return and
  retirement to `--warm-event-function`.
  Install the filter at spawn and append chunks without inserting newlines.
- [x] Factor `--latex-body (toolchain latex)` returning PREFIX, LATEX, a
  newline, SUFFIX and `\end{document}`, shared by both writers. Verify byte
  equality with the current cold body, including empty prefix, trailing
  comment and non-ASCII input. Rerun `warm-protocol` and `warm-probe` using
  the shared template.

### Task 3 — Transfer slots without reordering requests

**Files** — Modify `latex-to-svg-backend-core.el` and offline tests.

- [x] Add `warm-slots-fifo`, `warm-slots-transfer` and `warm-slots-preempt`
  for all four one-slot examples in the spec. Add a full queue with an
  unmatched head and a matching second request. Assert no bypass. With
  two slots and both worker types available, assert ready wins with
  spare capacity. With one slot held by another pool's warming worker,
  assert the head retires it (youngest first), starts cold at once and
  records no failure, retry or refill opportunity. Repeat with a RaTeX
  head, which has no DISPATCH.
- [x] Extend `--schedule (key start &optional engine dispatch)`. Preserve
  the first three queue fields. DISPATCH supplies `:choose` taking
  FREE-P and returning nil or a pair of worker identity and prior slot
  owner (nil for ready), and `:claim` taking WORKER. START stays nullary.
  Keep worker owners unique opaque symbols so equation string comparison
  and deletion never traverse mutable worker structures.
- [x] Add `--preempt-function` to core, nil or a function of no arguments
  returning non-nil when it retired one unclaimed warming worker, youngest
  first. `--fill-slots` calls it for any head left without a slot after the
  transfer check. The warm module sets it when it loads.
- [x] Add `warm-slots-return`. In `--stop`, call the process property
  `latex-to-svg-backend-release` instead of `delete-process` when it is
  there. The function puts the worker's owner back in place of KEY, so the
  running count does not change, and the queue is drained once.
- [x] In `--fill-slots` peek before popping. Replace a warming owner in
  place or reserve a free slot. Run the selected closure through
  `--start-compile`. Add `--release-worker-slot (owner)` that never
  touches pending waiters. Guard recursive drains and expose a deferred
  refill hook, run only when the queue is empty and a slot is free. Running
  requests do not hold it back.
- [x] Run `warm-slots` with synchronous start failure and cancellation
  from a callback. Assert maximum running count never exceeds the limit,
  final queue and running list empty and ordinary engines unchanged.

### Task 4 — Bound pools and make refills demand-driven

**Files** — Modify `latex-to-svg-backend-warm.el`,
`latex-to-svg-backend-latex.el` and offline tests.

- [x] Add `warm-pool-context`, `warm-pool-lru` and `warm-pool-reset`.
  Share equal snapshots across two buffers, kill one buffer and change
  argv, binary, package file, macro file, environment and cache root
  independently. Assert each changed input prevents reuse. Assert a
  texres toolchain gets no dispatch callbacks.
- [x] Implement `--latex-warm-context (inputs toolchain)` returning nil
  or a snapshot per spec. Use `--toolchain-stamp binary nil` and compare
  declared file stamps separately. Check before refill, claim and
  delayed delivery. Test an edit to a declared file during warm-up.
  Define the five customization options in the LaTeX group: target,
  global maximum, startup timeout, claim timeout and TTL.
- [x] Add `warm-pool-refill`. Assert one refill after the pool's first
  stored SVG, after each delivery (formula stored, failed, cancelled) and
  after a cold start in a proven pool. Assert none from an unproven pool, a
  returned worker, a preemption or an eviction. Assert that a refill starts
  while a request runs, and not while one is queued.
- [x] Implement `--warm-dispatch (context)` returning task 3's callbacks,
  `--warm-prove (context)`, `--warm-want (pool)` recording one opportunity
  and `--warm-refill ()` draining newest first via the refill hook. Count
  every undelivered worker toward both limits and reserve them before spawn.
  Do not evict a warming worker to admit a refill.
- [x] Add `warm-pool-overdue`. Keep each pool's last warm-up time and last
  cold TeX time. Implement `--warm-limit (pool)` as the larger of the claim
  timeout and twice the warm-up time, else twice the TeX time, capped by the
  startup timeout and counted from the worker's start. Assert that a pool
  with a 4 s warm-up still gives its worker to a request, and that an
  overdue one is refused until ready.
- [x] Add `--warm-reset (&optional preamble)` to both format commands.
  Invalidate generations before process deletion. Cancel speculative
  timers and retire unclaimed workers. Preserve the original absolute
  startup and claim deadlines of active requests. Trim on option changes.
  Test caps 1 and 2 across three pools, all warming, target greater than
  cap, a returned worker at the cap, lowering either count to zero, expired
  TTL before its timer runs, stale retry and refill events after flush.
  Advance beyond two TTLs with no requests and assert no new spawn. Run
  `warm-pool`.

### Task 5 — Adopt TeX and preserve callbacks on every exit

**Files** — Modify `latex-to-svg-backend.el`, `latex-to-svg-backend-core.el`,
`latex-to-svg-backend-latex.el`, `latex-to-svg-backend-warm.el` and offline tests.

- [x] Add `warm-adopt-success`, `warm-adopt-retry` and `warm-adopt-cancel`.
  Drive a first cold success, an idle refill, then claims on either side
  of readiness. Assert one body write, one send, one conversion, one
  sidecar and exactly one outcome per live waiter.
- [x] At `--enqueue` capture eligible context once per distinct job. An
  eligible cold compile starts with that snapshot, not the sentinel-time
  `exec-path` and `process-environment`; other compiles are unchanged.
  Give `--compile` optional context and worker arguments after TOOLCHAIN.
  Record the TeX stage's time in the pool.
  Call `--warm-prove` only after successful storage in a live generation.
  Restore the captured context in delayed continuations. Exercise a
  fallback into LaTeX, a killed requester and a cache hit.
- [x] Extend `--run-process-chain` with an optional fifth stage field,
  an adoption function taking the normal stage sentinel. Register the
  process under KEY at claim. Use `--warm-deliver (worker sentinel)`
  to remove the release property, write and close the body, install the exit
  continuation and send, in that order.
  Hold synchronous exit events until send returns. Reuse stage output
  validation and ordinary conversion. No second TeX process on success.
- [x] Implement `--warm-fail (worker reason)` with the spec's failure
  table. Detach only the matching process. Invoke the saved cold START
  via `--start-compile` in the same slot once before delivery on failure.
  Test two waiters, startup timeout after claim, a body that cannot be
  written, send error, exit during send, missing DVI, converter failure,
  disk trouble and a formula fault.
  Assert retry delays 5 and 30 s, then suppression, and no cold replay
  after delivery. Simulate a ready process exiting unused and assert
  that no refill loop starts.
- [x] Implement `--warm-overdue (worker)`, run by a timer set at claim. It
  runs the cold START in the request's slot, and gives the worker a free
  slot of its own or retires it. Assert no failure or retry, three times in
  a row, and that both waiters are kept.
- [x] Cancel before readiness: assert that the worker is back in its pool
  with its slot, that no generated body exists, and that a new request claims
  the same process. Repeat ten times and assert one TeX process in all.
  Reset the pool, make its inputs stale or lower a limit first, and assert
  that the worker is retired instead.
- [x] Add `warm-adopt-reset` for both format commands. Reset partway
  through a claimed warm-up with two waiters. Withhold the marker and
  advance to the original deadline. Require exactly one cold START in
  the same slot, both callbacks once and no failure charged to the pool.
  Fire both old timers, marker and sentinel again after creating a new
  pool with the same key. Assert no mutation, retry, proof or refill
  from old events. Repeat with a timely marker (deliver once) and with
  cancellation of the last waiter (retire without fallback).
- [x] Guard foreground events by process and claim identity. Guard pool
  changes separately by generation, including cold fallback completion.
  After reset, retire a stalled worker at the first deadline or terminal
  event even when another slot is free.
- [x] Add `warm-adopt-log-write`. Force `file-error` writing the cached
  `.log` after a delivered failure with two waiters. Repeat with an old
  log present and with `--log-file` itself signaling `file-error`. Include
  a non-quiet waiter. Require two callbacks, the original kind, `:log nil`,
  no cold replay and complete slot and scratch cleanup. Check fallback
  and tentative requests still follow their ordinary rules.
- [x] In core's `--compile-failed` guard log path creation and copying.
  On file error warn the waiters and omit `:key` and `:log` from the
  `--failure` call. Give `--report-failure` an optional `no-log` argument
  to skip path lookup and linking on this path. Guard the diagnostic
  for a failed sidecar write against another path error too.
  Continue ordinary failure recording, fallback and notification.
- [x] Cancel during send and during conversion. Reuse
  the key immediately and fire the old sentinel. Verify the replacement
  remains registered, no stale notification, no leaked scratch files,
  timers or buffers. Run `warm-adopt` and the full offline suite.

### Task 6 — Verify diagnostics and visual equivalence

**Files** — Modify `latex-to-svg-backend-latex.el` and both test files.

- [x] Add `warm-errors-source` with log fixtures from `-file-line-error`
  runs: an error in LATEX, in a nested file, in the generated main file with a line
  number that would fit the formula, in the marks after it, a LaTeX error
  over several lines, "I can't write on file" with a location, truncated
  text and a multiline Unicode formula. Check message, line and column
  independently, and that MESSAGE holds no file name.
- [x] Extend `--latex-formula-error (dir latex offset &optional body-file)`.
  Pass the saved `./l2s-body-ID.tex` as BODY-FILE. Match that path exactly
  for coordinates. Test a different ID and the same basename elsewhere.
  With BODY-FILE accept `FILE:LINE: ` as well as `! ` and follow the rules
  of the spec's "Errors". Count prefix newlines. Leave cold parsing as it
  is. Use the same form to classify a worker whose preamble fails before
  the marker. Until this task lands, task 5's formula-fault test feeds a `! `
  log. Run `warm-errors` and existing parser tests.
- [x] Add `warm-corpus-base` and `warm-corpus-plex` using fresh cold and
  warm caches, one job and distinct formulas. Seed the pool separately
  and assert actual ready claims. Cover every fixture in the spec, `ngerman`
  and an unclosed `align` included.
  Strip only generator comments. Compare SVG content, marks, dimensions,
  paths, metadata and diagnostics, "on input line N" without its number.
  Verify the cached result on re-query.
- [x] Add `warm-corpus-inputs`. Put a valid but visibly different file
  with the generated body's basename in a directory first on `TEXINPUTS`.
  Set the search path before spawn and create the decoy before delivery.
  Separately render `\input{body.tex}` with a project `body.tex` on
  `\input@path`. Require actual ready claims, matching cold SVGs and
  correct cached results for both cases.
- [x] Run the task 1 integration command with selector `warm-`. Require
  both corpora for enabling by default. Record skips and fix differences
  before release. Confirm no live test processes after teardown.

### Task 7 — Measure editing and decide defaults

**Files** — Modify `dev/latex-to-svg-backend-benchmark.el`, the integration suite,
`dev/lualatex-warm-workers.md`, `README.md`, `CHANGELOG.md` and the
LaTeX options if measurements support enabling them.

- [ ] Add `warm-benchmark-api` to the integration suite. Simulate missing
  SVG support and require no processes or timing samples. With SVG support
  check a real batch miss, one successful callback and an immediate
  image on re-query. Run the task 1 command with selector `warm-benchmark`.
- [ ] Implement `latex-to-svg-backend-benchmark-warm (rounds jobs target)`
  returning per-workload samples. Exercise the public asynchronous API.
  Use the spec's workloads, fresh caches, explicit limits and
  bounded waits. Check `latex-to-svg-backend-available-p` first. Report
  missing SVG support without collecting timings. Run task 1's font
  preparation outside the workload and report its cost separately.
  In batch Emacs pass `:x-height 10 :color "#000000"` on every request
  and re-query. Leave the obsolete `latex-to-svg-backend-render-on-non-graphic`
  unset. Verify the stored SVG and the image returned on re-query.
  Check actual image placement in a graphical Markdown buffer separately.
  Count with `--warm-event-function`, and verify the
  counts against a scripted cold miss, ready hit and returned claim before
  collecting timings. In the editing workloads cancel each request at the
  next edit and record, for every edit, the delay to its outcome or that of
  a newer one.
- [ ] Compare target 0, target 1 with maximum 1 and target 2 with maximum 2
  at matched job counts. Begin with one
  job. Include at least 20 ready edits per configuration that supports
  them. Report sample counts, median, p95, first and last preview,
  share of edits shown, CPU through refill, peak aggregate RSS, misses by
  dispatch path, discarded work and host load. Treat a timed-out run as a failure.
- [ ] Apply the spec's release criteria with the Plex preamble: end-to-end
  medians for the idle edit and for edits every 2 s, p95 no worse than cold
  for opening 30 equations and for one slot with another pool warming, and
  at most 600 MiB in waiting workers. With the base preamble require only
  that nothing gets slower. Report the 250 ms and 1 s workloads without
  requiring them. Do not decide on ready-hit latency alone. Document DVI
  requirements, what phase 1 does not make subsecond, startup and memory
  costs, observed regressions, manual invalidation, disabling and the
  absence of batching. Next to `latex-to-svg-backend-cancel`, describe the
  two policies of the spec's "Front ends". Keep target 0 if evidence is
  incomplete. Run both suites with the selected defaults and repeat the
  offline suite disabled. Review the final diff for unrelated changes.
