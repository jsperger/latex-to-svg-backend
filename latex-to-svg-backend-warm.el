;;; latex-to-svg-backend-warm.el --- Single-use LuaTeX workers -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of latex-to-svg-backend.

;;; Commentary:

;; A worker owns its scratch files until the normal process chain adopts
;; them.  The filter and sentinel stay installed throughout that handoff.

;;; Code:

(require 'latex-to-svg-backend-core)

(defvar latex-to-svg-backend--warm-workers nil)
(defvar latex-to-svg-backend--warm-now-function #'float-time)
(defvar latex-to-svg-backend--warm-event-function nil
  "Function called with event, opaque worker identity and reason.")
(defvar latex-to-svg-backend-warm-worker-startup-timeout)
(defvar latex-to-svg-backend-warm-worker-claim-timeout)
(defvar latex-to-svg-backend-warm-worker-ttl)
(defvar latex-to-svg-backend-warm-workers)
(defvar latex-to-svg-backend-warm-workers-max)

(cl-defstruct (latex-to-svg-backend--warm-worker
               (:constructor latex-to-svg-backend--warm-make)
               (:conc-name latex-to-svg-backend--ww-))
  pool (owner (make-symbol "warm")) (state 'warming) handler
  process dir buffer main body token (scan 1) start deadline expires
  startup timer claim key cold deliver text sentinel pending-exit reason overdue)

(defun latex-to-svg-backend--warm-event (worker event &optional reason)
  (when latex-to-svg-backend--warm-event-function
    (funcall latex-to-svg-backend--warm-event-function event (latex-to-svg-backend--ww-owner worker) reason)))

(defun latex-to-svg-backend--warm-retire (worker reason)
  "Retire WORKER once for REASON, before any synchronous sentinel runs.
Slot ownership is handled by the caller."
  (unless (eq (latex-to-svg-backend--ww-state worker) 'retired)
    (setf (latex-to-svg-backend--ww-reason worker) reason (latex-to-svg-backend--ww-state worker) 'retired)
    (setq latex-to-svg-backend--warm-workers (delq worker latex-to-svg-backend--warm-workers))
    (dolist (timer (list (latex-to-svg-backend--ww-startup worker) (latex-to-svg-backend--ww-timer worker)))
      (when timer (cancel-timer timer)))
    (let ((proc (latex-to-svg-backend--ww-process worker)))
      (when (and proc (process-live-p proc)) (delete-process proc)))
    (when (buffer-live-p (latex-to-svg-backend--ww-buffer worker)) (kill-buffer (latex-to-svg-backend--ww-buffer worker)))
    (when (latex-to-svg-backend--ww-dir worker) (ignore-errors (delete-directory (latex-to-svg-backend--ww-dir worker) t)))
    (latex-to-svg-backend--warm-event worker 'retire reason)))

(defun latex-to-svg-backend--warm-shutdown ()
  (dolist (worker (copy-sequence latex-to-svg-backend--warm-workers))
    (latex-to-svg-backend--warm-retire worker 'shutdown)))

(add-hook 'kill-emacs-hook #'latex-to-svg-backend--warm-shutdown)

(defun latex-to-svg-backend--warm-notify (worker event)
  (funcall (latex-to-svg-backend--ww-handler worker) worker event))

(defun latex-to-svg-backend--warm-filter (process chunk)
  "Append CHUNK from PROCESS and recognize the first complete marker."
  (let* ((w (process-get process 'latex-to-svg-backend-worker))
         (buffer (latex-to-svg-backend--ww-buffer w)) found)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((inhibit-read-only t))
          (goto-char (point-max))
          (insert chunk)
          (when (latex-to-svg-backend--ww-scan w)
            (let ((needle (concat "\n" (latex-to-svg-backend--ww-token w) "\n")))
              (goto-char (latex-to-svg-backend--ww-scan w))
              (setq found (search-forward needle nil t))
              (setf (latex-to-svg-backend--ww-scan w)
                    (unless found (max 1 (- (point-max) (length needle)))))))))
      (when found
        (cancel-timer (latex-to-svg-backend--ww-startup w))
        (setf (latex-to-svg-backend--ww-startup w) nil)
        (latex-to-svg-backend--warm-notify w 'ready)))))

(defun latex-to-svg-backend--warm-sentinel (process event)
  "Route a terminal EVENT from PROCESS according to delivery state."
  (when (memq (process-status process) '(exit signal))
    (let ((w (process-get process 'latex-to-svg-backend-worker)))
      (pcase (latex-to-svg-backend--ww-state w)
        ('retired nil)
        ('sending (setf (latex-to-svg-backend--ww-pending-exit w) event))
        ('running
         ;; The adopted chain owns the buffer and directory from here.
         (setf (latex-to-svg-backend--ww-state w) 'retired)
         (setq latex-to-svg-backend--warm-workers (delq w latex-to-svg-backend--warm-workers))
         (latex-to-svg-backend--warm-event w 'retire (if (latex-to-svg-backend--warm-owned-p w) 'finished 'cancelled))
         (funcall (latex-to-svg-backend--ww-sentinel w) process event))
        (_ (latex-to-svg-backend--warm-notify w 'exit))))))

(defun latex-to-svg-backend--warm-write (file text)
  (let ((coding-system-for-write 'utf-8-unix))
    (with-temp-file file (insert text))))

(defun latex-to-svg-backend--warm-send (w text sentinel)
  (let ((proc (latex-to-svg-backend--ww-process w)))
    (process-put proc 'latex-to-svg-backend-release nil)
    (setf (latex-to-svg-backend--ww-state w) 'sending)
    (latex-to-svg-backend--warm-write (expand-file-name (latex-to-svg-backend--ww-body w) (latex-to-svg-backend--ww-dir w)) text)
    (setf (latex-to-svg-backend--ww-sentinel w) sentinel)
    (unless (process-live-p proc) (error "Worker exited before delivery"))
    (process-send-string proc "go\n")))

(defun latex-to-svg-backend--warm-template (inputs token body)
  (concat "\\def\\latextosvgbackendwait{\\directlua{io.write(string.char(10), \""
          token "\", string.char(10)) io.stdout:flush() if io.read(\"l\") == nil then os.exit(1) end}\\input{"
          body "}}\n" (plist-get inputs :preamble) "\n"
          (unless (string-empty-p (plist-get inputs :macros))
            (concat (plist-get inputs :macros) "\n"))
          "\\begin{document}\n\\latextosvgbackendwait\n"))

(defun latex-to-svg-backend--warm-start (w context)
  "Start W in its own directory using the launch data in CONTEXT."
  (push w latex-to-svg-backend--warm-workers)
  (condition-case nil
      (let* ((id (format "%08x%08x" (random (expt 2 32)) (random (expt 2 32))))
             (default-directory (file-name-as-directory
                                 (setf (latex-to-svg-backend--ww-dir w) (latex-to-svg-backend--scratch-dir))))
             (process-environment (append (plist-get context :environment)
                                          process-environment))
             (main (concat "./l2s-worker-" id ".tex"))
             (command (append (plist-get context :command)
                              (list "-interaction=nonstopmode" "-halt-on-error"
                                    "-file-line-error" "-jobname=equation" main))))
        (setf (latex-to-svg-backend--ww-main w) main (latex-to-svg-backend--ww-body w) (concat "./l2s-body-" id ".tex")
              (latex-to-svg-backend--ww-token w) (concat "L2S-READY-" id)
              (latex-to-svg-backend--ww-buffer w) (generate-new-buffer " *lua-worker*"))
        (latex-to-svg-backend--warm-write main (latex-to-svg-backend--warm-template (plist-get context :inputs)
                                                                                    (latex-to-svg-backend--ww-token w) (latex-to-svg-backend--ww-body w)))
        (latex-to-svg-backend--append-process-log (latex-to-svg-backend--ww-buffer w) (format "[latex] %S" command))
        (setf (latex-to-svg-backend--ww-start w) (funcall latex-to-svg-backend--warm-now-function)
              (latex-to-svg-backend--ww-deadline w) (+ (latex-to-svg-backend--ww-start w) latex-to-svg-backend-warm-worker-startup-timeout)
              (latex-to-svg-backend--ww-process w)
              (make-process :name "latex-to-svg-backend-warm" :buffer (latex-to-svg-backend--ww-buffer w)
                            :command command :connection-type 'pipe :noquery t
                            :coding 'utf-8-unix :filter #'latex-to-svg-backend--warm-filter
                            :sentinel #'latex-to-svg-backend--warm-sentinel))
        (process-put (latex-to-svg-backend--ww-process w) 'latex-to-svg-backend-worker w)
        (setf (latex-to-svg-backend--ww-startup w)
              (run-at-time latex-to-svg-backend-warm-worker-startup-timeout nil
                           (lambda ()
                             (when (and (latex-to-svg-backend--ww-scan w)
                                        (memq (latex-to-svg-backend--ww-state w) '(warming claimed)))
                               (latex-to-svg-backend--warm-notify w 'timeout)))))
        (latex-to-svg-backend--warm-event w 'start))
    (error (latex-to-svg-backend--warm-notify w 'spawn))))

;;;; A pool object is also its generation.  Removing it from the list
;;;; invalidates speculative callbacks without cancelling foreground jobs.

(cl-defstruct (latex-to-svg-backend--warm-pool (:constructor latex-to-svg-backend--warm-new-pool) (:conc-name latex-to-svg-backend--pool-))
  ;; WANT is nil or the number of starts left in this fill.  STARTS
  ;; counts consecutive failed fills, independently of delivery errors.
  snapshot recent keys proven want warm-time cold-time retry disabled
  (starts 0) (sends 0))

(defvar latex-to-svg-backend--warm-pools nil)
(defvar latex-to-svg-backend--warm-sequence 0)
(defvar latex-to-svg-backend--warm-refill-timer nil)

(defun latex-to-svg-backend--warm-enabled-p ()
  (and (> latex-to-svg-backend-warm-workers 0) (> latex-to-svg-backend-warm-workers-max 0)))

(defun latex-to-svg-backend--warm-pool-for (snapshot)
  "Register a distinct request using SNAPSHOT and return its pool.
The list is most recent first.  Background work never changes this order."
  (let ((pool (or (cl-find snapshot latex-to-svg-backend--warm-pools :key #'latex-to-svg-backend--pool-snapshot :test #'equal)
                  (latex-to-svg-backend--warm-new-pool :snapshot snapshot))))
    (setq latex-to-svg-backend--warm-pools (cons pool (delq pool latex-to-svg-backend--warm-pools)))
    (setf (latex-to-svg-backend--pool-recent pool) (cl-incf latex-to-svg-backend--warm-sequence))
    pool))

(defun latex-to-svg-backend--warm-call (pool fn)
  "Call FN with the launch and cache settings captured by POOL."
  (let* ((snapshot (latex-to-svg-backend--pool-snapshot pool))
         (exec-path (plist-get snapshot :exec-path))
         (process-environment (plist-get snapshot :env))
         (latex-to-svg-backend-cache-directory (plist-get snapshot :root)))
    (funcall fn)))

(defun latex-to-svg-backend--warm-fresh-p (pool)
  (let ((snapshot (latex-to-svg-backend--pool-snapshot pool)))
    (condition-case nil
        (latex-to-svg-backend--warm-call pool (lambda () (funcall (plist-get snapshot :fresh) snapshot)))
      (file-error nil))))

(defun latex-to-svg-backend--warm-live-p (pool)
  (and (memq pool latex-to-svg-backend--warm-pools) (latex-to-svg-backend--warm-enabled-p)
       (not (or (latex-to-svg-backend--pool-disabled pool) (latex-to-svg-backend--pool-retry pool)))))

(defun latex-to-svg-backend--warm-limit (pool)
  "Return the maximum age in seconds for a warming claim in POOL."
  (min latex-to-svg-backend-warm-worker-startup-timeout
       (max latex-to-svg-backend-warm-worker-claim-timeout
            (* 2 (or (latex-to-svg-backend--pool-warm-time pool) (latex-to-svg-backend--pool-cold-time pool) 0)))))

(defun latex-to-svg-backend--warm-waiting (&optional pool)
  "Return undelivered workers, newest first, optionally limited to POOL.
Claims count against the cap until delivery begins."
  (seq-filter (lambda (w)
                (and (or (null pool) (eq pool (latex-to-svg-backend--ww-pool w)))
                     (memq (latex-to-svg-backend--ww-state w) '(ready warming claimed))))
              latex-to-svg-backend--warm-workers))

(defun latex-to-svg-backend--warm-discard (w reason)
  (latex-to-svg-backend--warm-retire w reason)
  (latex-to-svg-backend--release-worker-slot (latex-to-svg-backend--ww-owner w)))

(defun latex-to-svg-backend--warm-unclaimed-p (w)
  (memq (latex-to-svg-backend--ww-state w) '(ready warming)))

(defun latex-to-svg-backend--warm-preempt ()
  (when-let* ((w (seq-find (lambda (w) (eq 'warming (latex-to-svg-backend--ww-state w))) latex-to-svg-backend--warm-workers)))
    (latex-to-svg-backend--warm-discard w 'preempted)
    t))

(defun latex-to-svg-backend--warm-oldest (workers state)
  (let (old)
    (dolist (w workers old)
      (when (and (eq state (latex-to-svg-backend--ww-state w))
                 (or (null old)
                     (<= (latex-to-svg-backend--pool-recent (latex-to-svg-backend--ww-pool w)) (latex-to-svg-backend--pool-recent (latex-to-svg-backend--ww-pool old)))))
        (setq old w)))))

(defun latex-to-svg-backend--warm-trim (pool limit)
  (let ((workers (latex-to-svg-backend--warm-waiting pool)) victim)
    (while (and (> (length workers) limit)
                (setq victim (or (latex-to-svg-backend--warm-oldest workers 'ready)
                                 (latex-to-svg-backend--warm-oldest workers 'warming))))
      (setq workers (delq victim workers))
      (latex-to-svg-backend--warm-discard victim 'trimmed))))

(defun latex-to-svg-backend--warm-reset (&optional preamble)
  "Invalidate pools for PREAMBLE, or every pool if nil.
Keep foreground claims alive with their existing deadlines.  They
can still finish, but cannot restore their former pools."
  (when latex-to-svg-backend--warm-refill-timer
    (cancel-timer latex-to-svg-backend--warm-refill-timer)
    (setq latex-to-svg-backend--warm-refill-timer nil))
  (let ((removed (seq-filter
                  (lambda (pool)
                    (or (null preamble)
                        (equal preamble (plist-get (plist-get (latex-to-svg-backend--pool-snapshot pool) :inputs)
                                                   :preamble))))
                  latex-to-svg-backend--warm-pools)))
    (dolist (pool removed)
      (setq latex-to-svg-backend--warm-pools (delq pool latex-to-svg-backend--warm-pools))
      (when (latex-to-svg-backend--pool-retry pool) (cancel-timer (latex-to-svg-backend--pool-retry pool))))
    (dolist (w (latex-to-svg-backend--warm-waiting))
      (when (and (memq (latex-to-svg-backend--ww-pool w) removed) (latex-to-svg-backend--warm-unclaimed-p w))
        (latex-to-svg-backend--warm-discard w 'reset))))
  (latex-to-svg-backend--fill-slots))

(defun latex-to-svg-backend--warm-reconcile ()
  (when latex-to-svg-backend--warm-pools
    (dolist (pool (copy-sequence latex-to-svg-backend--warm-pools))
      (unless (latex-to-svg-backend--warm-enabled-p)
        (when (latex-to-svg-backend--pool-retry pool) (cancel-timer (latex-to-svg-backend--pool-retry pool)))
        (setf (latex-to-svg-backend--pool-retry pool) nil (latex-to-svg-backend--pool-want pool) nil))
      (let ((fresh (and (latex-to-svg-backend--warm-enabled-p) (latex-to-svg-backend--warm-fresh-p pool))))
        (dolist (w (latex-to-svg-backend--warm-waiting pool))
          (when (latex-to-svg-backend--warm-unclaimed-p w)
            (cond ((not fresh) (latex-to-svg-backend--warm-discard w 'stale))
                  ((and (latex-to-svg-backend--ww-expires w) (>= (funcall latex-to-svg-backend--warm-now-function) (latex-to-svg-backend--ww-expires w)))
                   (latex-to-svg-backend--warm-discard w 'expired))))))
      (latex-to-svg-backend--warm-trim pool latex-to-svg-backend-warm-workers)
      (setf (latex-to-svg-backend--pool-keys pool) (seq-filter (lambda (k) (gethash k latex-to-svg-backend--pending))
                                                               (latex-to-svg-backend--pool-keys pool)))
      (unless (or (latex-to-svg-backend--pool-keys pool) (latex-to-svg-backend--pool-want pool)
                  ;; A send can reenter cancellation before it returns.
                  (cl-find pool latex-to-svg-backend--warm-workers :key #'latex-to-svg-backend--ww-pool)
                  (latex-to-svg-backend--pool-retry pool) (latex-to-svg-backend--pool-disabled pool) (> (latex-to-svg-backend--pool-sends pool) 0))
        (setq latex-to-svg-backend--warm-pools (delq pool latex-to-svg-backend--warm-pools))))
    (latex-to-svg-backend--warm-trim nil latex-to-svg-backend-warm-workers-max)))

(defun latex-to-svg-backend--warm-choose (pool free)
  "Choose a worker in POOL for the head request.
FREE permits a ready worker.  Otherwise only an existing slot can
be transferred.  Return a pair of worker and prior slot owner, or nil."
  (when (latex-to-svg-backend--warm-live-p pool)
    (latex-to-svg-backend--warm-reconcile)
    (let ((now (funcall latex-to-svg-backend--warm-now-function)) ready warming)
      (dolist (w (latex-to-svg-backend--warm-waiting pool))
        (pcase (latex-to-svg-backend--ww-state w)
          ('ready (setq ready w))
          ('warming
           ;; A slow cold fallback can raise the estimate.  Once overdue,
           ;; this worker stays ineligible until its marker arrives.
           (unless (latex-to-svg-backend--ww-overdue w)
             (if (< now (min (latex-to-svg-backend--ww-deadline w) (+ (latex-to-svg-backend--ww-start w) (latex-to-svg-backend--warm-limit pool))))
                 (setq warming w)
               (setf (latex-to-svg-backend--ww-overdue w) t))))))
      (cond ((and free ready) (cons ready nil))
            (warming (cons warming (latex-to-svg-backend--ww-owner warming)))))))

(defun latex-to-svg-backend--warm-dispatch (context &optional claim)
  (when context
    (list :choose (lambda (free) (latex-to-svg-backend--warm-choose context free)) :claim claim)))

;;;; Claims and handoff

(defun latex-to-svg-backend--warm-owned-p (w)
  (and (latex-to-svg-backend--ww-key w) (eq (latex-to-svg-backend--ww-process w) (gethash (latex-to-svg-backend--ww-key w) latex-to-svg-backend--processes))))

(defun latex-to-svg-backend--warm-unclaim (w)
  (when (latex-to-svg-backend--ww-timer w) (cancel-timer (latex-to-svg-backend--ww-timer w)))
  (setf (latex-to-svg-backend--ww-timer w) nil (latex-to-svg-backend--ww-claim w) nil
        (latex-to-svg-backend--ww-key w) nil (latex-to-svg-backend--ww-cold w) nil (latex-to-svg-backend--ww-deliver w) nil))

(defun latex-to-svg-backend--warm-return (w)
  "Return W to its pool after the last waiter cancels before delivery."
  ;; Core has already unregistered the process.
  (let ((pool (latex-to-svg-backend--ww-pool w)))
    (process-put (latex-to-svg-backend--ww-process w) 'latex-to-svg-backend-release nil)
    (latex-to-svg-backend--transfer-slot (latex-to-svg-backend--ww-key w) (latex-to-svg-backend--ww-owner w))
    (latex-to-svg-backend--warm-unclaim w)
    (if (and (latex-to-svg-backend--warm-live-p pool) (latex-to-svg-backend--warm-fresh-p pool)
             (<= (length (latex-to-svg-backend--warm-waiting pool)) latex-to-svg-backend-warm-workers)
             (<= (length (latex-to-svg-backend--warm-waiting)) latex-to-svg-backend-warm-workers-max))
        (progn (setf (latex-to-svg-backend--ww-state w) 'warming)
               (latex-to-svg-backend--warm-event w 'return))
      (latex-to-svg-backend--warm-discard w 'cancelled))))

(defun latex-to-svg-backend--warm-retry (pool failures failed)
  (setf (latex-to-svg-backend--pool-want pool) nil)
  (if (>= failures 3)
      (setf (latex-to-svg-backend--pool-disabled pool) t)
    (let (timer)
      (setq timer
            (run-at-time
             (if (= failures 1) 5 30) nil
             (lambda ()
               (when (and (memq pool latex-to-svg-backend--warm-pools) (eq timer (latex-to-svg-backend--pool-retry pool)))
                 (setf (latex-to-svg-backend--pool-retry pool) nil)
                 (latex-to-svg-backend--warm-event failed 'retry failures)
                 (latex-to-svg-backend--warm-want pool)))))
      (setf (latex-to-svg-backend--pool-retry pool) timer)))
  (dolist (other (latex-to-svg-backend--warm-waiting pool))
    (when (and (not (eq failed other)) (latex-to-svg-backend--warm-unclaimed-p other))
      (latex-to-svg-backend--warm-discard other 'backoff))))

(defun latex-to-svg-backend--warm-fallback (key start reason)
  (when latex-to-svg-backend--warm-event-function (funcall latex-to-svg-backend--warm-event-function 'cold nil reason))
  (latex-to-svg-backend--start-compile key start 'latex))

(defun latex-to-svg-backend--warm-fail (w reason)
  "Retire W for REASON and restart a live claim in its equation slot."
  (let* ((pool (latex-to-svg-backend--ww-pool w))
         (owned (latex-to-svg-backend--warm-owned-p w))
         (key (latex-to-svg-backend--ww-key w)) (cold (latex-to-svg-backend--ww-cold w))
         (state (latex-to-svg-backend--ww-state w)))
    (when owned (remhash key latex-to-svg-backend--processes))
    ;; A program that prints the marker and exits must not restart
    ;; without fresh demand.
    (when (eq state 'ready) (setf (latex-to-svg-backend--pool-want pool) nil))
    (unless (or (eq state 'ready) (eq reason 'stale)
                (and key (not owned)) (not (latex-to-svg-backend--warm-live-p pool)))
      (latex-to-svg-backend--warm-retry pool
               (cond
                ((eq state 'sending) (cl-incf (latex-to-svg-backend--pool-sends pool)))
                ((and (eq reason 'exit) (latex-to-svg-backend--ww-scan w)
                      (eq (process-status (latex-to-svg-backend--ww-process w)) 'exit)
                      (not (zerop (process-exit-status (latex-to-svg-backend--ww-process w))))
                      (ignore-errors (funcall (plist-get (latex-to-svg-backend--pool-snapshot pool) :fault) w)))
                 3)
                (t (cl-incf (latex-to-svg-backend--pool-starts pool))))
               w))
    (latex-to-svg-backend--warm-discard w reason)
    (if owned (latex-to-svg-backend--warm-fallback key cold reason) (latex-to-svg-backend--fill-slots))))

(defun latex-to-svg-backend--warm-overdue (w)
  "Stop waiting for W and start the cold compile in the same slot."
  (when (and (eq (latex-to-svg-backend--ww-state w) 'claimed) (latex-to-svg-backend--warm-owned-p w))
    (let ((key (latex-to-svg-backend--ww-key w)) (cold (latex-to-svg-backend--ww-cold w)))
      (remhash key latex-to-svg-backend--processes)
      (process-put (latex-to-svg-backend--ww-process w) 'latex-to-svg-backend-release nil)
      (latex-to-svg-backend--warm-unclaim w)
      (if (and (latex-to-svg-backend--warm-live-p (latex-to-svg-backend--ww-pool w)) (latex-to-svg-backend--free-slot-p) (not latex-to-svg-backend--queue))
          (progn
            (setf (latex-to-svg-backend--ww-state w) 'warming (latex-to-svg-backend--ww-overdue w) t)
            (push (latex-to-svg-backend--ww-owner w) latex-to-svg-backend--running))
        (latex-to-svg-backend--warm-retire w 'overdue))
      (latex-to-svg-backend--warm-fallback key cold 'overdue))))

(defun latex-to-svg-backend--warm-begin (w)
  (when (latex-to-svg-backend--ww-timer w) (cancel-timer (latex-to-svg-backend--ww-timer w)))
  (setf (latex-to-svg-backend--ww-timer w) nil)
  (if (not (latex-to-svg-backend--warm-fresh-p (latex-to-svg-backend--ww-pool w)))
      (latex-to-svg-backend--warm-fail w 'stale)
    (condition-case err
        (funcall (latex-to-svg-backend--ww-deliver w) w)
      (error
       (if (eq (latex-to-svg-backend--ww-state w) 'claimed) (latex-to-svg-backend--warm-fail w 'prepare)
         (signal (car err) (cdr err)))))))

(defun latex-to-svg-backend--warm-claim (w key cold begin)
  "Transfer W to KEY and call BEGIN with W once ready.
COLD starts the original request if handoff fails.  A claim token
keeps old deadlines from acting on the next use of the same process."
  (let ((ready (eq (latex-to-svg-backend--ww-state w) 'ready))
        (proc (latex-to-svg-backend--ww-process w))
        (claim (make-symbol "claim")))
    (setf (latex-to-svg-backend--ww-state w) 'claimed (latex-to-svg-backend--ww-key w) key (latex-to-svg-backend--ww-cold w) cold
          (latex-to-svg-backend--ww-deliver w) begin (latex-to-svg-backend--ww-claim w) claim)
    (puthash key proc latex-to-svg-backend--processes)
    (process-put proc 'latex-to-svg-backend-release (lambda () (latex-to-svg-backend--warm-return w)))
    (when (latex-to-svg-backend--ww-timer w) (cancel-timer (latex-to-svg-backend--ww-timer w)))
    (latex-to-svg-backend--warm-event w 'claim (if ready 'ready 'warming))
    (cond
     ((not (process-live-p proc)) (latex-to-svg-backend--warm-fail w 'exit))
     (ready (latex-to-svg-backend--warm-begin w))
     (t
      (let ((deadline (min (latex-to-svg-backend--ww-deadline w)
                           (+ (latex-to-svg-backend--ww-start w) (latex-to-svg-backend--warm-limit (latex-to-svg-backend--ww-pool w))))))
        (setf (latex-to-svg-backend--ww-timer w)
              (run-at-time (max 0 (- deadline (funcall latex-to-svg-backend--warm-now-function))) nil
                           (lambda ()
                             (when (eq claim (latex-to-svg-backend--ww-claim w))
                               (latex-to-svg-backend--warm-overdue w))))))))))

(defun latex-to-svg-backend--warm-deliver (w sentinel)
  "Send the body to W and delegate completion to SENTINEL."
  ;; The sentinel can run synchronously during a send.  Commit the
  ;; handoff only once the write has returned successfully.
  (let ((pool (latex-to-svg-backend--ww-pool w)))
    (if (not (condition-case nil
                 (progn (latex-to-svg-backend--warm-send w (latex-to-svg-backend--ww-text w) sentinel) t)
               (error nil)))
        (if (latex-to-svg-backend--warm-owned-p w)
            (latex-to-svg-backend--warm-fail w 'handoff)
          ;; Cancellation killed the pipe during delivery.  The equation
          ;; already gave up its slot.  Refill without replay or backoff.
          (latex-to-svg-backend--warm-retire w 'cancelled)
          (latex-to-svg-backend--warm-want pool))
      (setf (latex-to-svg-backend--ww-state w) 'running)
      (when (latex-to-svg-backend--warm-live-p pool) (setf (latex-to-svg-backend--pool-sends pool) 0))
      (latex-to-svg-backend--warm-event w 'delivery)
      (latex-to-svg-backend--warm-want pool)
      (when (latex-to-svg-backend--ww-pending-exit w)
        (latex-to-svg-backend--warm-sentinel (latex-to-svg-backend--ww-process w) (latex-to-svg-backend--ww-pending-exit w))))))

(defun latex-to-svg-backend--warm-handle (w event)
  (let ((pool (latex-to-svg-backend--ww-pool w)))
    (if (eq event 'ready)
        (let ((now (funcall latex-to-svg-backend--warm-now-function)))
          (when (latex-to-svg-backend--warm-live-p pool)
            (setf (latex-to-svg-backend--pool-warm-time pool) (- now (latex-to-svg-backend--ww-start w)))
            ;; A single marker is only partial success if another start
            ;; is due or another worker has yet to report readiness.
            (unless (or (latex-to-svg-backend--pool-want pool)
                        (seq-some #'latex-to-svg-backend--ww-scan (latex-to-svg-backend--warm-waiting pool)))
              (setf (latex-to-svg-backend--pool-starts pool) 0)))
          (latex-to-svg-backend--warm-event w 'ready)
          (if (eq (latex-to-svg-backend--ww-state w) 'claimed)
              (latex-to-svg-backend--warm-begin w)
            (setf (latex-to-svg-backend--ww-state w) 'ready
                  (latex-to-svg-backend--ww-expires w) (+ now latex-to-svg-backend-warm-worker-ttl)
                  (latex-to-svg-backend--ww-timer w) (run-at-time latex-to-svg-backend-warm-worker-ttl nil
                                                                  (lambda ()
                                                                    (when (eq (latex-to-svg-backend--ww-state w) 'ready)
                                                                      (latex-to-svg-backend--warm-discard w 'expired)
                                                                      (latex-to-svg-backend--fill-slots)))))
            (latex-to-svg-backend--release-worker-slot (latex-to-svg-backend--ww-owner w))))
      (latex-to-svg-backend--warm-fail w event))))
(defun latex-to-svg-backend--warm-room-p (pool)
  (or (< (length (latex-to-svg-backend--warm-waiting)) latex-to-svg-backend-warm-workers-max)
      (when-let* ((victim (latex-to-svg-backend--warm-oldest (latex-to-svg-backend--warm-waiting) 'ready))
                  ((< (latex-to-svg-backend--pool-recent (latex-to-svg-backend--ww-pool victim)) (latex-to-svg-backend--pool-recent pool))))
        (latex-to-svg-backend--warm-discard victim 'evicted)
        t)))

(defun latex-to-svg-backend--warm-shortfall (pool)
  "Return how many more workers POOL can use, or nil if full."
  (let ((missing (- (min latex-to-svg-backend-warm-workers latex-to-svg-backend-warm-workers-max)
                    (length (latex-to-svg-backend--warm-waiting pool)))))
    (when (> missing 0) missing)))

(defun latex-to-svg-backend--warm-refill ()
  "Spend pending starts while the queue is empty and slots are free.
Only new demand or a retry can replenish a pool's remaining starts."
  (latex-to-svg-backend--warm-reconcile)
  (dolist (pool latex-to-svg-backend--warm-pools)
    (while (and (latex-to-svg-backend--pool-want pool) (not latex-to-svg-backend--queue) (latex-to-svg-backend--free-slot-p))
      (if (not (and (latex-to-svg-backend--warm-live-p pool) (latex-to-svg-backend--warm-fresh-p pool)
                    (latex-to-svg-backend--warm-shortfall pool)
                    (latex-to-svg-backend--warm-room-p pool)))
          (setf (latex-to-svg-backend--pool-want pool) nil)
        (let ((w (latex-to-svg-backend--warm-make :pool pool :handler #'latex-to-svg-backend--warm-handle))
              (left (1- (latex-to-svg-backend--pool-want pool))))
          ;; Spend before launch.  Even a synchronous failure, preemption
          ;; or expiration must not return this start to the pool.
          (setf (latex-to-svg-backend--pool-want pool) (when (> left 0) left))
          (push (latex-to-svg-backend--ww-owner w) latex-to-svg-backend--running)
          (latex-to-svg-backend--warm-call pool (lambda () (latex-to-svg-backend--warm-start w (latex-to-svg-backend--pool-snapshot pool)))))))))

(defun latex-to-svg-backend--warm-defer ()
  (when (and (not latex-to-svg-backend--warm-refill-timer) (seq-some #'latex-to-svg-backend--pool-want latex-to-svg-backend--warm-pools))
    (let (timer)
      (setq timer (run-at-time 0 nil
                               (lambda ()
                                 (when (eq timer latex-to-svg-backend--warm-refill-timer)
                                   (setq latex-to-svg-backend--warm-refill-timer nil)
                                   (latex-to-svg-backend--warm-refill))))
            latex-to-svg-backend--warm-refill-timer timer))))

(defun latex-to-svg-backend--warm-want (pool)
  "Allow one start per missing worker in POOL, coalescing requests."
  (when (and (latex-to-svg-backend--pool-proven pool) (latex-to-svg-backend--warm-live-p pool))
    (setf (latex-to-svg-backend--pool-want pool) (latex-to-svg-backend--warm-shortfall pool))
    (latex-to-svg-backend--fill-slots)))

(defun latex-to-svg-backend--warm-prove (pool)
  (when (and (latex-to-svg-backend--warm-live-p pool) (not (latex-to-svg-backend--pool-proven pool)))
    (setf (latex-to-svg-backend--pool-proven pool) t)
    (latex-to-svg-backend--warm-want pool)))

(setq latex-to-svg-backend--preempt-function #'latex-to-svg-backend--warm-preempt
      latex-to-svg-backend--reconcile-function #'latex-to-svg-backend--warm-reconcile
      latex-to-svg-backend--refill-function #'latex-to-svg-backend--warm-defer)

(provide 'latex-to-svg-backend-warm)
;;; latex-to-svg-backend-warm.el ends here
