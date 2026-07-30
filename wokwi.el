;;; wokwi.el --- Run, inspect and debug Wokwi simulations from Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Victory

;; Author: Victory <osikwemhev@gmail.com>
;; Maintainer: Victory <osikwemhev@gmail.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1"))
;; Keywords: tools, hardware, processes, embedded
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

;; An Emacs front end for the Wokwi embedded-systems simulator, built on
;; the `wokwi-cli' command line tool.  It gives you the build/run/observe
;; loop without leaving Emacs:
;;
;;   M-x wokwi-simulate    build the firmware, then start the simulation
;;   M-x wokwi-stop        stop the running simulation
;;   M-x wokwi-restart     stop, rebuild and start again
;;   M-x wokwi-build       build the firmware only
;;   M-x wokwi-lint        check diagram.json, with jump-to-part errors
;;   M-x wokwi-screenshot  render a part of the circuit as an image
;;   M-x wokwi-menu        transient menu for everything above
;;
;; Serial output lands in a `comint' buffer, so keyboard input typed there
;; is forwarded to the simulated device's serial port.
;;
;; A project is any directory containing a `wokwi.toml' (see
;; `wokwi-project-file').  Everything is located relative to it.
;;
;; This file holds the core: project discovery, a small TOML reader, the
;; diagram.json reader, process handling, the serial buffer, linting and
;; screenshots.  The rest lives in `wokwi-build', `wokwi-diagram',
;; `wokwi-debug' and `wokwi-transient', which are loaded on demand.

;;; Code:

(require 'ansi-color)
(require 'comint)
(require 'compile)
(require 'subr-x)

;; `auth-source' is loaded on demand, when a token is actually needed.
(defvar auth-sources)
(declare-function auth-source-search "auth-source" (&rest spec))
(declare-function auth-source-pick-first-password "auth-source" (&rest spec))
(declare-function auth-source-forget-all-cached "auth-source" ())

;; Defined in the companion files, which are loaded at the end of this one.
(declare-function wokwi-elements-version "wokwi-elements" ())
(declare-function wokwi-elements-types "wokwi-elements" ())
(declare-function wokwi-build-command "wokwi-build" (&optional root))


;;;; Customization

(defgroup wokwi nil
  "Run Wokwi simulations from Emacs."
  :group 'tools
  :prefix "wokwi-")

(defcustom wokwi-cli-program "wokwi-cli"
  "Name of, or path to, the Wokwi CLI executable."
  :type 'string)

(defcustom wokwi-cli-token nil
  "Wokwi CI API token, overriding every other source.

Most people should leave this nil and run \\[wokwi-set-token] instead,
which stores the token through `auth-source'.  Sources are consulted in
this order:

  1. this variable, as a string or a function of no arguments
  2. `auth-source', under `wokwi-auth-source-host'
  3. the WOKWI_CLI_TOKEN environment variable

Setting a literal string here puts a credential in your init file; use a
function, or `auth-source', if that file is under version control."
  :type '(choice (const :tag "From auth-source or the environment" nil)
                 (string :tag "Literal token")
                 (function :tag "Function returning the token")))

(defcustom wokwi-project-file "wokwi.toml"
  "File whose presence marks the root of a Wokwi project."
  :type 'string)

(defcustom wokwi-diagram-file-name "diagram.json"
  "Name of the circuit description file, relative to the project root."
  :type 'string)

(defcustom wokwi-timeout 300000
  "Simulation timeout in milliseconds passed to the CLI.

The CLI's own default is 30000, which is far too short for an
interactive session."
  :type 'integer)

(defcustom wokwi-interactive t
  "When non-nil, pass `--interactive' so the serial buffer accepts input."
  :type 'boolean)

(defcustom wokwi-elf-file nil
  "Path to the firmware ELF, relative to the project root.

When nil the value is taken from the `elf' key of `wokwi.toml', and
failing that from the build backend's default output path."
  :type '(choice (const :tag "From wokwi.toml or build backend" nil) string))

(defcustom wokwi-scenario-file nil
  "Scenario YAML file to run, relative to the project root.

When nil, simulations run without a scenario.  `wokwi-run-scenario'
prompts for a file regardless of this setting."
  :type '(choice (const :tag "None" nil) string))

(defcustom wokwi-serial-log-file nil
  "File to mirror serial output into, relative to the project root."
  :type '(choice (const :tag "Do not log to a file" nil) string))

(defcustom wokwi-extra-cli-args nil
  "Extra arguments appended to every simulation run."
  :type '(repeat string))

(defcustom wokwi-restart-on-save nil
  "When non-nil, saving a file restarts an already running simulation.

Only applies in buffers where `wokwi-mode' is enabled, and only when a
simulation for that project is currently running."
  :type 'boolean)

(defcustom wokwi-screenshot-time 1000
  "Default simulated time, in milliseconds, at which to take a screenshot."
  :type 'integer)

(defcustom wokwi-display-buffer-action nil
  "`display-buffer' ACTION used for the serial buffer.
Nil means use the standard `display-buffer' rules."
  :type '(choice (const :tag "Default" nil) sexp))

(defcustom wokwi-confirm-kill-simulation t
  "When non-nil, ask before killing a buffer with a live simulation."
  :type 'boolean)


;;;; Project discovery

(defvar-local wokwi--root nil
  "Project root associated with this buffer, if any.")

(defun wokwi-project-root (&optional dir)
  "Return the Wokwi project root at or above DIR, or nil.

DIR defaults to `default-directory'.  A directory qualifies when it
contains `wokwi-project-file'; as a fallback, one containing
`wokwi-diagram-file-name' also counts, so that a project can be worked
on before its `wokwi.toml' exists."
  (or wokwi--root
      (let ((dir (or dir default-directory)))
        (when dir
          (let ((found (or (locate-dominating-file dir wokwi-project-file)
                           (locate-dominating-file dir wokwi-diagram-file-name))))
            (and found (file-name-as-directory (expand-file-name found))))))))

(defun wokwi-root ()
  "Return the current Wokwi project root, or signal an error."
  (or (wokwi-project-root)
      (user-error "No Wokwi project here: no %s in %s or any parent directory"
                  wokwi-project-file (abbreviate-file-name default-directory))))

(defun wokwi-project-name (&optional root)
  "Return a short display name for the project at ROOT."
  (file-name-nondirectory (directory-file-name (or root (wokwi-root)))))

(defun wokwi-expand (name &optional root)
  "Expand NAME against the project ROOT."
  (expand-file-name name (or root (wokwi-root))))


;;;; A small TOML reader
;;
;; wokwi.toml is a deliberately tiny configuration file: a `[wokwi]'
;; table, optionally some `[[chip]]' tables, and scalar or array values.
;; Parsing it here keeps the package dependency-free.

(defun wokwi--toml-unescape (string)
  "Resolve the backslash escapes TOML allows in a basic STRING."
  (let ((out "") (i 0) (n (length string)))
    (while (< i n)
      (let ((c (aref string i)))
        (if (and (eq c ?\\) (< (1+ i) n))
            (let ((next (aref string (1+ i))))
              (setq out (concat out (pcase next
                                      (?n "\n") (?t "\t") (?r "\r")
                                      (?\\ "\\") (?\" "\"") (?b "\b") (?f "\f")
                                      (_ (string next))))
                    i (+ i 2)))
          (setq out (concat out (string c)) i (1+ i)))))
    out))

(defun wokwi--toml-strip-comment (line)
  "Remove a trailing `#' comment from LINE, respecting quoted strings."
  (let ((i 0) (n (length line)) (quote-char nil) (end nil))
    (while (and (< i n) (not end))
      (let ((c (aref line i)))
        (cond
         ((and quote-char (eq c ?\\) (eq quote-char ?\")) (setq i (1+ i)))
         ((and quote-char (eq c quote-char)) (setq quote-char nil))
         (quote-char nil)
         ((memq c '(?\" ?')) (setq quote-char c))
         ((eq c ?#) (setq end i))))
      (setq i (1+ i)))
    (string-trim (if end (substring line 0 end) line))))

(defun wokwi--toml-split-array (body)
  "Split the inside of a TOML array, BODY, on top-level commas."
  (let ((parts nil) (start 0) (depth 0) (quote-char nil) (i 0) (n (length body)))
    (while (< i n)
      (let ((c (aref body i)))
        (cond
         ((and quote-char (eq c ?\\) (eq quote-char ?\")) (setq i (1+ i)))
         ((and quote-char (eq c quote-char)) (setq quote-char nil))
         (quote-char nil)
         ((memq c '(?\" ?')) (setq quote-char c))
         ((memq c '(?\[ ?{)) (setq depth (1+ depth)))
         ((memq c '(?\] ?})) (setq depth (1- depth)))
         ((and (eq c ?,) (zerop depth))
          (push (substring body start i) parts)
          (setq start (1+ i)))))
      (setq i (1+ i)))
    (let ((tail (string-trim (substring body start))))
      (unless (string-empty-p tail) (push tail parts)))
    (nreverse parts)))

(defun wokwi--toml-value (string)
  "Parse the TOML scalar or array in STRING."
  (let ((s (string-trim string)))
    (cond
     ((string-match "\\`\"\\(\\(?:[^\"\\\\]\\|\\\\.\\)*\\)\"\\'" s)
      (wokwi--toml-unescape (match-string 1 s)))
     ((string-match "\\`'\\([^']*\\)'\\'" s) (match-string 1 s))
     ((string= s "true") t)
     ((string= s "false") nil)
     ((string-match "\\`[+-]?[0-9][0-9_]*\\'" s)
      (string-to-number (string-replace "_" "" s)))
     ((string-match "\\`[+-]?[0-9][0-9_]*\\.[0-9][0-9_]*\\'" s)
      (string-to-number (string-replace "_" "" s)))
     ((and (string-prefix-p "[" s) (string-suffix-p "]" s))
      (mapcar #'wokwi--toml-value
              (wokwi--toml-split-array (substring s 1 -1))))
     (t s))))

(defun wokwi--toml-balanced-p (string)
  "Return non-nil when brackets and braces in STRING are balanced."
  (let ((depth 0) (quote-char nil) (i 0) (n (length string)))
    (while (< i n)
      (let ((c (aref string i)))
        (cond
         ((and quote-char (eq c ?\\) (eq quote-char ?\")) (setq i (1+ i)))
         ((and quote-char (eq c quote-char)) (setq quote-char nil))
         (quote-char nil)
         ((memq c '(?\" ?')) (setq quote-char c))
         ((memq c '(?\[ ?{)) (setq depth (1+ depth)))
         ((memq c '(?\] ?})) (setq depth (1- depth)))))
      (setq i (1+ i)))
    (<= depth 0)))

(defun wokwi--toml-parse-string (text)
  "Parse TOML TEXT into an alist of (SECTION . TABLE).

SECTION is a symbol; keys defined before any header live under nil.  A
section declared with the `[[name]]' array-of-tables syntax maps to a
list of tables instead of a single one; use `wokwi-toml-tables' to read
those.  Values are Lisp strings, integers, floats, t/nil or lists."
  (let ((section nil) (result nil) (pending nil) (lines (split-string text "\n")))
    (dolist (raw lines)
      (let ((line (wokwi--toml-strip-comment raw)))
        (cond
         ((and pending (not (wokwi--toml-balanced-p (cdr pending))))
          (setcdr pending (concat (cdr pending) " " line)))
         ((string-match "\\`\\[\\[\\s-*\\([^]]+?\\)\\s-*\\]\\]\\'" line)
          (setq pending nil)
          (let* ((name (intern (match-string 1 line)))
                 (cell (or (assq name result)
                           (car (push (cons name (list :array)) result)))))
            (setcdr cell (append (cdr cell) (list (list :table))))
            (setq section (car (last (cdr cell))))))
         ((string-match "\\`\\[\\s-*\\([^]]+?\\)\\s-*\\]\\'" line)
          (setq pending nil)
          (let* ((name (intern (match-string 1 line)))
                 (cell (or (assq name result)
                           (car (push (cons name (list :table)) result)))))
            (setq section (cdr cell))))
         ((string-match "\\`\\([A-Za-z0-9_.-]+\\|\"[^\"]+\"\\)\\s-*=\\s-*\\(.*\\)\\'" line)
          (let* ((key (intern (string-trim (match-string 1 line) "\"" "\"")))
                 (value (match-string 2 line))
                 (cell (cons key value)))
            (setq pending cell)
            (if section
                (setcdr section (append (cdr section) (list cell)))
              (push (cons nil (list :table cell)) result)
              (setq section (cdr (assq nil result)))))))))
    ;; Second pass: turn the retained raw strings into Lisp values.  It is
    ;; done here so multi-line arrays have been fully accumulated first.
    (dolist (entry result)
      (dolist (table (if (eq (cadr entry) :array) (cddr entry) (list (cdr entry))))
        (dolist (pair (cdr table))
          (setcdr pair (wokwi--toml-value (cdr pair))))))
    (mapcar (lambda (entry)
              (if (eq (cadr entry) :array)
                  (cons (car entry) (mapcar #'cdr (cddr entry)))
                (cons (car entry) (cdr (cdr entry)))))
            (nreverse result))))

(defvar wokwi--toml-cache (make-hash-table :test #'equal)
  "Cache of parsed `wokwi.toml' files, keyed by absolute file name.
Each value is a cons of the file's modification time and the parse.")

(defun wokwi-toml (&optional root)
  "Return the parsed `wokwi.toml' for ROOT, or nil when it is missing."
  (let ((file (wokwi-expand wokwi-project-file root)))
    (when (file-readable-p file)
      (let* ((mtime (file-attribute-modification-time (file-attributes file)))
             (cached (gethash file wokwi--toml-cache)))
        (if (and cached (equal (car cached) mtime))
            (cdr cached)
          (let ((parsed (wokwi--toml-parse-string
                         (with-temp-buffer
                           (insert-file-contents file)
                           (buffer-string)))))
            (puthash file (cons mtime parsed) wokwi--toml-cache)
            parsed))))))

(defun wokwi-toml-get (key &optional root section default)
  "Return KEY from SECTION (default `wokwi') of ROOT's `wokwi.toml'.
DEFAULT is returned when the key is absent."
  (let* ((table (alist-get (or section 'wokwi) (wokwi-toml root)))
         (cell (assq key table)))
    (if cell (cdr cell) default)))

(defun wokwi-toml-tables (section &optional root)
  "Return the list of `[[SECTION]]' tables in ROOT's `wokwi.toml'."
  (let ((value (alist-get section (wokwi-toml root))))
    ;; A single [section] parses to a plain alist; normalise to a list.
    (if (and value (consp (car value)) (symbolp (caar value)))
        (list value)
      value)))

(defun wokwi--toml-set-key (root key value)
  "Ensure the `[wokwi]' table of ROOT's config sets KEY to VALUE.

Edits the file textually so hand-written formatting and comments
survive.  Returns non-nil when the file was modified."
  (let ((file (wokwi-expand wokwi-project-file root))
        (line (format "%s = %s" key (if (stringp value) (format "%S" value) value))))
    (with-temp-buffer
      (when (file-readable-p file) (insert-file-contents file))
      (goto-char (point-min))
      (let ((key-re (format "^[ \t]*%s[ \t]*=.*$" (regexp-quote (symbol-name key)))))
        (cond
         ((re-search-forward key-re nil t)
          (if (string= (match-string 0) line)
              nil
            (replace-match line t t)
            (write-region (point-min) (point-max) file nil 'quiet)
            t))
         (t
          (goto-char (point-min))
          (if (re-search-forward "^[ \t]*\\[wokwi\\][ \t]*$" nil t)
              (forward-line 1)
            (goto-char (point-min))
            (insert "[wokwi]\nversion = 1\n"))
          (insert line "\n")
          (write-region (point-min) (point-max) file nil 'quiet)
          t))))))


;;;; Firmware and diagram paths

(defun wokwi-elf-path (&optional root)
  "Return the absolute path of the firmware ELF for ROOT, or nil.

Consults `wokwi-elf-file', then the `elf' key of `wokwi.toml', then the
`firmware' key when it names an ELF."
  (let* ((root (or root (wokwi-root)))
         (name (or wokwi-elf-file
                   (wokwi-toml-get 'elf root)
                   (let ((fw (wokwi-toml-get 'firmware root)))
                     (and (stringp fw) (string-suffix-p ".elf" fw) fw)))))
    (and name (wokwi-expand name root))))

(defun wokwi-firmware-path (&optional root)
  "Return the absolute path of the firmware image for ROOT, or nil."
  (let* ((root (or root (wokwi-root)))
         (name (or (wokwi-toml-get 'firmware root) wokwi-elf-file)))
    (and name (wokwi-expand name root))))

(defun wokwi-diagram-path (&optional root)
  "Return the absolute path of the circuit diagram for ROOT."
  (wokwi-expand wokwi-diagram-file-name root))


;;;; diagram.json reader

(defun wokwi-diagram-data (&optional root)
  "Return ROOT's parsed `diagram.json' as an alist, or nil when missing.
Signals a `user-error' when the file exists but is not valid JSON."
  (let ((file (wokwi-diagram-path root)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (condition-case err
            (json-parse-buffer :object-type 'alist :array-type 'list
                               :null-object nil :false-object nil)
          (json-parse-error
           (user-error "Cannot parse %s: %s"
                       (abbreviate-file-name file)
                       (error-message-string err))))))))

(defun wokwi-diagram-parts (&optional root)
  "Return the list of part alists in ROOT's diagram."
  (alist-get 'parts (wokwi-diagram-data root)))

(defun wokwi-part-ids (&optional root)
  "Return the ids of every part in ROOT's diagram, as strings."
  (delq nil (mapcar (lambda (p) (alist-get 'id p)) (wokwi-diagram-parts root))))

(defun wokwi-board-part (&optional root)
  "Return the alist of ROOT's board part, or nil.

The board is the first part whose type carries the `board-' or
`wokwi-' prefix and looks like a development board rather than a
discrete component."
  (seq-find (lambda (part)
              (let ((type (alist-get 'type part)))
                (and (stringp type)
                     (or (string-prefix-p "board-" type)
                         (string-match-p "\\`wokwi-\\(?:arduino\\|esp\\|pi-pico\\|st-nucleo\\|nano\\)" type)))))
            (wokwi-diagram-parts root)))

(defun wokwi-board-type (&optional root)
  "Return ROOT's board type with its `board-'/`wokwi-' prefix removed."
  (let ((type (alist-get 'type (wokwi-board-part root))))
    (when (stringp type)
      (replace-regexp-in-string "\\`\\(?:board\\|wokwi\\)-" "" type))))


;;;; Toolchain and environment

(defun wokwi--executable ()
  "Return the Wokwi CLI executable, or signal an actionable error."
  (or (executable-find wokwi-cli-program)
      (user-error "Cannot find %S.  Install it with: %s"
                  wokwi-cli-program
                  "curl -L https://wokwi.com/ci/install.sh | sh")))

;;;; The API token
;;
;; Simulations run on Wokwi's servers, so every run needs a token.  The
;; obvious mechanism, WOKWI_CLI_TOKEN in the environment, is also the one
;; that fails most confusingly: an Emacs started by systemd, a desktop
;; launcher or launchd never sees your shell's exports, so the token is
;; present in every terminal and absent in Emacs.  That looks like a bug in
;; this package rather than a missing variable.
;;
;; So `auth-source' is the preferred store -- it is a file Emacs reads
;; itself, which makes it independent of how Emacs was started -- and
;; `wokwi-set-token' exists so nobody has to hand-edit one.

(defcustom wokwi-auth-source-host "wokwi.com"
  "Host to look the API token up under in `auth-source'."
  :type 'string)

(defcustom wokwi-auth-source-user "ci"
  "User to look the API token up under in `auth-source'."
  :type 'string)

(defvar wokwi--token-cache nil
  "Cached (TOKEN . SOURCE), so an encrypted store is not re-read constantly.")

(defun wokwi--nonempty (value)
  "Return VALUE when it is a non-empty string, else nil."
  (and (stringp value) (not (string-empty-p value)) value))

(defun wokwi--auth-source-token ()
  "Return the token stored in `auth-source', or nil."
  (require 'auth-source)
  (wokwi--nonempty
   (or (auth-source-pick-first-password :host wokwi-auth-source-host
                                        :user wokwi-auth-source-user)
       ;; Tolerate an entry saved without a login field.
       (auth-source-pick-first-password :host wokwi-auth-source-host))))

(defun wokwi-token-and-source ()
  "Return (TOKEN . SOURCE) for the API token, or nil when none is set.

SOURCE is a symbol naming where it came from, for `wokwi-doctor'.
Checked in order: `wokwi-cli-token', `auth-source', then the
WOKWI_CLI_TOKEN environment variable."
  (or wokwi--token-cache
      (setq wokwi--token-cache
            (cond
             ((functionp wokwi-cli-token)
              (when-let* ((token (wokwi--nonempty (funcall wokwi-cli-token))))
                (cons token 'wokwi-cli-token-function)))
             ((wokwi--nonempty wokwi-cli-token)
              (cons wokwi-cli-token 'wokwi-cli-token))
             ((wokwi--auth-source-token)
              (cons (wokwi--auth-source-token) 'auth-source))
             ((wokwi--nonempty (getenv "WOKWI_CLI_TOKEN"))
              (cons (getenv "WOKWI_CLI_TOKEN") 'environment))))))

(defun wokwi--token ()
  "Return the API token to use, or nil."
  (car (wokwi-token-and-source)))

(defun wokwi--token-source-description (source)
  "Return a human-readable description of token SOURCE."
  (pcase source
    ('wokwi-cli-token-function "`wokwi-cli-token' function")
    ('wokwi-cli-token "`wokwi-cli-token' variable")
    ('auth-source (format "auth-source (%s)" wokwi-auth-source-host))
    ('environment "WOKWI_CLI_TOKEN environment variable")
    (_ "unknown")))

;;;###autoload
(defun wokwi-set-token (token)
  "Store TOKEN as the Wokwi API token, via `auth-source'.

Prompts without echoing.  This is the recommended way to configure the
token: `auth-source' is a file Emacs reads for itself, so it works
whether Emacs was started from a shell, a desktop launcher or a systemd
user service -- unlike an exported environment variable, which a
non-shell-launched Emacs never sees.

Get a token from https://wokwi.com/dashboard/ci."
  (interactive (list (read-passwd "Wokwi API token: ")))
  (require 'auth-source)
  (unless (wokwi--nonempty token)
    (user-error "No token given"))
  (wokwi-forget-token)
  (if (wokwi--auth-source-token)
      ;; auth-source will not overwrite an existing secret, and silently
      ;; keeping the old one would be worse than saying so.
      (user-error
       "A token for %s already exists; run `wokwi-forget-token' then edit %s to change it"
       wokwi-auth-source-host
       (or (car (ensure-list auth-sources)) "your auth-source file"))
    (let ((found (car (auth-source-search :host wokwi-auth-source-host
                                          :user wokwi-auth-source-user
                                          :secret token
                                          :max 1 :create t))))
      (if (null found)
          (user-error "Could not save the token; add this line to ~/.authinfo.gpg:\n%s"
                      (format "machine %s login %s password <token>"
                              wokwi-auth-source-host wokwi-auth-source-user))
        (when-let* ((save (plist-get found :save-function)))
          (funcall save))
        (wokwi-forget-token)
        (if (wokwi--auth-source-token)
            (message "Wokwi: token saved for %s" wokwi-auth-source-host)
          (message "Wokwi: token accepted but could not be read back; check `auth-sources'"))))))

;;;###autoload
(defun wokwi-forget-token ()
  "Forget the cached API token so it is looked up again."
  (interactive)
  (setq wokwi--token-cache nil)
  (when (fboundp 'auth-source-forget-all-cached)
    (auth-source-forget-all-cached))
  (when (called-interactively-p 'interactive)
    (message "Wokwi: token cache cleared")))

(defun wokwi--process-environment ()
  "Return a `process-environment' carrying the Wokwi API token."
  (let ((token (wokwi--token)))
    (if token
        (cons (concat "WOKWI_CLI_TOKEN=" token) process-environment)
      process-environment)))

(defun wokwi--check-token ()
  "Ensure an API token is available, offering to set one when it is not.

Returns non-nil once a token is configured."
  (or (wokwi--token)
      (and (y-or-n-p "No Wokwi API token is configured.  Set one now? ")
           (progn (call-interactively #'wokwi-set-token)
                  (wokwi--token)))
      (progn
        (message
         "Wokwi: no API token.  Run `M-x wokwi-set-token' (get one at %s)"
         "https://wokwi.com/dashboard/ci")
        nil)))


;;;; Setup check

(defun wokwi--doctor-line (ok label detail &optional fix)
  "Format one `wokwi-doctor' result.

OK decides the marker and face, LABEL is padded so the details line up,
and FIX is shown underneath only when the check failed."
  (concat (if ok "  ✓ " "  ✗ ")
          (propertize (format "%-14s" label) 'face (if ok 'success 'error))
          detail
          (if (and (not ok) fix) (concat "\n      → " fix) "")
          "\n"))

;;;###autoload
(defun wokwi-doctor ()
  "Report whether this Emacs is set up to run Wokwi simulations.

Checks each prerequisite and, for anything missing, says what to do
about it."
  (interactive)
  (let* ((root (wokwi-project-root))
         (cli (executable-find wokwi-cli-program))
         (token (wokwi-token-and-source))
         (buffer (get-buffer-create "*wokwi-doctor*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize "Wokwi setup\n\n" 'face 'bold))

        (insert (wokwi--doctor-line
                 cli "wokwi-cli" (if cli (format "%s" cli) "not found on PATH")
                 "curl -L https://wokwi.com/ci/install.sh | sh"))

        (insert (wokwi--doctor-line
                 token "API token"
                 (if token
                     (format "found via %s"
                             (wokwi--token-source-description (cdr token)))
                   "not configured")
                 "M-x wokwi-set-token   (get one at https://wokwi.com/dashboard/ci)"))

        (let ((svg (and (display-graphic-p) (image-type-available-p 'svg))))
          (insert (wokwi--doctor-line
                   svg "Circuit view"
                   (cond ((not (display-graphic-p)) "needs a graphical frame")
                         ((not (image-type-available-p 'svg)) "this Emacs cannot render SVG")
                         (t "SVG rendering available"))
                   "Everything except M-x wokwi-canvas still works without it")))

        (let ((catalog (ignore-errors (wokwi-elements-version))))
          (insert (wokwi--doctor-line
                   catalog "Part catalog"
                   (if catalog
                       (format "@wokwi/elements %s, %d parts"
                               catalog (length (wokwi-elements-types)))
                     "wokwi-elements.json is missing")
                   "Your package recipe must include wokwi-elements.json in :files")))

        (insert "\n")
        (if (not root)
            (insert (wokwi--doctor-line
                     nil "Project" "no wokwi.toml in this directory or its parents"
                     "M-x wokwi-init, or open a file inside a Wokwi project"))
          (insert (wokwi--doctor-line t "Project" (abbreviate-file-name root)))
          (let ((diagram (wokwi-diagram-path root)))
            (insert (wokwi--doctor-line
                     (file-readable-p diagram) "Diagram"
                     (if (file-readable-p diagram)
                         (format "%s, %d parts" wokwi-diagram-file-name
                                 (length (ignore-errors (wokwi-diagram-parts root))))
                       (format "%s not found" wokwi-diagram-file-name))
                     "Create one with wokwi-cli init, or copy from wokwi.com")))
          (let* ((command (ignore-errors (wokwi-build-command root)))
                 (firmware (ignore-errors (or (wokwi-firmware-path root)
                                              (wokwi-elf-path root)))))
            (insert (wokwi--doctor-line
                     command "Build"
                     (or command "no build backend detected")
                     "Set `wokwi-build-command', e.g. in .dir-locals.el"))
            (insert (wokwi--doctor-line
                     (and firmware (file-exists-p firmware)) "Firmware"
                     (if firmware
                         (format "%s%s" (file-relative-name firmware root)
                                 (if (file-exists-p firmware) "" " (not built yet)"))
                       "no firmware configured in wokwi.toml")
                     "M-x wokwi-build"))))
        (goto-char (point-min))
        (special-mode)))
    (display-buffer buffer)
    buffer))


;;;; Simulation processes

(defvar wokwi--simulations (make-hash-table :test #'equal)
  "Map of project root to its serial buffer.")

(defun wokwi--serial-buffer (root &optional create)
  "Return the serial buffer for ROOT, creating it when CREATE is non-nil."
  (let ((buffer (gethash root wokwi--simulations)))
    (cond
     ((buffer-live-p buffer) buffer)
     (create
      (let ((new (generate-new-buffer (format "*wokwi: %s*" (wokwi-project-name root)))))
        (puthash root new wokwi--simulations)
        new))
     (t (remhash root wokwi--simulations) nil))))

(defun wokwi-simulation-live-p (&optional root)
  "Return non-nil when a simulation is running for ROOT."
  (let* ((root (or root (wokwi-project-root)))
         (buffer (and root (wokwi--serial-buffer root))))
    (and buffer (get-buffer-process buffer)
         (process-live-p (get-buffer-process buffer))
         buffer)))

(defun wokwi--simulate-args (root &optional extra)
  "Build the CLI argument list for simulating ROOT, appending EXTRA."
  (let ((args (list "."))
        (elf (wokwi-elf-path root)))
    (when wokwi-interactive (setq args (append args '("--interactive"))))
    (setq args (append args (list "--timeout" (number-to-string wokwi-timeout))))
    ;; Only pass --elf when wokwi.toml does not already point at firmware;
    ;; otherwise the config file is authoritative and the flag is noise.
    (when (and elf (not (wokwi-toml-get 'firmware root)))
      (setq args (append args (list "--elf" (file-relative-name elf root)))))
    (unless (string= wokwi-diagram-file-name "diagram.json")
      (setq args (append args (list "--diagram-file" wokwi-diagram-file-name))))
    (when wokwi-scenario-file
      (setq args (append args (list "--scenario" wokwi-scenario-file))))
    (when wokwi-serial-log-file
      (setq args (append args (list "--serial-log-file" wokwi-serial-log-file))))
    (append args wokwi-extra-cli-args extra)))

(defun wokwi--warn-missing-firmware (root)
  "Message a warning when ROOT's configured firmware does not exist."
  (let ((firmware (or (wokwi-firmware-path root) (wokwi-elf-path root))))
    (when (and firmware (not (file-exists-p firmware)))
      (message "Warning: firmware %s does not exist yet"
               (file-relative-name firmware root)))))

;;;###autoload
(defun wokwi-start (&optional root extra-args)
  "Start a simulation for ROOT without building first.

EXTRA-ARGS, a list of strings, is appended to the command line.  Called
interactively with a prefix argument, prompt for those extra arguments."
  (interactive (list nil (when current-prefix-arg
                           (split-string-and-unquote
                            (read-string "Extra wokwi-cli arguments: ")))))
  (let* ((root (or root (wokwi-root)))
         (program (wokwi--executable)))
    (when (wokwi-simulation-live-p root)
      (user-error "A simulation is already running for %s; use `wokwi-restart'"
                  (wokwi-project-name root)))
    (wokwi--check-token)
    (wokwi--warn-missing-firmware root)
    (let* ((buffer (wokwi--serial-buffer root t))
           (args (wokwi--simulate-args root extra-args))
           (process-environment (wokwi--process-environment)))
      ;; `make-comint-in-buffer' starts the process in the target buffer's
      ;; `default-directory', not the caller's, so it has to be set there.
      (with-current-buffer buffer
        (setq default-directory root))
      (apply #'make-comint-in-buffer "wokwi" buffer program nil args)
      (with-current-buffer buffer
        (wokwi-serial-mode)
        (setq default-directory root)
        (setq wokwi--root root))
      (display-buffer buffer wokwi-display-buffer-action)
      buffer)))

;;;###autoload
(defun wokwi-simulate (&optional root)
  "Build the firmware for ROOT and start the simulation when it succeeds."
  (interactive)
  (require 'wokwi-build)
  (let ((root (or root (wokwi-root))))
    (when (wokwi-simulation-live-p root)
      (wokwi-stop root))
    (wokwi-build root (lambda (success)
                        (if success
                            (wokwi-start root)
                          (message "Wokwi: build failed, simulation not started"))))))

;;;###autoload
(defun wokwi-stop (&optional root force)
  "Stop the simulation for ROOT.

Interrupts the process so the CLI can shut down cleanly.  With a prefix
argument, or when FORCE is non-nil, kill it outright."
  (interactive (list nil current-prefix-arg))
  (let* ((root (or root (wokwi-root)))
         (buffer (wokwi-simulation-live-p root)))
    (if (not buffer)
        (message "Wokwi: no simulation running for %s" (wokwi-project-name root))
      (let ((process (get-buffer-process buffer)))
        (if force (kill-process process) (interrupt-process process))
        (message "Wokwi: %s simulation" (if force "killed" "stopping"))))))

;;;###autoload
(defun wokwi-restart (&optional root)
  "Stop, rebuild and restart the simulation for ROOT."
  (interactive)
  (let ((root (or root (wokwi-root))))
    (when (wokwi-simulation-live-p root)
      (wokwi-stop root)
      ;; Give the CLI a moment to release the buffer's process slot.
      (let ((process (get-buffer-process (wokwi--serial-buffer root))))
        (when process (ignore-errors (accept-process-output process 2)))))
    (wokwi-simulate root)))

;;;###autoload
(defun wokwi-serial-buffer (&optional root)
  "Switch to the serial buffer for ROOT."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (buffer (wokwi--serial-buffer root)))
    (if buffer
        (pop-to-buffer buffer wokwi-display-buffer-action)
      (user-error "No serial buffer for %s yet" (wokwi-project-name root)))))


;;;; The serial buffer

(defvar wokwi-serial-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-k") #'wokwi-serial-send-key)
    (define-key map (kbd "C-c C-l") #'wokwi-serial-clear)
    (define-key map (kbd "C-c C-q") #'wokwi-stop)
    (define-key map (kbd "C-c C-r") #'wokwi-restart)
    map)
  "Keymap for `wokwi-serial-mode'.")

(defun wokwi--serial-kill-query ()
  "Ask before killing a serial buffer whose simulation is still running."
  (or (not wokwi-confirm-kill-simulation)
      (not (process-live-p (get-buffer-process (current-buffer))))
      (yes-or-no-p "Simulation is still running; stop it and kill this buffer? ")))

(define-derived-mode wokwi-serial-mode comint-mode "Wokwi-Serial"
  "Major mode for the serial console of a running Wokwi simulation.

Text typed at the prompt is sent to the simulated device's serial input,
provided `wokwi-interactive' was non-nil when the simulation started.

\\{wokwi-serial-mode-map}"
  (setq-local comint-prompt-read-only nil)
  (setq-local comint-process-echoes nil)
  ;; The CLI emits ANSI colour for its status lines and passes device
  ;; output through verbatim, which may also be coloured.
  (add-hook 'comint-output-filter-functions #'ansi-color-process-output nil t)
  (add-hook 'kill-buffer-query-functions #'wokwi--serial-kill-query nil t))

(defun wokwi-serial-send-key (key)
  "Send the raw characters of KEY to the simulated serial port.

Useful for firmware that reads single keystrokes, where the newline
`comint' appends to submitted lines would be wrong."
  (interactive "kSend key: ")
  (let ((process (get-buffer-process (current-buffer))))
    (unless process (user-error "No simulation running in this buffer"))
    (process-send-string process key)
    (message "Wokwi: sent %s" (key-description key))))

(defun wokwi-serial-clear ()
  "Erase the serial buffer, keeping the process running."
  (interactive)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (when-let* ((process (get-buffer-process (current-buffer))))
      (comint-output-filter process ""))))


;;;; Linting
;;
;; `wokwi-cli lint' reports problems by part id rather than by file and
;; line.  The filter below resolves each id back to its line in
;; diagram.json and rewrites the message into the GNU `file:line: type:'
;; form, so `next-error' and C-x ` work as they do for a compiler.

(defconst wokwi--lint-message-re
  "^\\(?:\\([^][:space:]]\\) \\)?\\[\\([a-z][a-z0-9-]*\\)\\][ \t]+\\(.+\\)$"
  "Match one diagnostic line of `wokwi-cli lint' output.
Group 1 is the severity glyph, 2 the rule name, 3 the message.")

(defun wokwi--lint-severity (glyph)
  "Return a GNU-style severity keyword for the lint GLYPH."
  (pcase glyph
    ((or "✗" "×" "x" "E") "error")
    ((or "⚠" "!" "W") "warning")
    (_ "info")))

(defun wokwi--diagram-part-line (id &optional root)
  "Return the 1-based line in ROOT's diagram where part ID is defined."
  (let ((file (wokwi-diagram-path root)))
    (when (and id (file-readable-p file))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (when (re-search-forward
               (format "\"id\"[ \t]*:[ \t]*\"%s\"" (regexp-quote id)) nil t)
          (line-number-at-pos (match-beginning 0)))))))

(defun wokwi--lint-part-id (message ids)
  "Return the part id MESSAGE refers to, choosing among known IDS."
  (or (and (string-match "(\\([^()]+\\))[ \t]*\\'" message)
           (car (member (match-string 1 message) ids)))
      (let ((start 0) (found nil))
        (while (and (not found)
                    (string-match "\"\\([^\"]+\\)\"" message start))
          (setq start (match-end 0))
          (setq found (car (member (match-string 1 message) ids))))
        found)))

(defvar-local wokwi--lint-part-ids nil
  "Part ids of the linted diagram, cached for the output filter.")

(defun wokwi--lint-filter ()
  "Rewrite lint diagnostics in the current compilation buffer region.
Intended for `compilation-filter-hook'."
  (let ((root wokwi--root)
        (ids wokwi--lint-part-ids)
        (inhibit-read-only t)
        (end (point)))
    (save-excursion
      (goto-char compilation-filter-start)
      (forward-line 0)
      (while (and (< (point) end) (search-forward "\n" end t))
        (save-excursion
          (forward-line -1)
          (when (looking-at wokwi--lint-message-re)
            (let* ((severity (wokwi--lint-severity (match-string 1)))
                   (rule (match-string 2))
                   (message (match-string 3))
                   (line (wokwi--diagram-part-line (wokwi--lint-part-id message ids) root)))
              (replace-match
               (format "%s:%d:1: %s: [%s] %s"
                       wokwi-diagram-file-name (or line 1) severity rule message)
               t t))))))))

(define-derived-mode wokwi-lint-mode compilation-mode "Wokwi-Lint"
  "Compilation mode for `wokwi-cli lint' output."
  (add-hook 'compilation-filter-hook #'wokwi--lint-filter nil t))

;;;###autoload
(defun wokwi-lint (&optional root)
  "Lint ROOT's circuit diagram, with results in a `compilation-mode' buffer.

Diagnostics are rewritten to point at the offending part's line in
`diagram.json', so \\[next-error] jumps straight to it."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (program (wokwi--executable))
         (ids (wokwi-part-ids root))
         (default-directory root)
         (compilation-environment (wokwi--process-environment))
         (buffer (compilation-start
                  (mapconcat #'shell-quote-argument
                             (list program "lint" wokwi-diagram-file-name) " ")
                  #'wokwi-lint-mode
                  (lambda (_) (format "*wokwi-lint: %s*" (wokwi-project-name root))))))
    (with-current-buffer buffer
      (setq wokwi--root root)
      (setq wokwi--lint-part-ids ids))
    buffer))


;;;; Screenshots
;;
;; This Emacs has no xwidget support in many builds, so the graphical
;; circuit cannot be embedded live.  Rendering a part to a PNG at a given
;; simulated time is the next best thing, and works in any GUI Emacs.

(defun wokwi--screenshot-file (root)
  "Return the path screenshots for ROOT are written to."
  (wokwi-expand ".wokwi-screenshot.png" root))

(defun wokwi--display-screenshot (file)
  "Show the screenshot FILE, reusing and reverting an existing buffer."
  (unless (display-graphic-p)
    (user-error "Screenshots need a graphical Emacs; the image is at %s" file))
  (let ((buffer (find-buffer-visiting file)))
    (if buffer
        (with-current-buffer buffer
          (let ((revert-without-query (list ".*")))
            (revert-buffer t t t)))
      (setq buffer (find-file-noselect file)))
    (display-buffer buffer)
    buffer))

;;;###autoload
(defun wokwi-screenshot (&optional part time root)
  "Render PART of ROOT's circuit at TIME milliseconds into an image buffer.

PART defaults to the board, TIME to `wokwi-screenshot-time'.  This runs
its own short simulation and is independent of any interactive session
already running."
  (interactive
   (let* ((root (wokwi-root))
          (ids (wokwi-part-ids root))
          (default (or (alist-get 'id (wokwi-board-part root)) (car ids))))
     (list (completing-read (format-prompt "Screenshot part" default) ids nil nil nil nil default)
           (if current-prefix-arg
               (read-number "At simulated time (ms): " wokwi-screenshot-time)
             wokwi-screenshot-time)
           root)))
  (let* ((root (or root (wokwi-root)))
         (part (or part (alist-get 'id (wokwi-board-part root))
                   (user-error "No part to screenshot; is %s empty?" wokwi-diagram-file-name)))
         (time (or time wokwi-screenshot-time))
         (file (wokwi--screenshot-file root))
         (program (wokwi--executable))
         (process-environment (wokwi--process-environment))
         (default-directory root)
         (log (generate-new-buffer " *wokwi-screenshot*")))
    (wokwi--check-token)
    (message "Wokwi: rendering %s at %d ms..." part time)
    (make-process
     :name "wokwi-screenshot"
     :buffer log
     :noquery t
     :command (list program "." "--quiet"
                    "--screenshot-part" part
                    "--screenshot-time" (number-to-string time)
                    "--screenshot-file" file
                    "--timeout" (number-to-string (+ time 10000)))
     :sentinel
     (lambda (process _event)
       (unless (process-live-p process)
         (let ((status (process-exit-status process)))
           (if (and (file-exists-p file) (memq status '(0 42)))
               (progn (wokwi--display-screenshot file)
                      (kill-buffer log)
                      (message "Wokwi: screenshot of %s at %d ms" part time))
             (message "Wokwi: screenshot failed (exit %s); see %s"
                      status (buffer-name log))
             (display-buffer log))))))))


;;;; Scenarios

;;;###autoload
(defun wokwi-run-scenario (file &optional root)
  "Run the automation scenario FILE against ROOT's project.

Scenarios drive the simulation non-interactively and assert on serial
output and pin states; the run appears in a `compilation-mode' buffer so
a failure is navigable like any other build error."
  (interactive
   (let ((root (wokwi-root)))
     (list (read-file-name "Scenario file: " root
                           (and wokwi-scenario-file (wokwi-expand wokwi-scenario-file root))
                           t nil
                           (lambda (f) (or (file-directory-p f)
                                           (string-match-p "\\.ya?ml\\'" f))))
           root)))
  (let* ((root (or root (wokwi-root)))
         (program (wokwi--executable))
         (default-directory root)
         (compilation-environment (wokwi--process-environment)))
    (wokwi--check-token)
    (compilation-start
     (mapconcat #'shell-quote-argument
                (list program "." "--scenario" (file-relative-name file root)
                      "--timeout" (number-to-string wokwi-timeout))
                " ")
     nil
     (lambda (_) (format "*wokwi-scenario: %s*" (wokwi-project-name root))))))


;;;; Project scaffolding

;;;###autoload
(defun wokwi-init (directory)
  "Initialise a new Wokwi project in DIRECTORY.

The CLI asks which board to use, so this runs in a `term'-style buffer
where those prompts can be answered."
  (interactive "DInitialise Wokwi project in: ")
  (let* ((program (wokwi--executable))
         (directory (file-name-as-directory (expand-file-name directory)))
         (process-environment (wokwi--process-environment))
         (default-directory (progn (make-directory directory t) directory))
         (buffer (get-buffer-create (format "*wokwi-init: %s*"
                                            (file-name-nondirectory
                                             (directory-file-name directory))))))
    (with-current-buffer buffer (setq default-directory directory))
    (apply #'make-comint-in-buffer "wokwi-init" buffer program nil (list "init" "."))
    (with-current-buffer buffer
      (wokwi-serial-mode)
      (setq default-directory directory)
      (setq wokwi--root directory))
    (pop-to-buffer buffer)))


;;;; Minor mode

(defun wokwi--after-save ()
  "Restart a running simulation after a save, when configured to."
  (when (and wokwi-restart-on-save (wokwi-simulation-live-p))
    (wokwi-restart (wokwi-project-root))))

(defvar wokwi-command-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "b") #'wokwi-build)
    (define-key map (kbd "s") #'wokwi-simulate)
    (define-key map (kbd "S") #'wokwi-start)
    (define-key map (kbd "r") #'wokwi-restart)
    (define-key map (kbd "k") #'wokwi-stop)
    (define-key map (kbd "c") #'wokwi-serial-buffer)
    (define-key map (kbd "l") #'wokwi-lint)
    (define-key map (kbd "d") #'wokwi-find-diagram)
    (define-key map (kbd "t") #'wokwi-find-config)
    (define-key map (kbd "L") #'wokwi-list-parts)
    (define-key map (kbd "a") #'wokwi-add-part)
    (define-key map (kbd "v") #'wokwi-canvas)
    (define-key map (kbd "p") #'wokwi-screenshot)
    (define-key map (kbd "w") #'wokwi-browse)
    (define-key map (kbd "y") #'wokwi-copy-diagram)
    (define-key map (kbd "Y") #'wokwi-paste-diagram)
    (define-key map (kbd "n") #'wokwi-run-scenario)
    (define-key map (kbd "g") #'wokwi-debug)
    (define-key map (kbd "?") #'wokwi-doctor)
    (define-key map (kbd "T") #'wokwi-set-token)
    (define-key map (kbd "m") #'wokwi-menu)
    map)
  "Keymap for Wokwi commands, bound behind a prefix by `wokwi-mode'.")

(defcustom wokwi-keymap-prefix "C-c C-w"
  "Prefix key sequence for `wokwi-command-map' in `wokwi-mode' buffers."
  :type 'key-sequence)

(defvar wokwi-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd wokwi-keymap-prefix) wokwi-command-map)
    map)
  "Keymap for `wokwi-mode'.")

(easy-menu-define wokwi-mode-menu wokwi-mode-map
  "Menu for `wokwi-mode'."
  '("Wokwi"
    ["Build firmware" wokwi-build t]
    ["Build and simulate" wokwi-simulate t]
    ["Start simulation" wokwi-start t]
    ["Restart simulation" wokwi-restart t]
    ["Stop simulation" wokwi-stop t]
    ["Serial console" wokwi-serial-buffer t]
    "---"
    ["Live circuit view" wokwi-canvas (display-graphic-p)]
    ["Lint diagram" wokwi-lint t]
    ["List parts" wokwi-list-parts t]
    ["Add part" wokwi-add-part t]
    ["Screenshot a part" wokwi-screenshot (display-graphic-p)]
    "---"
    ["Edit diagram.json" wokwi-find-diagram t]
    ["Edit wokwi.toml" wokwi-find-config t]
    ["Open circuit in browser" wokwi-browse t]
    ["Copy diagram to clipboard" wokwi-copy-diagram t]
    ["Replace diagram from clipboard" wokwi-paste-diagram t]
    "---"
    ["Run scenario" wokwi-run-scenario t]
    ["Debug with GDB" wokwi-debug t]
    "---"
    ["Set API token" wokwi-set-token t]
    ["Check setup" wokwi-doctor t]))

;;;###autoload
(define-minor-mode wokwi-mode
  "Minor mode adding Wokwi simulator commands to a buffer.

\\{wokwi-mode-map}"
  :lighter " Wokwi"
  :keymap wokwi-mode-map
  (if wokwi-mode
      (add-hook 'after-save-hook #'wokwi--after-save nil t)
    (remove-hook 'after-save-hook #'wokwi--after-save t)))

(defun wokwi--turn-on-mode ()
  "Enable `wokwi-mode' in file buffers belonging to a Wokwi project."
  (when (and buffer-file-name (wokwi-project-root))
    (wokwi-mode 1)))

;;;###autoload
(define-globalized-minor-mode wokwi-global-mode wokwi-mode wokwi--turn-on-mode
  :group 'wokwi)


;;;; Entry points defined in the companion files

(declare-function wokwi-build "wokwi-build" (&optional root callback))
(declare-function wokwi-describe-build "wokwi-build" (&optional root))
(declare-function wokwi-find-diagram "wokwi-diagram" (&optional root))
(declare-function wokwi-find-config "wokwi-diagram" (&optional root))
(declare-function wokwi-list-parts "wokwi-diagram" (&optional root))
(declare-function wokwi-add-part "wokwi-diagram" (type id &optional root))
(declare-function wokwi-browse "wokwi-diagram" (&optional root))
(declare-function wokwi-copy-diagram "wokwi-diagram" (&optional root))
(declare-function wokwi-paste-diagram "wokwi-diagram" (&optional root))
(declare-function wokwi-canvas "wokwi-canvas" (&optional root))
(declare-function wokwi-debug "wokwi-debug" (&optional root))
(declare-function wokwi-menu "wokwi-transient" ())

;;;###autoload (autoload 'wokwi-build "wokwi-build" nil t)
;;;###autoload (autoload 'wokwi-describe-build "wokwi-build" nil t)
;;;###autoload (autoload 'wokwi-find-diagram "wokwi-diagram" nil t)
;;;###autoload (autoload 'wokwi-find-config "wokwi-diagram" nil t)
;;;###autoload (autoload 'wokwi-list-parts "wokwi-diagram" nil t)
;;;###autoload (autoload 'wokwi-add-part "wokwi-diagram" nil t)
;;;###autoload (autoload 'wokwi-browse "wokwi-diagram" nil t)
;;;###autoload (autoload 'wokwi-copy-diagram "wokwi-diagram" nil t)
;;;###autoload (autoload 'wokwi-paste-diagram "wokwi-diagram" nil t)
;;;###autoload (autoload 'wokwi-canvas "wokwi-canvas" nil t)
;;;###autoload (autoload 'wokwi-debug "wokwi-debug" nil t)
;;;###autoload (autoload 'wokwi-menu "wokwi-transient" nil t)

(provide 'wokwi)

;; Load the rest of the package.  These files each require `wokwi', so the
;; requires must come after the `provide' above or they would recurse.
;;
;; Doing this eagerly means a plain (require 'wokwi) gives you every
;; command, which is what someone adding this directory to `load-path'
;; reasonably expects.  The autoload cookies above still serve installs
;; through package.el, where commands resolve before this file is loaded.
(require 'wokwi-elements)
(require 'wokwi-build)
(require 'wokwi-diagram)
(require 'wokwi-mcp)
(require 'wokwi-canvas)
(require 'wokwi-debug)
(require 'wokwi-transient)

;;; wokwi.el ends here
