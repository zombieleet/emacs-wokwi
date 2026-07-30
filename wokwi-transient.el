;;; wokwi-transient.el --- Transient menu for wokwi.el  -*- lexical-binding: t; -*-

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

;; A `transient' menu gathering the Wokwi commands, bound to
;; \\[wokwi-menu] and to `m' in `wokwi-command-map'.

;;; Code:

(require 'transient)
(require 'wokwi)

(declare-function wokwi-canvas "wokwi-canvas" (&optional root))
(declare-function wokwi-canvas-available-p "wokwi-canvas" ())
(declare-function wokwi-describe-build "wokwi-build" (&optional root))
(declare-function wokwi-mcp-disconnect "wokwi-mcp" (&optional root))

(defun wokwi-transient--status ()
  "Return a one-line description of the current project's state."
  (if-let* ((root (wokwi-project-root)))
      (format "%s  %s"
              (propertize (wokwi-project-name root) 'face 'transient-heading)
              (if (wokwi-simulation-live-p root)
                  (propertize "simulation running" 'face 'success)
                (propertize "stopped" 'face 'shadow)))
    (propertize "no Wokwi project here" 'face 'warning)))

;;;###autoload (autoload 'wokwi-menu "wokwi-transient" nil t)
(transient-define-prefix wokwi-menu ()
  "Run and inspect a Wokwi simulation."
  [:description wokwi-transient--status
   ["Simulate"
    ("s" "Build and simulate" wokwi-simulate)
    ("S" "Start without building" wokwi-start)
    ("r" "Restart" wokwi-restart)
    ("k" "Stop" wokwi-stop)
    ("c" "Serial console" wokwi-serial-buffer)]
   ["Build"
    ("b" "Build firmware" wokwi-build)
    ("B" "Describe build" wokwi-describe-build)
    ("g" "Debug with GDB" wokwi-debug)]]
  [["Circuit"
    ("v" "Live circuit view" wokwi-canvas
     :if (lambda () (and (fboundp 'wokwi-canvas-available-p) (wokwi-canvas-available-p))))
    ("P" "Screenshot a part" wokwi-screenshot :if display-graphic-p)
    ("l" "Lint diagram" wokwi-lint)
    ("L" "List parts" wokwi-list-parts)
    ("a" "Add part" wokwi-add-part)]
   ["Files"
    ("d" "Edit diagram.json" wokwi-find-diagram)
    ("t" "Edit wokwi.toml" wokwi-find-config)
    ("n" "Run scenario" wokwi-run-scenario)]
   ["Web editor"
    ("w" "Open Wokwi in browser" wokwi-browse)
    ("y" "Copy diagram to clipboard" wokwi-copy-diagram)
    ("Y" "Replace diagram from clipboard" wokwi-paste-diagram)]]
  [["Project"
    ("i" "Initialise a new project" wokwi-init)
    ("x" "Disconnect MCP server" wokwi-mcp-disconnect)]
   ["Setup"
    ("?" "Check setup" wokwi-doctor)
    ("T" "Set API token" wokwi-set-token)]])

(provide 'wokwi-transient)

;;; wokwi-transient.el ends here
