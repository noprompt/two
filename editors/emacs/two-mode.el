;;; two-mode.el --- Major mode for the two language  -*- lexical-binding: t; -*-

;; Highlighting, comments and indentation width for .two files, and the
;; language server (two --lsp) through eglot when it is available.
;;
;;   (add-to-list 'load-path "/path/to/two/editors/emacs")
;;   (require 'two-mode)

;;; Code:

(defgroup two nil "The two language." :group 'languages)

(defcustom two-program "two"
  "The two executable (interp/_build/default/bin/main.exe, or a copy on PATH)."
  :type 'string :group 'two)

(defconst two-font-lock-keywords
  `((,(regexp-opt '("get" "set" "die" "exe" "new" "all" "any" "one" "job") 'symbols)
     . font-lock-keyword-face)
    (,(regexp-opt '("req" "end") 'symbols) . font-lock-preprocessor-face)
    ("^[ \t]*\\([.!][A-Za-z0-9_-]+\\)" 1 font-lock-function-name-face)
    ("^\\([@^]!?[A-Za-z0-9_-]+\\)" 1 font-lock-function-name-face)
    ("\\_<exe[ \t]+\\([A-Za-z0-9_/-]*[.!][A-Za-z0-9_-]+\\)" 1 font-lock-function-name-face)
    ("\\?'[A-Za-z0-9_-]+" . font-lock-variable-name-face)
    ("[A-Za-z0-9_/-]*@!?[A-Za-z0-9_-]+'[A-Za-z0-9_-]+" . font-lock-variable-name-face)
    ("\\(?:[A-Za-z0-9_/-]+\\)?\\^[A-Za-z][A-Za-z0-9_-]*" . font-lock-type-face)
    ("\\(?:[A-Za-z0-9_/-]+\\)?:[A-Za-z][A-Za-z0-9_-]*" . font-lock-constant-face)
    (,(concat (regexp-opt '("many" "char" "byte" "sized" "in" "max" "min" "utf8" "latin1" "utf16le" "utf16be") 'symbols) "(")
     1 font-lock-builtin-face)
    (two--match-comment (0 font-lock-comment-face t))))

(defvar two-mode-syntax-table
  (let ((st (make-syntax-table)))
    (modify-syntax-entry ?\" "\"" st)
    (modify-syntax-entry ?\\ "\\" st)
    (modify-syntax-entry ?- "_" st)
    (modify-syntax-entry ?_ "_" st)
    (modify-syntax-entry ?/ "_" st)
    (modify-syntax-entry ?' "_" st)
    (modify-syntax-entry ?? "_" st)
    (modify-syntax-entry ?! "_" st)
    (modify-syntax-entry ?< "(>" st)
    (modify-syntax-entry ?> ")<" st)
    st))

(defun two--comment-atom ()
  "Move over an operand atom and its optional width."
  (skip-chars-forward " \t\r\n")
  (cond
   ((looking-at "[xb]\"") (forward-char 1) (forward-sexp 1))
   ((looking-at "\\(?:[A-Za-z0-9_-]+\\|\\^\\)(")
    (goto-char (1- (match-end 0))) (forward-sexp 1))
   ((memq (char-after) '(?\" ?\[ ?\{ ?\( ?<)) (forward-sexp 1))
   ((looking-at "-?[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[eE][-+]?[0-9]+\\)?")
    (goto-char (match-end 0)))
   ((looking-at "\\(?:[A-Za-z0-9_?:^@!-]\\|\\.[A-Za-z0-9_-]\\)[A-Za-z0-9_/?:^@.!'-]*")
    (let* ((end (match-end 0))
           (next (save-excursion (search-forward "///" end t))))
      (goto-char (if next (- next 3) end)))))
  (when (looking-at "\\^\\(?:[ui][0-9]+\\|f\\(?:8\\(?:e[45]m[23]\\)?\\|16\\|32\\|64\\)\\)")
    (goto-char (match-end 0))))

(defun two--match-comment (limit)
  "Find the next /// control before LIMIT and match through its operand."
  (catch 'comment
    (while (re-search-forward "///" limit t)
      (let ((start (match-beginning 0)))
        (unless (nth 3 (save-excursion (syntax-ppss start)))
          (goto-char (+ start 3))
          (condition-case nil
              (progn
                (two--comment-atom)
                (while (looking-at "[ \t\r\n]*\\(?:[+*]\\|\\\\\\.\\|\\.\\(?:[^A-Za-z0-9_-]\\|$\\)\\)")
                  (skip-chars-forward " \t\r\n")
                  (forward-char (if (eq (char-after) ?\\) 2 1))
                  (two--comment-atom)))
            (scan-error (goto-char (+ start 3))))
          (when (> (line-number-at-pos) (line-number-at-pos start))
            (put-text-property start (point) 'font-lock-multiline t))
          (set-match-data (list start (point)))
          (throw 'comment t))))
    nil))

(defun two-format-buffer ()
  "Put the buffer in the standard layout (two --fmt)."
  (interactive)
  (let ((p (point)))
    (when (zerop (call-process-region (point-min) (point-max) two-program t t nil "--fmt" "/dev/stdin"))
      (goto-char p))))

;;;###autoload
(define-derived-mode two-mode prog-mode "two"
  "Major mode for the two language."
  :syntax-table two-mode-syntax-table
  (setq-local comment-start "/// \"")
  (setq-local comment-start-skip "///[ \t]*\"")
  (setq-local comment-end "\"")
  (setq-local indent-tabs-mode nil)
  (setq-local tab-width 3)
  (setq-local font-lock-multiline t)
  (setq-local font-lock-defaults '(two-font-lock-keywords)))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.two\\'" . two-mode))

(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs `(two-mode . (,two-program "--lsp"))))

(provide 'two-mode)
;;; two-mode.el ends here
