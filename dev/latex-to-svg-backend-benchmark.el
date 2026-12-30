;;; latex-to-svg-backend-benchmark.el --- Time the two engines -*- lexical-binding: t -*-

;; Copyright (C) 2026 Andrea Alberti

;; Author: Andrea Alberti <a.alberti82@gmail.com>
;; Maintainer: Andrea Alberti <a.alberti82@gmail.com>
;; Assisted-by: Claude:claude-opus-5-5
;; URL: https://github.com/alberti42/latex-to-svg-backend

;;; Commentary:
;;
;; Compiles the same equations with the LaTeX, RaTeX and texres engines
;; and reports how long they take.  Each run uses a fresh temporary cache
;; directory, so every equation really compiles; the user's cache is not
;; touched.  Run it from a checkout:
;;
;;   emacs -Q -batch -L . -l dev/latex-to-svg-backend-benchmark.el \
;;         -f latex-to-svg-backend-benchmark-batch
;;
;; or, in a running Emacs with the package loaded, load this file and
;; call `M-x latex-to-svg-backend-benchmark'.  The LaTeX and texres runs
;; use the current preamble and `latex-to-svg-backend-precompile'; the `.fmt' is
;; built before the timing starts and its build time is reported
;; separately.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'latex-to-svg-backend)

(defvar latex-to-svg-backend-benchmark-equations
  '("$x^2$"
    "$\\alpha+\\beta=\\gamma$"
    "$e^{i\\pi}+1=0$"
    "$\\sqrt{x^2+y^2}$"
    "$\\frac{a}{b}$"
    "$\\hbar\\omega$"
    "$\\langle\\psi|\\phi\\rangle$"
    "$\\nabla\\cdot\\mathbf{E}=\\rho/\\varepsilon_0$"
    "\\[\\int_0^\\infty e^{-x^2}\\,dx=\\frac{\\sqrt{\\pi}}{2}\\]"
    "\\[\\sum_{n=1}^\\infty \\frac{1}{n^2}=\\frac{\\pi^2}{6}\\]"
    "\\[\\begin{pmatrix}a&b\\\\c&d\\end{pmatrix}\\]"
    "\\[\\lim_{x\\to 0}\\frac{\\sin x}{x}=1\\]"
    "\\[\\left(\\frac{\\partial f}{\\partial x}\\right)^2\\]"
    "\\[\\binom{n}{k}=\\frac{n!}{k!(n-k)!}\\]"
    "\\[\\oint_C \\mathbf{B}\\cdot d\\mathbf{l}=\\mu_0 I\\]"
    "\\[\\det(A-\\lambda I)=0\\]"
    "\\[\\mathcal{L}=\\bar\\psi(i\\gamma^\\mu\\partial_\\mu-m)\\psi\\]"
    "\\[f(x)=\\begin{cases}1&x>0\\\\0&x\\le 0\\end{cases}\\]"
    "\\begin{equation}\nF = ma\n\\end{equation}"
    "\\begin{align}\na&=b+c\\\\\nd&=e+f\n\\end{align}")
  "Equations the benchmark compiles; both engines accept all of them.")

(defun latex-to-svg-backend-benchmark--wait (pred timeout)
  "Process output until PRED returns non-nil or TIMEOUT seconds pass."
  (let ((end (+ (float-time) timeout)))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.005))))

(defun latex-to-svg-backend-benchmark--run (engine mode)
  "Compile every equation with ENGINE in MODE and return the timings.
MODE `sequential' compiles one equation, waits for its callback and
starts the next; `batch' queues all of them at once, as a front-end does
for a buffer, and times until the last is done.  Everything runs inside
this function's dynamic extent, so the process sentinels see the
temporary cache directory."
  (let* ((dir (make-temp-file "l2s-bench" t))
         (latex-to-svg-backend-cache-directory dir)
         (latex-to-svg-backend-warm-workers 0)
         (latex-to-svg-backend--warm-pools nil) (latex-to-svg-backend--warm-workers nil)
         (latex-to-svg-backend--warm-refill-timer nil)
         (latex-to-svg-backend-metadata-prefix nil)
         (latex-to-svg-backend--pending (make-hash-table :test 'equal))
         (latex-to-svg-backend--queue nil)
         (latex-to-svg-backend--running nil)
         (latex-to-svg-backend--processes (make-hash-table :test 'equal))
         (pending latex-to-svg-backend--pending)
         (equations latex-to-svg-backend-benchmark-equations)
         fmt-time times (done 0) wall)
    (unwind-protect
        (progn
          (when (memq engine '(latex texres))
            (let ((start (float-time)))
              (latex-to-svg-backend--ensure-format
               (latex-to-svg-backend--preamble)
               (and (eq engine 'texres) (latex-to-svg-backend--texres-link)))
              (setq fmt-time (- (float-time) start))))
          (pcase mode
            ('sequential
             (dolist (equation equations)
               (let ((key (latex-to-svg-backend--cache-key equation engine))
                     (ok nil)
                     (start (float-time)))
                 (latex-to-svg-backend equation :engine engine
                                       :callback (lambda (outcome)
                                                   (setq ok (null outcome))))
                 (latex-to-svg-backend-benchmark--wait
                  (lambda () (or ok (not (gethash key pending)))) 30)
                 (when ok
                   (cl-incf done)
                   (push (- (float-time) start) times)))))
            ('batch
             (let ((keys (mapcar (lambda (equation)
                                   (latex-to-svg-backend--cache-key equation engine))
                                 equations))
                   (start (float-time)))
               (dolist (equation equations)
                 (latex-to-svg-backend equation :engine engine
                                       :callback (lambda (outcome)
                                                   (unless outcome
                                                     (cl-incf done)))))
               (latex-to-svg-backend-benchmark--wait
                (lambda () (seq-every-p (lambda (k) (not (gethash k pending))) keys))
                120)
               (setq wall (- (float-time) start))))))
      (delete-directory dir t))
    (list :engine engine :mode mode :done done :total (length equations)
          :fmt fmt-time :times (nreverse times) :wall wall)))

(defun latex-to-svg-backend-benchmark--ms (seconds)
  "Return SECONDS as whole milliseconds."
  (round (* 1000 seconds)))

(defun latex-to-svg-backend-benchmark--line (run)
  "Return one line of the report for RUN."
  (let* ((ms #'latex-to-svg-backend-benchmark--ms)
         (sorted (sort (copy-sequence (plist-get run :times)) #'<))
         (n (length sorted)))
    (format "%-6s %-10s ok %2d/%2d  %s%s"
            (plist-get run :engine) (plist-get run :mode)
            (plist-get run :done) (plist-get run :total)
            (cond
             ((plist-get run :wall)
              (let ((wall (plist-get run :wall)))
                (format "total %5d ms  (%d ms per equation)"
                        (funcall ms wall)
                        (funcall ms (/ wall (plist-get run :total))))))
             ((zerop n) "no equation compiled")
             (t (format "median %4d  min %4d  max %4d ms"
                        (funcall ms (nth (/ n 2) sorted))
                        (funcall ms (car sorted))
                        (funcall ms (car (last sorted))))))
            (if-let* ((fmt (plist-get run :fmt)))
                (format "  [.fmt build %d ms]" (funcall ms fmt))
              ""))))

(defun latex-to-svg-backend-benchmark-report (&optional rounds)
  "Run ROUNDS rounds (default 2) of both engines in both modes.
An engine whose programs are not found is left out, with a line saying
so.  Return the report as a string."
  (let* ((engines (seq-filter #'latex-to-svg-backend-tools-available-p
                              '(latex ratex texres)))
         (lines (mapcar (lambda (engine)
                          (format "%-6s skipped: its programs are not found"
                                  engine))
                        (seq-difference '(latex ratex texres) engines))))
    (dotimes (_ (or rounds 2))
      (dolist (mode '(sequential batch))
        (dolist (engine engines)
          (push (latex-to-svg-backend-benchmark--line
                 (latex-to-svg-backend-benchmark--run engine mode))
                lines))))
    (concat (format "Emacs %s, precompile %s, appended preamble %s\n"
                    emacs-version latex-to-svg-backend-precompile
                    (if (string-empty-p latex-to-svg-backend-preamble-packages)
                        "empty" "set"))
            (string-join (nreverse lines) "\n")
            "\n")))

;;;###autoload
(defun latex-to-svg-backend-benchmark (&optional rounds)
  "Time the LaTeX, RaTeX and texres engines and show the report.
ROUNDS (default 2, or the prefix argument) is how many times each
engine runs in each mode.  Emacs is busy until it finishes."
  (interactive "P")
  (let ((report (latex-to-svg-backend-benchmark-report
                 (and rounds (prefix-numeric-value rounds)))))
    (with-current-buffer (get-buffer-create "*latex-to-svg-backend-benchmark*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert report))
      (display-buffer (current-buffer)))
    report))

(defun latex-to-svg-backend-benchmark-batch ()
  "Print the report to standard output, for `emacs -batch'."
  (princ (latex-to-svg-backend-benchmark-report)))

(defvar latex-to-svg-backend-benchmark--prepared nil)
(defvar latex-to-svg-backend-benchmark--setup-timeout 300)
(define-error 'latex-to-svg-backend-benchmark-timeout "Benchmark deadline exceeded")

(defun latex-to-svg-backend-benchmark--until (predicate seconds stage)
  (let ((end (+ (float-time) seconds)))
    (while (and (< (float-time) end) (not (funcall predicate)))
      (accept-process-output nil 0.005))
    (when (>= (float-time) end)
      (signal 'latex-to-svg-backend-benchmark-timeout (list stage)))))

(defun latex-to-svg-backend-benchmark--write (file text)
  (let ((coding-system-for-write 'utf-8-unix))
    (with-temp-file file (insert text))))

(defun latex-to-svg-backend-benchmark--exit (process seconds file)
  (latex-to-svg-backend-benchmark--until (lambda () (not (process-live-p process))) seconds file)
  (unless (and (eq (process-status process) 'exit)
               (zerop (process-exit-status process))
               (file-readable-p file))
    (error "Failed to produce %s: %s" file
           (latex-to-svg-backend--process-output (process-buffer process)))))

(defun latex-to-svg-backend-benchmark-prepare-fonts ()
  "Initialize the fixture's font cache and return setup milliseconds."
  (let* ((preamble (latex-to-svg-backend--preamble))
         (key (list preamble (executable-find "dvilualatex")
                    (getenv "TEXMFCACHE")))
         (prior (assoc key latex-to-svg-backend-benchmark--prepared)))
    (or (cdr prior)
        (let* ((default-directory (file-name-as-directory
                                   (make-temp-file "l2s-fonts-" t)))
               (buffer (generate-new-buffer " *l2s-fonts*"))
               (start (float-time)) process)
          (unwind-protect
              (progn
                (latex-to-svg-backend-benchmark--write "setup.tex" (concat preamble "\n\\begin{document}\n$x$\n\\end{document}\n"))
                (setq process (latex-to-svg-backend--start-process
                               'setup '("dvilualatex" "-interaction=nonstopmode"
                                        "-halt-on-error" "./setup.tex")
                               default-directory buffer #'ignore))
                (latex-to-svg-backend-benchmark--exit process latex-to-svg-backend-benchmark--setup-timeout "setup.dvi")
                (let ((ms (latex-to-svg-backend-benchmark--ms (- (float-time) start))))
                  (push (cons key ms) latex-to-svg-backend-benchmark--prepared)
                  ms))
            (when (and process (process-live-p process)) (delete-process process))
            (kill-buffer buffer)
            (delete-directory default-directory t))))))

(defun latex-to-svg-backend-benchmark-warm-probe (&optional eof)
  "Measure one waiting process, or test EOF without delivery."
  (let* ((setup (latex-to-svg-backend-benchmark-prepare-fonts))
         (id (format "%08x%08x" (random (expt 2 32)) (random (expt 2 32))))
         (main (concat "./l2s-worker-" id ".tex"))
         (body (concat "./l2s-body-" id ".tex"))
         (token (concat "L2S-READY-" id))
         (chain (latex-to-svg-backend--latex-toolchain))
         (default-directory (file-name-as-directory (make-temp-file "l2s-probe-" t)))
         (buffer (generate-new-buffer " *l2s-probe*"))
         process start ready rss sent tex)
    (unwind-protect
        (progn
          (latex-to-svg-backend-benchmark--write main (latex-to-svg-backend--warm-template (latex-to-svg-backend--latex-inputs) token body))
          (setq start (float-time)
                process (latex-to-svg-backend--start-process
                         'probe (list "dvilualatex" "-interaction=nonstopmode"
                                      "-halt-on-error" "-file-line-error"
                                      "-jobname=equation" main)
                         default-directory buffer #'ignore latex-to-svg-backend--latex-environment))
          (latex-to-svg-backend-benchmark--until (lambda ()
                                                   (or (not (process-live-p process))
                                                       (with-current-buffer buffer
                                                         (save-excursion
                                                           (goto-char (point-min))
                                                           (search-forward (concat "\n" token "\n") nil t)))))
                                                 30 'marker)
          (setq ready (float-time))
          (unless (and (process-live-p process) (not (file-exists-p "equation.dvi")))
            (error "Worker did not block: %s" (latex-to-svg-backend--process-output buffer)))
          (setq rss (string-to-number
                     (string-trim (car (process-lines "ps" "-o" "rss=" "-p"
                                                      (number-to-string (process-id process)))))))
          (if eof
              (progn
                (process-send-eof process)
                (latex-to-svg-backend-benchmark--until (lambda () (not (process-live-p process))) 10 'eof)
                (unless (and (= 1 (process-exit-status process))
                             (not (file-exists-p "equation.dvi")))
                  (error "Unexpected EOF outcome"))
                'eof)
            (latex-to-svg-backend-benchmark--write body (latex-to-svg-backend--latex-body chain "$x$"))
            (setq sent (float-time))
            (process-send-string process "go\n")
            (latex-to-svg-backend-benchmark--exit process 30 "equation.dvi")
            (setq tex (float-time)
                  process (latex-to-svg-backend--start-process
                           'svg (cadar (funcall (plist-get chain :convert)
                                                default-directory "equation.dvi"))
                           default-directory buffer #'ignore))
            (latex-to-svg-backend-benchmark--exit process 30 "equation.svg")
            (with-temp-buffer
              (insert-file-contents "equation.svg")
              (unless (search-forward "<path" nil t) (error "No SVG paths")))
            (list :font-setup-ms setup :ready-ms (latex-to-svg-backend-benchmark--ms (- ready start))
                  :rss-kib rss :tex-ms (latex-to-svg-backend-benchmark--ms (- tex sent))
                  :svg-ms (latex-to-svg-backend-benchmark--ms (- (float-time) sent)))))
      (when (and process (process-live-p process)) (delete-process process))
      (kill-buffer buffer)
      (delete-directory default-directory t))))

;;;; LuaTeX editing workloads

(defvar latex-to-svg-backend-benchmark-warm-workloads
  '(first idle edits-2s edits-250ms edits-1s open-30 open-100 burst other invalid ready)
  "Workloads to repeat in each round of the warm benchmark.")

(defun latex-to-svg-backend-benchmark--sample (name jobs target)
  ;; Sample only this run's children.  The last sample of each PID is
  ;; a lower bound on CPU time, since it misses the tail before exit.
  (let* ((latex-to-svg-backend-jobs jobs)
         (latex-to-svg-backend-warm-workers target)
         (latex-to-svg-backend-warm-workers-max target)
         (latex-to-svg-backend-cache-directory (make-temp-file "l2s-bench-" t))
         (latex-to-svg-backend--image-cache (make-hash-table :test 'equal))
         (latex-to-svg-backend--pending (make-hash-table :test 'equal))
         (latex-to-svg-backend--processes (make-hash-table :test 'equal))
         (latex-to-svg-backend--queue nil) (latex-to-svg-backend--running nil)
         (latex-to-svg-backend--warm-pools nil) (latex-to-svg-backend--warm-workers nil) (latex-to-svg-backend--warm-refill-timer nil)
         (cpu (make-hash-table :test 'eq))
         (peak 0) (waiting 0) (events nil)
         (latex-to-svg-backend--warm-event-function (lambda (kind id why) (push (list kind id why) events)))
         (host-load (load-average t)) (serial 0) (shown 0) (cancelled 0)
         (started 0) (errors 0) (fallbacks 0)
         (launch (symbol-function 'latex-to-svg-backend--start-process))
         (began (float-time)) first last sampler edits times active)
    (cl-labels
        ((sample ()
           (let ((sum 0) (idle 0) processes)
             (maphash (lambda (_ p) (push p processes)) latex-to-svg-backend--processes)
             (dolist (w latex-to-svg-backend--warm-workers)
               (cl-pushnew (latex-to-svg-backend--ww-process w) processes))
             (dolist (p processes)
               (when-let* ((pid (and p (process-id p)))
                           (attrs (process-attributes pid))
                           (rss (alist-get 'rss attrs)))
                 (puthash p (float-time (alist-get 'time attrs)) cpu)
                 (cl-incf sum rss)
                 (when-let* ((w (process-get p 'latex-to-svg-backend-worker))
                             ((memq (latex-to-svg-backend--ww-state w) '(warming ready claimed))))
                   (cl-incf idle rss))))
             (setq peak (max peak sum) waiting (max waiting idle))))
         (count-event (event &optional why)
           (cl-count-if (lambda (e) (and (eq event (car e))
                                         (or (not why) (eq (nth 2 e) why))))
                        events))
         (sleep-until (time)
           (while (< (float-time) time)
             (accept-process-output nil (max 0.001 (min 0.05 (- time (float-time)))))))
         (wait-ready ()
           (when (> target 0)
             (latex-to-svg-backend-benchmark--until (lambda () (seq-some (lambda (w) (eq (latex-to-svg-backend--ww-state w) 'ready))
                                                                         latex-to-svg-backend--warm-workers))
                                                    35 'ready)))
         (issue (&optional bad)
           (let* ((n (cl-incf serial))
                  (doc (format "$x_{%d}%s$" n (if bad "\\badcommand" "")))
                  (start (float-time))
                  (record (cons start nil))
                  (cb (lambda (outcome)
                        (let ((end (float-time)))
                          (when (cdr record) (error "Duplicate callback"))
                          (if bad
                              (unless (eq (plist-get outcome :kind) 'formula)
                                (error "Expected formula error"))
                            (when outcome (error "Unexpected outcome %s" (plist-get outcome :message)))
                            (unless (and (file-readable-p (latex-to-svg-backend--svg-file (latex-to-svg-backend--cache-key doc)))
                                         (latex-to-svg-backend doc :color "#000000" :x-height 10))
                              (error "Missing cached image")))
                          (when bad (cl-incf errors))
                          (setq first (or first end) last end)
                          (cl-incf shown)
                          (setcdr record end)))))
             (push record edits)
             (when (latex-to-svg-backend doc :callback cb :quiet t :tentative t
                                         :x-height 10 :color "#000000")
               (error "Unexpected cache hit"))
             (setq active cb)))
         (cancel ()
           (when (and active (latex-to-svg-backend-cancel active)) (cl-incf cancelled)))
         (finish ()
           (latex-to-svg-backend-benchmark--until (lambda () (= (+ shown cancelled) (length edits)))
                                                  (+ 45 (* 6 (length edits))) name))
         (seed ()
           (issue) (finish)
           (setq edits nil shown 0 first nil last nil active nil events nil started 0)
           (clrhash cpu)
           (setq peak 0 waiting 0 began (float-time))))
      (unwind-protect
          (cl-letf (((symbol-function 'latex-to-svg-backend--start-process)
                     (lambda (stage &rest args)
                       (when (eq stage 'latex) (cl-incf started))
                       (apply launch stage args))))
            (setq sampler (run-at-time 0 0.02 #'sample))
            (pcase name
              ('first (issue))
              ('control
               (issue) (finish)
               (latex-to-svg-backend-benchmark--until (lambda () (and latex-to-svg-backend--warm-workers
                                                                      (eq (latex-to-svg-backend--ww-state (car latex-to-svg-backend--warm-workers)) 'warming)))
                                                      5 'warming)
               (issue) (cancel) (wait-ready) (issue))
              ('idle (seed) (sleep-until (+ began 60))
                     (setq began (float-time)) (issue))
              ('other
               (seed)
               (when (> target 0)
                 (latex-to-svg-backend-benchmark--until (lambda () latex-to-svg-backend--warm-workers) 5 'warming))
               (let ((latex-to-svg-backend-preamble-packages (concat latex-to-svg-backend-preamble-packages "\n% other")))
                 (setq began (float-time))
                 (issue) (finish)))
              ('ready (seed)
                      (dotimes (_ 20) (wait-ready) (issue) (finish)))
              ((or 'edits-2s 'edits-1s 'edits-250ms)
               (seed) (wait-ready)
               (let ((interval (pcase name ('edits-2s 2) ('edits-1s 1) (_ 0.25))))
                 (setq began (float-time))
                 (dotimes (i (if (eq name 'edits-250ms) 40 10))
                   (sleep-until (+ began (* i interval)))
                   (cancel)
                   (issue (and (eq name 'edits-2s) (= 3 (% i 4)))))))
              ('burst
               (dotimes (_ 10) (issue))
               (issue) (sleep-until (+ began 0.25))
               (cancel) (issue))
              ((or 'open-30 'open-100 'invalid)
               (dotimes (i (pcase name ('open-30 30) ('open-100 100) (_ 12)))
                 (issue (and (eq name 'invalid) (= (% i 4) 2)))))
              (_ (error "Unknown workload %s" name)))
            (finish)
            (latex-to-svg-backend-benchmark--until (lambda () (not (or latex-to-svg-backend--running latex-to-svg-backend--warm-refill-timer
                                                                       (seq-some #'latex-to-svg-backend--pool-retry latex-to-svg-backend--warm-pools))))
                                                   100 'refill)
            (sample)
            ;; Records are newest first.  A cancelled edit waits until
            ;; the first completed replacement at least as recent.
            (let (next)
              (dolist (entry edits)
                (setq next (or (cdr entry) next))
                (unless next (error "Final edit never completed"))
                (push (latex-to-svg-backend-benchmark--ms (- next (car entry))) times)))
            (setq fallbacks (cl-count-if (lambda (e) (and (eq (car e) 'cold) (nth 2 e))) events))
            (let ((total 0.0))
              (maphash (lambda (_ time) (cl-incf total time)) cpu)
              (list :workload name :jobs jobs :target target :load host-load
                    :latencies-ms times :first-ms (latex-to-svg-backend-benchmark--ms (- first began))
                    :total-ms (latex-to-svg-backend-benchmark--ms (- last began)) :last-ms (car (last times))
                    :shown shown :errors errors :cancelled cancelled
                    :cold started :ready (count-event 'claim 'ready)
                    :warming (count-event 'claim 'warming)
                    :queued (- (+ (length edits) fallbacks) started
                               (count-event 'claim 'ready) (count-event 'claim 'warming))
                    :fallbacks fallbacks
                    :retries (count-event 'retry)
                    :returns (count-event 'return) :starts (count-event 'start)
                    :deliveries (count-event 'delivery)
                    :preempted (count-event 'retire 'preempted)
                    :unused (length (latex-to-svg-backend--warm-waiting))
                    :cpu-ms (latex-to-svg-backend-benchmark--ms total) :peak-kib peak :waiting-kib waiting)))
        (when sampler (cancel-timer sampler))
        (setq latex-to-svg-backend--queue nil)
        (dolist (key (hash-table-keys latex-to-svg-backend--pending)) (latex-to-svg-backend--stop key))
        (latex-to-svg-backend--warm-reset)
        (latex-to-svg-backend--warm-shutdown)
        (delete-directory latex-to-svg-backend-cache-directory t)))))

(defun latex-to-svg-backend-benchmark-warm (rounds jobs target)
  "Return ROUNDS of asynchronous LuaTeX samples with JOBS and TARGET.
Use the current preamble and an empty cache for each workload.
CPU and RSS estimates sample child processes every twenty milliseconds."
  (if (not (latex-to-svg-backend-available-p)) '(:skipped no-svg)
    (let* ((latex-to-svg-backend-latex-program "dvilualatex")
           (setup (latex-to-svg-backend-benchmark-prepare-fonts)) rows)
      (dotimes (_ rounds)
        (dolist (work latex-to-svg-backend-benchmark-warm-workloads)
          (unless (and (zerop target) (memq work '(control ready)))
            (let ((row (latex-to-svg-backend-benchmark--sample work jobs target)))
              (message "LuaTeX sample %S" row)
              (push row rows)))))
      (list :font-setup-ms setup :samples (nreverse rows)))))

(provide 'latex-to-svg-backend-benchmark)

;;; latex-to-svg-backend-benchmark.el ends here
