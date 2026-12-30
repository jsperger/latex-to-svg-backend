;;; latex-to-svg-backend-warm.el --- Single-use LuaTeX workers -*- lexical-binding: t -*-

;; This file is part of latex-to-svg-backend, distributed under GPLv3 or later.

;;; Commentary:

;; A worker owns its scratch files until the normal process chain adopts
;; them.  The filter and sentinel stay installed throughout that handoff.

;;; Code:

(require 'latex-to-svg-backend-core)

(defvar latex-to-svg-backend--warm-workers nil)
(defvar latex-to-svg-backend--warm-now-function #'float-time)
(defvar latex-to-svg-backend--warm-event-function nil
  "Function called with event, opaque worker identity and reason.")
(defvar latex-to-svg-backend-warm-worker-startup-timeout 30)

(cl-defstruct (latex-to-svg-backend--warm-worker
               (:constructor latex-to-svg-backend--warm-make)
               (:conc-name latex-to-svg-backend--ww-))
  pool (owner (make-symbol "warm")) (state 'warming) handler
  process dir buffer main body token (scan 1) start deadline expires
  startup timer claim key cold deliver sentinel pending-exit reason)

(defun latex-to-svg-backend--warm-event (worker event &optional reason)
  (when latex-to-svg-backend--warm-event-function
    (funcall latex-to-svg-backend--warm-event-function event (latex-to-svg-backend--ww-owner worker) reason)))

(defun latex-to-svg-backend--warm-retire (worker reason)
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
  (when (memq (process-status process) '(exit signal))
    (let ((w (process-get process 'latex-to-svg-backend-worker)))
      (pcase (latex-to-svg-backend--ww-state w)
        ('retired nil)
        ('sending (setf (latex-to-svg-backend--ww-pending-exit w) event))
        ('running (funcall (latex-to-svg-backend--ww-sentinel w) process event))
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

(provide 'latex-to-svg-backend-warm)
;;; latex-to-svg-backend-warm.el ends here
