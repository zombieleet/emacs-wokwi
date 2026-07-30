;;; wokwi-build.el --- Firmware build backends for wokwi.el  -*- lexical-binding: t; -*-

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

;; Wokwi simulates firmware; it does not build it.  This file works out
;; how a given project should be built and runs that in a
;; `compilation-mode' buffer, so \\[next-error] steps through compiler
;; errors as usual.
;;
;; Backends are tried in the order of `wokwi-build-backends'.  A project
;; with its own Makefile wins, since that is almost always what the author
;; intended; a Makefile is only used when it defines a target that clearly
;; builds, never a target that might launch a simulation and recurse.
;;
;; Set `wokwi-build-command' (usefully, in `.dir-locals.el') to override
;; detection entirely.

;;; Code:

(require 'compile)
(require 'subr-x)
(require 'wokwi)

(defcustom wokwi-build-command nil
  "Shell command that builds this project's firmware.

When nil the backend is detected; see `wokwi-build-backends'.  Most
useful set per project through `.dir-locals.el'."
  :type '(choice (const :tag "Detect automatically" nil) string)
  :group 'wokwi
  :safe #'stringp)

(defcustom wokwi-tinygo-program "tinygo"
  "Name of, or path to, the TinyGo compiler."
  :type 'string
  :group 'wokwi)

(defcustom wokwi-tinygo-target nil
  "TinyGo target for this project.

When nil, the target is derived from the board in `diagram.json' using
`wokwi-tinygo-target-alist'."
  :type '(choice (const :tag "Derive from diagram.json" nil) string)
  :group 'wokwi
  :safe #'stringp)

(defcustom wokwi-arduino-fqbn nil
  "Fully qualified board name for `arduino-cli compile'.

The Arduino backend is skipped when this is nil, since there is no
reliable way to infer an FQBN from a Wokwi diagram."
  :type '(choice (const :tag "Disable the Arduino backend" nil) string)
  :group 'wokwi
  :safe #'stringp)

(defcustom wokwi-build-output "build/firmware.elf"
  "Default firmware path for backends that let us choose one.

Used by the TinyGo backend when neither `wokwi-elf-file' nor `wokwi.toml'
names an output."
  :type 'string
  :group 'wokwi)

(defconst wokwi-tinygo-target-alist
  '(("esp32-devkit-v1"      . "esp32-coreboard-v2")
    ("esp32-devkit-c-v4"    . "esp32-coreboard-v2")
    ("esp32-devkit-v4"      . "esp32-coreboard-v2")
    ("esp32-c3-devkitm-1"   . "esp32c3-generic")
    ("esp32-c3-devkitc-02"  . "esp32c3-generic")
    ("esp32-s3-devkitc-1"   . "esp32s3-generic")
    ("pi-pico"              . "pico")
    ("pi-pico-w"            . "pico-w")
    ("pi-pico2"             . "pico2")
    ("pi-pico2-w"           . "pico2-w")
    ("arduino-uno"          . "arduino")
    ("arduino-mega"         . "arduino-mega2560")
    ("arduino-nano"         . "arduino-nano")
    ("arduino-mkr1000"      . "arduino-mkr1000")
    ("nano-rp2040-connect"  . "nano-rp2040")
    ("xiao-esp32-c3"        . "xiao-esp32c3")
    ("xiao-rp2040"          . "xiao-rp2040"))
  "Map of Wokwi board type, without its prefix, to a TinyGo target.

Boards absent here either have no TinyGo target or an unverified one; set
`wokwi-tinygo-target' explicitly for those.")

(defun wokwi-tinygo-target (&optional root)
  "Return the TinyGo target for ROOT, or nil when it cannot be determined."
  (or wokwi-tinygo-target
      (when-let* ((board (wokwi-board-type root)))
        (cdr (assoc board wokwi-tinygo-target-alist)))))


;;;; Backend detection

(defun wokwi-build--file-p (root &rest names)
  "Return the first of NAMES that exists under ROOT, or nil."
  (seq-find (lambda (name) (file-exists-p (wokwi-expand name root))) names))

(defun wokwi-build--glob (root pattern)
  "Return non-nil when PATTERN matches a file directly under ROOT."
  (and (file-directory-p root)
       (directory-files root nil pattern t)))

(defun wokwi-build--make-targets (root)
  "Return the phony-ish target names defined by ROOT's Makefile."
  (when-let* ((makefile (wokwi-build--file-p root "Makefile" "makefile" "GNUmakefile")))
    (with-temp-buffer
      (insert-file-contents (wokwi-expand makefile root))
      (goto-char (point-min))
      (let ((targets nil))
        (while (re-search-forward "^\\([A-Za-z0-9_.-]+\\)[ \t]*:[^=]" nil t)
          (push (match-string 1) targets))
        (nreverse (delete-dups targets))))))

(defun wokwi-build--make-command (root)
  "Return a make command for ROOT, or nil.

Only a target that plainly builds is used.  A `simulate' or `run' target
would very likely invoke the Wokwi CLI itself, which must not happen from
inside the build step."
  (when-let* ((targets (wokwi-build--make-targets root))
              (target (seq-find (lambda (name) (member name targets))
                                '("build" "firmware" "all"))))
    (format "make %s" target)))

(defun wokwi-build--tinygo-command (root)
  "Return a TinyGo build command for ROOT, or signal when unconfigured."
  (let* ((target (wokwi-tinygo-target root))
         (output (or wokwi-elf-file
                     (wokwi-toml-get 'elf root)
                     wokwi-build-output))
         (directory (file-name-directory output)))
    (unless target
      (user-error
       "Cannot infer a TinyGo target for board %S; set `wokwi-tinygo-target'"
       (or (wokwi-board-type root) "unknown")))
    (concat (when directory (format "mkdir -p %s && " (shell-quote-argument directory)))
            (mapconcat #'shell-quote-argument
                       (list wokwi-tinygo-program "build"
                             (concat "-target=" target)
                             "-o" output ".")
                       " "))))

(defvar wokwi-build-backends
  '((make
     :test (lambda (root) (wokwi-build--make-command root))
     :command wokwi-build--make-command
     :name "Make")
    (platformio
     :test (lambda (root) (wokwi-build--file-p root "platformio.ini"))
     :command (lambda (_root) "pio run")
     :name "PlatformIO")
    (esp-idf
     :test (lambda (root)
             (and (wokwi-build--file-p root "CMakeLists.txt")
                  (or (wokwi-build--file-p root "sdkconfig" "sdkconfig.defaults")
                      (file-directory-p (wokwi-expand "main" root)))))
     :command (lambda (_root) "idf.py build")
     :name "ESP-IDF")
    (tinygo
     :test (lambda (root)
             (and (or (wokwi-build--file-p root "go.mod")
                      (wokwi-build--glob root "\\.go\\'"))
                  (executable-find wokwi-tinygo-program)))
     :command wokwi-build--tinygo-command
     :name "TinyGo")
    (arduino
     :test (lambda (root)
             (and wokwi-arduino-fqbn (wokwi-build--glob root "\\.ino\\'")))
     :command (lambda (_root)
                (format "arduino-cli compile --fqbn %s --output-dir build ."
                        (shell-quote-argument wokwi-arduino-fqbn)))
     :name "Arduino CLI"))
  "Ordered list of (SYMBOL . PLIST) build backends.

Each PLIST has `:test', a predicate on the project root, `:command', a
function returning the shell command, and `:name' for display.")

(defun wokwi-build-backend (&optional root)
  "Return (SYMBOL . PLIST) for the backend that fits ROOT, or nil."
  (let ((root (or root (wokwi-root))))
    (seq-find (lambda (backend)
                (ignore-errors (funcall (plist-get (cdr backend) :test) root)))
              wokwi-build-backends)))

(defun wokwi-build-command (&optional root)
  "Return the shell command that builds ROOT, or nil when none applies."
  (let ((root (or root (wokwi-root))))
    (or wokwi-build-command
        (when-let* ((backend (wokwi-build-backend root)))
          (funcall (plist-get (cdr backend) :command) root)))))

;;;###autoload
(defun wokwi-describe-build (&optional root)
  "Report how ROOT's firmware would be built."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (backend (wokwi-build-backend root))
         (command (wokwi-build-command root)))
    (message "Wokwi: %s -> %s"
             (cond (wokwi-build-command "wokwi-build-command")
                   (backend (plist-get (cdr backend) :name))
                   (t "no build backend"))
             (or command "nothing to run"))))


;;;; Running a build

(defun wokwi-build--buffer-name (root)
  "Return the compilation buffer name for ROOT."
  (format "*wokwi-build: %s*" (wokwi-project-name root)))

;;;###autoload
(defun wokwi-build (&optional root callback)
  "Build ROOT's firmware.

CALLBACK, when given, is called with non-nil on success once the build
finishes.  A project with no detectable backend counts as a success, so
prebuilt firmware still simulates."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (command (wokwi-build-command root)))
    (if (null command)
        (progn
          (when (called-interactively-p 'interactive)
            (message "Wokwi: no build backend detected; using existing firmware"))
          (when callback (funcall callback t))
          nil)
      (let* ((default-directory root)
             (buffer (compilation-start
                      command nil (lambda (_) (wokwi-build--buffer-name root)))))
        (with-current-buffer buffer
          (setq wokwi--root root)
          (when callback
            (let (finish)
              (setq finish
                    (lambda (compilation-buffer message)
                      (remove-hook 'compilation-finish-functions finish t)
                      (funcall callback
                               (and (string-prefix-p "finished" message)
                                    (buffer-live-p compilation-buffer)))))
              (add-hook 'compilation-finish-functions finish nil t))))
        buffer))))

(provide 'wokwi-build)

;;; wokwi-build.el ends here
