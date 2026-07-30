;;; wokwi-diagram.el --- Inspect and edit Wokwi circuit diagrams  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Victory

;; Author: Victory <osikwemhev@gmail.com>
;; Keywords: tools, hardware
;; URL: https://github.com/victory/emacs-wokwi-simulator

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Commands for working with `diagram.json': list the parts, jump to one,
;; add a new part from the catalog, and move a diagram between Emacs and
;; the Wokwi web editor.
;;
;; Wokwi's graphical editor remains the pleasant way to lay out a board,
;; so `wokwi-browse' opens it and `wokwi-copy-diagram' /
;; `wokwi-paste-diagram' carry the JSON across.  Pasting validates the
;; JSON before it overwrites anything and offers to lint afterwards.

;;; Code:

(require 'subr-x)
(require 'wokwi)
(require 'wokwi-elements)

(defcustom wokwi-web-url "https://wokwi.com/projects/new/%s"
  "URL template opened by `wokwi-browse'.
%s is replaced with a board slug derived from `diagram.json'."
  :type 'string
  :group 'wokwi)

(defcustom wokwi-web-default-board "esp32"
  "Board slug used by `wokwi-browse' when the diagram has no known board."
  :type 'string
  :group 'wokwi)


;;;; Opening files

;;;###autoload
(defun wokwi-find-diagram (&optional root)
  "Open ROOT's `diagram.json'."
  (interactive)
  (find-file (wokwi-diagram-path (or root (wokwi-root)))))

;;;###autoload
(defun wokwi-find-config (&optional root)
  "Open ROOT's `wokwi.toml'."
  (interactive)
  (find-file (wokwi-expand wokwi-project-file (or root (wokwi-root)))))


;;;; Parts list

(defvar-local wokwi-parts--root nil
  "Project root the parts list was built from.")

(defun wokwi-parts--entries ()
  "Return `tabulated-list-entries' for the current project's parts."
  (let ((root wokwi-parts--root))
    (mapcar
     (lambda (part)
       (let* ((id (alist-get 'id part))
              (type (alist-get 'type part))
              (attrs (alist-get 'attrs part))
              (known (wokwi-elements-known-p type)))
         (list id
               (vector id
                       type
                       (format "%s,%s"
                               (or (alist-get 'left part) 0)
                               (or (alist-get 'top part) 0))
                       (if known "yes" "no")
                       (mapconcat (lambda (pair)
                                    (format "%s=%s" (car pair) (cdr pair)))
                                  attrs " ")))))
     (wokwi-diagram-parts root))))

(defun wokwi-parts-goto ()
  "Jump to the definition of the part at point in `diagram.json'."
  (interactive nil wokwi-parts-mode)
  (let ((id (tabulated-list-get-id))
        (root wokwi-parts--root))
    (unless id (user-error "No part on this line"))
    (find-file (wokwi-diagram-path root))
    (goto-char (point-min))
    (if (re-search-forward (format "\"id\"[ \t]*:[ \t]*\"%s\"" (regexp-quote id)) nil t)
        (progn (beginning-of-line) (recenter))
      (message "Wokwi: cannot find part %s in the diagram" id))))

(defun wokwi-parts-screenshot ()
  "Render the part at point with `wokwi-screenshot'."
  (interactive nil wokwi-parts-mode)
  (let ((id (tabulated-list-get-id)))
    (unless id (user-error "No part on this line"))
    (wokwi-screenshot id nil wokwi-parts--root)))

(defvar wokwi-parts-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'wokwi-parts-goto)
    (define-key map (kbd "P") #'wokwi-parts-screenshot)
    map)
  "Keymap for `wokwi-parts-mode'.")

(define-derived-mode wokwi-parts-mode tabulated-list-mode "Wokwi-Parts"
  "Major mode listing the parts of a Wokwi circuit.

\\{wokwi-parts-mode-map}"
  (setq tabulated-list-format
        [("Id" 12 t) ("Type" 30 t) ("Position" 12 nil) ("Artwork" 8 t) ("Attributes" 40 nil)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key '("Id" . nil))
  (tabulated-list-init-header))

;;;###autoload
(defun wokwi-list-parts (&optional root)
  "Show every part in ROOT's circuit in a tabulated buffer."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (buffer (get-buffer-create (format "*wokwi-parts: %s*" (wokwi-project-name root)))))
    (with-current-buffer buffer
      (wokwi-parts-mode)
      (setq wokwi-parts--root root)
      (setq wokwi--root root)
      (setq tabulated-list-entries #'wokwi-parts--entries)
      (tabulated-list-print t))
    (pop-to-buffer buffer)))


;;;; Adding parts

(defun wokwi-diagram--parts-array-end (&optional root)
  "Move point to just before the closing bracket of the `parts' array.
Returns the number of existing elements, or nil when the array is absent."
  (goto-char (point-min))
  (when (re-search-forward "\"parts\"[ \t]*:[ \t]*\\[" nil t)
    (let* ((open (1- (point)))
           (close (ignore-errors (scan-lists open 1 0))))
      (when close
        (let ((count (length (alist-get 'parts (wokwi-diagram-data root)))))
          (goto-char (1- close))
          count)))))

;;;###autoload
(defun wokwi-add-part (type id &optional root)
  "Add a part of TYPE with identifier ID to ROOT's diagram.

Completion offers every type the artwork catalog knows about, though
Wokwi itself simulates more; any type name is accepted.  The part is
inserted textually so the rest of the file keeps its formatting, and the
diagram is linted afterwards."
  (interactive
   (let* ((root (wokwi-root))
          (type (completing-read "Part type: " (wokwi-elements-types) nil 'confirm))
          (existing (wokwi-part-ids root))
          (default (wokwi-diagram--suggest-id type existing)))
     (list type
           (read-string (format-prompt "Part id" default) nil nil default)
           root)))
  (let ((root (or root (wokwi-root))))
    (when (member id (wokwi-part-ids root))
      (user-error "A part named %s already exists" id))
    (let ((file (wokwi-diagram-path root)))
      (with-current-buffer (find-file-noselect file)
        (let ((count (wokwi-diagram--parts-array-end root)))
          (unless count
            (user-error "Cannot find a \"parts\" array in %s" (abbreviate-file-name file)))
          (when (> count 0) (insert ","))
          (insert (format "\n    { \"type\": \"%s\", \"id\": \"%s\", \"top\": 0, \"left\": 0, \"attrs\": {} }"
                          type id))
          (when (> count 0) (insert "\n  "))
          (save-buffer))
        (message "Wokwi: added %s as %s" type id)))
    (wokwi-lint root)))

(defun wokwi-diagram--suggest-id (type existing)
  "Suggest an unused identifier for a new part of TYPE, avoiding EXISTING."
  ;; Strip the vendor prefix before taking the first word, or "wokwi-led"
  ;; would suggest "wokwi1" rather than "led1".
  (let* ((stripped (replace-regexp-in-string "\\`\\(?:board\\|wokwi\\)-" "" type))
         (base (replace-regexp-in-string "-.*\\'" "" stripped))
         (base (if (string-empty-p base) "part" base))
         (n 1))
    (while (member (format "%s%d" base n) existing)
      (setq n (1+ n)))
    (format "%s%d" base n)))


;;;; Round trip with the web editor

(defun wokwi-diagram--board-slug (&optional root)
  "Return a slug for ROOT's board, suitable for a Wokwi project URL."
  (let ((board (wokwi-board-type root)))
    (cond
     ((null board) wokwi-web-default-board)
     ((string-prefix-p "esp32-c3" board) "esp32-c3")
     ((string-prefix-p "esp32-s3" board) "esp32-s3")
     ((string-prefix-p "esp32" board) "esp32")
     ((string-prefix-p "pi-pico" board) "pi-pico")
     ((string-prefix-p "arduino-" board) (substring board (length "arduino-")))
     (t wokwi-web-default-board))))

;;;###autoload
(defun wokwi-browse (&optional root)
  "Open the Wokwi web editor for a board like ROOT's.

Wokwi has no documented way to load a local diagram from a URL, so this
opens a fresh project of the right kind; use `wokwi-copy-diagram' and
`wokwi-paste-diagram' to move the circuit across."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (url (format wokwi-web-url (wokwi-diagram--board-slug root))))
    (browse-url url)
    (message "Wokwi: opened %s -- use `wokwi-copy-diagram' to bring your circuit over" url)))

;;;###autoload
(defun wokwi-copy-diagram (&optional root)
  "Copy ROOT's `diagram.json' to the kill ring and clipboard."
  (interactive)
  (let ((file (wokwi-diagram-path (or root (wokwi-root)))))
    (unless (file-readable-p file)
      (user-error "No %s to copy" wokwi-diagram-file-name))
    (with-temp-buffer
      (insert-file-contents file)
      (kill-new (buffer-string)))
    (message "Wokwi: %s copied; paste it into the diagram.json tab in Wokwi"
             wokwi-diagram-file-name)))

;;;###autoload
(defun wokwi-paste-diagram (&optional root)
  "Replace ROOT's `diagram.json' with the clipboard contents.

The clipboard is parsed and checked for a `parts' array first, so a stray
copy cannot destroy a working circuit.  The previous diagram is left in a
backup file alongside it."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (file (wokwi-diagram-path root))
         (text (current-kill 0 t)))
    (unless (and text (not (string-empty-p (string-trim text))))
      (user-error "The clipboard is empty"))
    (let ((parsed (condition-case err
                      (json-parse-string text :object-type 'alist :array-type 'list
                                         :null-object nil :false-object nil)
                    (json-parse-error
                     (user-error "Clipboard is not valid JSON: %s"
                                 (error-message-string err))))))
      (unless (alist-get 'parts parsed)
        (user-error "Clipboard JSON has no \"parts\" array; this is not a Wokwi diagram"))
      (let ((count (length (alist-get 'parts parsed))))
        (unless (yes-or-no-p
                 (format "Replace %s (%d parts) with clipboard diagram (%d parts)? "
                         wokwi-diagram-file-name
                         (length (ignore-errors (wokwi-diagram-parts root)))
                         count))
          (user-error "Aborted"))
        (when (file-exists-p file)
          (copy-file file (concat file ".bak") t))
        (with-temp-file file (insert text))
        ;; Refresh any buffer already visiting the file.
        (when-let* ((buffer (find-buffer-visiting file)))
          (with-current-buffer buffer (revert-buffer t t t)))
        (message "Wokwi: diagram replaced (%d parts); previous saved to %s.bak"
                 count wokwi-diagram-file-name)
        (wokwi-lint root)))))

(provide 'wokwi-diagram)

;;; wokwi-diagram.el ends here
