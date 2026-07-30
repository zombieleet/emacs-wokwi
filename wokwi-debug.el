;;; wokwi-debug.el --- GDB debugging of Wokwi simulations  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Victory

;; Author: Victory <osikwemhev@gmail.com>
;; Keywords: tools, hardware, processes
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

;; Wokwi exposes a GDB server when `wokwi.toml' sets `gdbServerPort'.
;; `wokwi-debug' makes sure that key is present, starts the simulation,
;; waits for the port to accept a connection and then launches Emacs's own
;; GDB interface attached to it.
;;
;; The debugger has to match the target's architecture; `wokwi-gdb-program'
;; overrides the guess made by `wokwi-debug--gdb-program'.

;;; Code:

(require 'subr-x)
(require 'wokwi)

(defcustom wokwi-gdb-port 3333
  "TCP port for Wokwi's GDB server."
  :type 'integer
  :group 'wokwi)

(defcustom wokwi-gdb-program nil
  "GDB executable to use.

When nil, a debugger matching the board's architecture is looked for on
PATH; see `wokwi-debug--gdb-program'."
  :type '(choice (const :tag "Detect from the board" nil) string)
  :group 'wokwi)

(defcustom wokwi-gdb-connect-timeout 30
  "Seconds to wait for the simulation's GDB server to accept a connection."
  :type 'number
  :group 'wokwi)

(defconst wokwi-debug--gdb-candidates
  '((xtensa "xtensa-esp32-elf-gdb" "xtensa-esp32s3-elf-gdb" "xtensa-esp-elf-gdb")
    (riscv  "riscv32-esp-elf-gdb" "riscv64-unknown-elf-gdb" "gdb-multiarch")
    (arm    "arm-none-eabi-gdb" "gdb-multiarch")
    (avr    "avr-gdb" "gdb-multiarch")
    (any    "gdb-multiarch" "gdb"))
  "Debuggers to try, in order, for each target architecture.")

(defun wokwi-debug--architecture (&optional root)
  "Return the architecture symbol for ROOT's board."
  (let ((board (or (wokwi-board-type root) "")))
    (cond
     ((string-match-p "\\`esp32-\\(?:c3\\|c6\\|h2\\)" board) 'riscv)
     ((string-match-p "\\`esp32" board) 'xtensa)
     ((string-match-p "\\`\\(?:pi-pico\\|nano-rp2040\\|xiao-rp2040\\|st-nucleo\\|nrf\\)" board) 'arm)
     ((string-match-p "\\`arduino-\\(?:uno\\|nano\\|mega\\)" board) 'avr)
     (t 'any))))

(defun wokwi-debug--gdb-program (&optional root)
  "Return a GDB executable suitable for ROOT, or nil when none is installed."
  (or wokwi-gdb-program
      (let* ((architecture (wokwi-debug--architecture root))
             (candidates (append (cdr (assq architecture wokwi-debug--gdb-candidates))
                                 (cdr (assq 'any wokwi-debug--gdb-candidates)))))
        (seq-find #'executable-find candidates))))

(defun wokwi-debug--port-open-p (port)
  "Return non-nil when something accepts TCP connections on PORT."
  (let ((process (ignore-errors
                   (make-network-process :name "wokwi-gdb-probe"
                                         :host "127.0.0.1" :service port
                                         :nowait nil :noquery t))))
    (when process (delete-process process) t)))

(defun wokwi-debug--wait-for-port (port timeout)
  "Block until PORT accepts connections or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) timeout)))
    (while (and (< (float-time) deadline)
                (not (wokwi-debug--port-open-p port)))
      (sit-for 0.25))
    (wokwi-debug--port-open-p port)))

;;;###autoload
(defun wokwi-debug (&optional root)
  "Debug ROOT's firmware with GDB attached to the Wokwi simulation.

Adds `gdbServerPort' to `wokwi.toml' when it is missing, rebuilds and
starts the simulation, then runs \\[gdb] against the firmware ELF and
connects it to the simulated target."
  (interactive)
  (require 'gdb-mi)
  (let* ((root (or root (wokwi-root)))
         (elf (wokwi-elf-path root))
         (program (wokwi-debug--gdb-program root)))
    (unless elf
      (user-error "No ELF configured; set `elf' in %s so GDB has symbols"
                  wokwi-project-file))
    (unless (file-exists-p elf)
      (user-error "Firmware %s does not exist; build it first"
                  (file-relative-name elf root)))
    (unless program
      (user-error "No suitable GDB found for a %s target; install one or set `wokwi-gdb-program'"
                  (wokwi-debug--architecture root)))
    (let ((port (or (wokwi-toml-get 'gdbServerPort root) wokwi-gdb-port)))
      (when (wokwi--toml-set-key root 'gdbServerPort port)
        (message "Wokwi: enabled the GDB server on port %d in %s" port wokwi-project-file))
      (unless (wokwi-simulation-live-p root)
        (wokwi-start root))
      (message "Wokwi: waiting for the GDB server on port %d..." port)
      (unless (wokwi-debug--wait-for-port port wokwi-gdb-connect-timeout)
        (user-error "The simulation's GDB server did not open port %d within %ss"
                    port wokwi-gdb-connect-timeout))
      (let ((default-directory root))
        (gdb (format "%s -i=mi %s" program (shell-quote-argument elf))))
      ;; `gdb' returns once the session buffer exists; the target has to be
      ;; attached from inside it.
      (run-at-time
       0.5 nil
       (lambda ()
         (when (fboundp 'gud-basic-call)
           (gud-basic-call (format "target remote localhost:%d" port))
           (message "Wokwi: GDB attached on port %d" port)))))))

(provide 'wokwi-debug)

;;; wokwi-debug.el ends here
