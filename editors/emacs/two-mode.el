;;; two-mode.el --- Major mode for the Two language  -*- lexical-binding: t; -*-

;; Highlighting, comments and indentation width for .two files, and the
;; language server (two --lsp) through eglot when it is available.
;;
;;   (add-to-list 'load-path "/path/to/two/editors/emacs")
;;   (require 'two-mode)

;;; Code:

(defgroup two nil "The Two language." :group 'languages)

(defcustom two-program "two"
  "The two executable (interp/_build/default/bin/main.exe, or a copy on PATH)."
  :type 'string :group 'two)

(defconst two-font-lock-keywords
  `((,(regexp-opt '("get" "set" "nop" "die" "exe" "new" "all" "any" "one" "job") 'symbols)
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
     1 font-lock-builtin-face)))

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

(defun two--syntax-propertize (start end)
  "Mark /// to the end of the line as a comment between START and END."
  (goto-char start)
  (while (re-search-forward "///" end t)
    (unless (nth 3 (save-excursion (syntax-ppss (match-beginning 0))))
      (put-text-property (match-beginning 0) (1+ (match-beginning 0)) 'syntax-table (string-to-syntax "<"))
      (end-of-line)
      (when (< (point) (point-max))
        (put-text-property (point) (1+ (point)) 'syntax-table (string-to-syntax ">"))))))

(defun two-format-buffer ()
  "Put the buffer in the standard layout (two --fmt)."
  (interactive)
  (let ((p (point)))
    (when (zerop (call-process-region (point-min) (point-max) two-program t t nil "--fmt" "/dev/stdin"))
      (goto-char p))))

;;;###autoload
(define-derived-mode two-mode prog-mode "Two"
  "Major mode for the Two language."
  :syntax-table two-mode-syntax-table
  (setq-local comment-start "/// ")
  (setq-local comment-start-skip "///+ *")
  (setq-local comment-end "")
  (setq-local indent-tabs-mode nil)
  (setq-local tab-width 3)
  (setq-local syntax-propertize-function #'two--syntax-propertize)
  (setq-local font-lock-defaults '(two-font-lock-keywords)))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.two\\'" . two-mode))

(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs `(two-mode . (,two-program "--lsp"))))

(provide 'two-mode)
;;; two-mode.el ends here
