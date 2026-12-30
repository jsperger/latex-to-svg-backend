;;; latex-to-svg-backend-warm-integration.el --- Real LuaTeX tests -*- lexical-binding: t -*-

(require 'ert)
(require 'latex-to-svg-backend-benchmark)

(defconst latex-to-svg-backend-tests--plex
  "\\usepackage{unicode-math}\n\\setmainfont{IBM Plex Sans}\n\\setmathfont{IBM Plex Math}")

(defun latex-to-svg-backend-tests--have-plex ()
  (and (executable-find "fc-match")
       (seq-every-p
        (lambda (name)
          (member name (process-lines "fc-match" "-f" "%{family}\n" name)))
        '("IBM Plex Sans" "IBM Plex Math"))))

(defun latex-to-svg-backend-tests--require-tools ()
  (let ((ok (and (executable-find "dvilualatex") (executable-find "dvisvgm"))))
    (if (getenv "CI") (should ok) (unless ok (ert-skip "Missing TeX tools")))))

(ert-deftest warm-probe-font-setup ()
  (latex-to-svg-backend-tests--require-tools)
  (let ((latex-to-svg-backend-benchmark--prepared nil)
        (latex-to-svg-backend-benchmark--setup-timeout 0)
        (before (process-list)))
    (should-error (latex-to-svg-backend-benchmark-warm-probe) :type 'latex-to-svg-backend-benchmark-timeout)
    (should-not latex-to-svg-backend-benchmark--prepared)
    (should (equal (process-list) before)))
  (should (numberp (latex-to-svg-backend-benchmark-prepare-fonts))))

(defun latex-to-svg-backend-tests--probe (packages)
  (latex-to-svg-backend-tests--require-tools)
  (let* ((latex-to-svg-backend-preamble-packages packages)
         (result (latex-to-svg-backend-benchmark-warm-probe)))
    (message "probe %s %S" packages result)
    (dolist (key '(:font-setup-ms :ready-ms :tex-ms :svg-ms))
      (should (> (plist-get result key) 0)))
    (should (< (plist-get result :ready-ms) 30000))
    (should (> (plist-get result :rss-kib) 0))))

(ert-deftest warm-probe-pipe ()
  (latex-to-svg-backend-tests--probe "")
  (should (eq 'eof (latex-to-svg-backend-benchmark-warm-probe t))))

(ert-deftest warm-probe-babel ()
  (skip-unless (zerop (call-process "kpsewhich" nil nil nil "ngerman.ldf")))
  (latex-to-svg-backend-tests--probe "\\usepackage[ngerman]{babel}"))

(ert-deftest warm-probe-plex ()
  (skip-unless (latex-to-svg-backend-tests--have-plex))
  (latex-to-svg-backend-tests--probe latex-to-svg-backend-tests--plex))

(provide 'latex-to-svg-backend-warm-integration)
;;; latex-to-svg-backend-warm-integration.el ends here
