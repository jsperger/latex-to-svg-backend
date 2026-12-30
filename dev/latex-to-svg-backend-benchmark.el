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
         (latex-to-svg-backend-render-on-non-graphic t)
         (latex-to-svg-backend-metadata-prefix nil)
         (latex-to-svg-backend--pending (make-hash-table :test 'equal))
         (latex-to-svg-backend--queue nil)
         (latex-to-svg-backend--running nil)
         (latex-to-svg-backend--format-checked (make-hash-table :test 'equal))
         (latex-to-svg-backend--format-blocklist (make-hash-table :test 'equal))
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
                    (if (string-empty-p latex-to-svg-backend-appended-preamble)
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

(defun latex-to-svg-backend-benchmark--template (inputs token body)
  (concat "\\def\\latextosvgbackendwait{\\directlua{io.write(string.char(10), \""
          token "\", string.char(10)) io.stdout:flush() if io.read(\"l\") == nil then os.exit(1) end}\\input{"
          body "}}\n" (plist-get inputs :preamble) "\n"
          (unless (string-empty-p (plist-get inputs :macros))
            (concat (plist-get inputs :macros) "\n"))
          "\\begin{document}\n\\latextosvgbackendwait\n"))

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
          (latex-to-svg-backend-benchmark--write main (latex-to-svg-backend-benchmark--template (latex-to-svg-backend--latex-inputs) token body))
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
            (latex-to-svg-backend-benchmark--write body (concat "$x$\n" (plist-get chain :suffix) "\\end{document}\n"))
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

(provide 'latex-to-svg-backend-benchmark)

;;; latex-to-svg-backend-benchmark.el ends here
