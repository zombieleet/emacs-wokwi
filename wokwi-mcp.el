;;; wokwi-mcp.el --- Live simulation control over the Wokwi MCP server  -*- lexical-binding: t; -*-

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

;; `wokwi-cli mcp' runs a JSON-RPC server on stdio that exposes a live
;; simulation: start and stop it, read pin states, drive controls such as
;; buttons and potentiometers, grab display framebuffers, and read or write
;; the serial port.  That is considerably more than the plain CLI offers,
;; and it is what `wokwi-canvas' uses to animate a circuit.
;;
;; This file is the transport and a thin typed layer over the server's
;; tools.  Everything is asynchronous and callback-based; a synchronous
;; helper exists for the few places where blocking is acceptable.
;;
;; One connection is kept per project root.  The server holds exactly one
;; simulation, so starting a second one for the same project replaces the
;; first.
;;
;; The MCP server is marked experimental by the Wokwi CLI, so
;; `wokwi-mcp-available-p' should gate any optional use of it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'wokwi)

(defcustom wokwi-mcp-timeout 20
  "Seconds to wait for a reply from the MCP server before giving up."
  :type 'number
  :group 'wokwi)

(defcustom wokwi-mcp-startup-timeout 30
  "Seconds to wait for `wokwi_start_simulation' to connect to the API."
  :type 'number
  :group 'wokwi)

(cl-defstruct (wokwi-mcp-connection (:constructor wokwi-mcp--make-connection)
                                    (:copier nil))
  "State of one MCP server connection."
  root
  process
  (next-id 1)
  (pending (make-hash-table :test #'eql))
  (partial "")
  (state 'starting)
  (log nil)
  (on-ready nil))

(defvar wokwi-mcp--connections (make-hash-table :test #'equal)
  "Map of project root to its `wokwi-mcp-connection'.")

(define-error 'wokwi-mcp-error "Wokwi MCP error")


;;;; Transport

(defun wokwi-mcp--send (connection message)
  "Write MESSAGE, a JSON-RPC object, to CONNECTION's process."
  (let ((process (wokwi-mcp-connection-process connection)))
    (unless (process-live-p process)
      (signal 'wokwi-mcp-error (list "MCP server is not running")))
    (process-send-string process (concat (json-serialize message) "\n"))))

(defun wokwi-mcp--settle (connection id result error)
  "Invoke and drop the pending handler for ID on CONNECTION."
  (let* ((pending (wokwi-mcp-connection-pending connection))
         (entry (gethash id pending)))
    (when entry
      (remhash id pending)
      (when (timerp (car entry)) (cancel-timer (car entry)))
      (when (cdr entry)
        ;; Never let a callback error take down the process filter.
        (condition-case err (funcall (cdr entry) result error)
          (error (message "Wokwi MCP: handler error: %s" (error-message-string err))))))))

(defun wokwi-mcp--handle-message (connection message)
  "Dispatch one decoded JSON-RPC MESSAGE from CONNECTION."
  (let ((id (gethash "id" message)))
    (cond
     ((null id) nil)                    ; a notification; nothing to route
     ((gethash "error" message)
      (let ((err (gethash "error" message)))
        (wokwi-mcp--settle connection id nil
                           (or (gethash "message" err) "unknown error"))))
     (t (wokwi-mcp--settle connection id (gethash "result" message) nil)))))

(defun wokwi-mcp--filter (process output)
  "Accumulate OUTPUT from PROCESS and dispatch complete JSON-RPC lines.

The server interleaves human-readable status lines with protocol
messages, so anything that does not parse as JSON is kept in a log buffer
rather than treated as an error."
  (when-let* ((connection (process-get process 'wokwi-mcp-connection)))
    (let* ((text (concat (wokwi-mcp-connection-partial connection) output))
           (lines (split-string text "\n")))
      ;; The final element is whatever arrived without a trailing newline.
      (setf (wokwi-mcp-connection-partial connection) (car (last lines)))
      (dolist (line (butlast lines))
        (let ((line (string-trim line)))
          (unless (string-empty-p line)
            (if (string-prefix-p "{" line)
                (condition-case nil
                    (wokwi-mcp--handle-message
                     connection
                     (json-parse-string line :object-type 'hash-table
                                        :array-type 'list
                                        :null-object nil :false-object nil))
                  (json-parse-error (wokwi-mcp--log connection line)))
              (wokwi-mcp--log connection line))))))))

(defun wokwi-mcp--log (connection line)
  "Record a non-protocol LINE from CONNECTION for diagnostics."
  (push line (wokwi-mcp-connection-log connection))
  (let ((log (wokwi-mcp-connection-log connection)))
    (when (> (length log) 200)
      (setf (wokwi-mcp-connection-log connection) (seq-take log 200)))))

(defun wokwi-mcp--sentinel (process _event)
  "Fail every outstanding request when PROCESS dies."
  (unless (process-live-p process)
    (when-let* ((connection (process-get process 'wokwi-mcp-connection)))
      (setf (wokwi-mcp-connection-state connection) 'dead)
      (let ((pending (wokwi-mcp-connection-pending connection))
            (reason (wokwi-mcp--failure-reason connection)))
        (dolist (id (hash-table-keys pending))
          (wokwi-mcp--settle connection id nil reason)))
      (remhash (wokwi-mcp-connection-root connection) wokwi-mcp--connections))))

(defun wokwi-mcp--failure-reason (connection)
  "Return a readable reason the CONNECTION's server stopped."
  (let ((log (seq-take (wokwi-mcp-connection-log connection) 8)))
    (if log
        (concat "MCP server exited: " (string-join (nreverse log) "; "))
      "MCP server exited")))

(defun wokwi-mcp--request (connection method params callback &optional timeout)
  "Send METHOD with PARAMS on CONNECTION, invoking CALLBACK with (RESULT ERROR).
TIMEOUT overrides `wokwi-mcp-timeout'."
  (let* ((id (cl-incf (wokwi-mcp-connection-next-id connection)))
         (timer (run-at-time (or timeout wokwi-mcp-timeout) nil
                             (lambda ()
                               (wokwi-mcp--settle connection id nil
                                                  (format "timed out after %ss"
                                                          (or timeout wokwi-mcp-timeout)))))))
    (puthash id (cons timer callback) (wokwi-mcp-connection-pending connection))
    (condition-case err
        (wokwi-mcp--send connection
                         `(:jsonrpc "2.0" :id ,id :method ,method
                                    :params ,(or params (make-hash-table))))
      (error (wokwi-mcp--settle connection id nil (error-message-string err))))
    id))


;;;; Connection lifecycle

(defun wokwi-mcp-available-p ()
  "Return non-nil when the CLI on PATH provides the MCP server."
  (and (executable-find wokwi-cli-program) t))

(defun wokwi-mcp-connection (&optional root)
  "Return the live MCP connection for ROOT, or nil."
  (let* ((root (or root (wokwi-project-root)))
         (connection (and root (gethash root wokwi-mcp--connections))))
    (when (and connection (process-live-p (wokwi-mcp-connection-process connection)))
      connection)))

(defun wokwi-mcp-live-p (&optional root)
  "Return non-nil when ROOT has a ready MCP connection."
  (when-let* ((connection (wokwi-mcp-connection root)))
    (eq (wokwi-mcp-connection-state connection) 'ready)))

(defun wokwi-mcp-connect (root callback)
  "Ensure an initialised MCP connection for ROOT, then call CALLBACK.

CALLBACK receives (CONNECTION ERROR); exactly one is non-nil.  Reuses an
existing connection, and queues onto an in-flight handshake rather than
starting a second server."
  (let ((existing (wokwi-mcp-connection root)))
    (cond
     ((and existing (eq (wokwi-mcp-connection-state existing) 'ready))
      (funcall callback existing nil))
     (existing
      (push callback (wokwi-mcp-connection-on-ready existing)))
     (t (wokwi-mcp--spawn root callback)))))

(defun wokwi-mcp--spawn (root callback)
  "Start an MCP server for ROOT and initialise it, then call CALLBACK."
  (let* ((program (wokwi--executable))
         (process-environment (wokwi--process-environment))
         (default-directory root)
         (connection (wokwi-mcp--make-connection :root root)))
    (setf (wokwi-mcp-connection-on-ready connection) (list callback))
    (let ((process (make-process
                    :name (format "wokwi-mcp[%s]" (wokwi-project-name root))
                    :command (list program "mcp" "." "-q")
                    :noquery t
                    :connection-type 'pipe
                    :coding 'utf-8-unix
                    :filter #'wokwi-mcp--filter
                    :sentinel #'wokwi-mcp--sentinel)))
      (process-put process 'wokwi-mcp-connection connection)
      (setf (wokwi-mcp-connection-process connection) process)
      (puthash root connection wokwi-mcp--connections)
      (wokwi-mcp--request
       connection "initialize"
       `(:protocolVersion "2024-11-05"
                          :capabilities ,(make-hash-table)
                          :clientInfo (:name "emacs-wokwi" :version "0.1.0"))
       (lambda (_result error)
         (if error
             (wokwi-mcp--resolve-ready connection nil error)
           (condition-case err
               (progn
                 (wokwi-mcp--send connection '(:jsonrpc "2.0" :method "notifications/initialized"))
                 (setf (wokwi-mcp-connection-state connection) 'ready)
                 (wokwi-mcp--resolve-ready connection connection nil))
             (error (wokwi-mcp--resolve-ready connection nil (error-message-string err))))))))
    connection))

(defun wokwi-mcp--resolve-ready (connection value error)
  "Invoke every queued handshake callback on CONNECTION with VALUE and ERROR."
  (let ((callbacks (nreverse (wokwi-mcp-connection-on-ready connection))))
    (setf (wokwi-mcp-connection-on-ready connection) nil)
    (unless value
      (setf (wokwi-mcp-connection-state connection) 'dead))
    (dolist (callback callbacks)
      (condition-case err (funcall callback value error)
        (error (message "Wokwi MCP: %s" (error-message-string err)))))))

(defun wokwi-mcp-disconnect (&optional root)
  "Shut down the MCP server for ROOT."
  (interactive)
  (let* ((root (or root (wokwi-root)))
         (connection (gethash root wokwi-mcp--connections)))
    (when connection
      (let ((process (wokwi-mcp-connection-process connection)))
        (when (process-live-p process) (delete-process process)))
      (remhash root wokwi-mcp--connections)
      (when (called-interactively-p 'interactive)
        (message "Wokwi: MCP server for %s stopped" (wokwi-project-name root))))))

(defun wokwi-mcp-disconnect-all ()
  "Shut down every MCP server this session started."
  (dolist (root (hash-table-keys wokwi-mcp--connections))
    (wokwi-mcp-disconnect root)))

(add-hook 'kill-emacs-hook #'wokwi-mcp-disconnect-all)


;;;; Tool calls

(defun wokwi-mcp--result-text (result)
  "Return the concatenated text payload of a tools/call RESULT."
  (let ((content (and (hash-table-p result) (gethash "content" result))))
    (mapconcat (lambda (item)
                 (or (and (hash-table-p item) (gethash "text" item)) ""))
               (if (listp content) content nil)
               "")))

(defun wokwi-mcp-call (root tool arguments callback &optional timeout)
  "Call TOOL with ARGUMENTS on ROOT's MCP server.

ARGUMENTS is a plist or hash table.  CALLBACK receives (TEXT ERROR): TEXT
is the tool's textual result, ERROR a string when the call failed.  The
server reports some failures inside a successful response, so a result
beginning with \"Error:\" is surfaced as an error too."
  (wokwi-mcp-connect
   root
   (lambda (connection error)
     (if error
         (funcall callback nil error)
       (wokwi-mcp--request
        connection "tools/call"
        `(:name ,tool :arguments ,(or arguments (make-hash-table)))
        (lambda (result call-error)
          (if call-error
              (funcall callback nil call-error)
            (let ((text (wokwi-mcp--result-text result)))
              (if (string-prefix-p "Error:" text)
                  (funcall callback nil (string-trim (substring text 6)))
                (funcall callback text nil)))))
        timeout)))))

(defun wokwi-mcp-call-sync (root tool arguments &optional timeout)
  "Call TOOL synchronously and return its text, signalling on failure.

Blocks up to TIMEOUT seconds.  Intended for one-off interactive commands;
anything on a timer or in a redisplay path should use `wokwi-mcp-call'."
  (let ((done nil) (value nil) (failure nil)
        (limit (or timeout wokwi-mcp-timeout)))
    (wokwi-mcp-call root tool arguments
                    (lambda (text error)
                      (setq value text failure error done t))
                    limit)
    (with-timeout ((+ limit 5) (signal 'wokwi-mcp-error (list "timed out")))
      (while (not done) (accept-process-output nil 0.05)))
    (when failure (signal 'wokwi-mcp-error (list failure)))
    value))


;;;; Typed wrappers
;;
;; The server answers in prose rather than structured JSON, so each
;; wrapper parses the shape it knows about and hands back Lisp values.

(defun wokwi-mcp-start-simulation (root callback)
  "Start ROOT's simulation.  CALLBACK receives (TEXT ERROR)."
  (wokwi-mcp-call root "wokwi_start_simulation" nil callback wokwi-mcp-startup-timeout))

(defun wokwi-mcp-stop-simulation (root callback)
  "Pause ROOT's simulation.  CALLBACK receives (TEXT ERROR)."
  (wokwi-mcp-call root "wokwi_stop_simulation" nil callback))

(defun wokwi-mcp-resume-simulation (root callback)
  "Resume ROOT's paused simulation.  CALLBACK receives (TEXT ERROR)."
  (wokwi-mcp-call root "wokwi_resume_simulation" nil callback))

(defun wokwi-mcp-restart-simulation (root callback)
  "Restart ROOT's simulation.  CALLBACK receives (TEXT ERROR)."
  (wokwi-mcp-call root "wokwi_restart_simulation" nil callback
                  wokwi-mcp-startup-timeout))

(defun wokwi-mcp-status (root callback)
  "Fetch ROOT's simulation status.

CALLBACK receives (STATUS ERROR) where STATUS is an alist with `running',
`connected' and `nanos'."
  (wokwi-mcp-call
   root "wokwi_get_status" nil
   (lambda (text error)
     (if error
         (funcall callback nil error)
       (condition-case err
           (let ((parsed (json-parse-string text :object-type 'alist
                                            :null-object nil :false-object nil)))
             (funcall callback parsed nil))
         (json-parse-error
          (funcall callback nil (error-message-string err))))))))

(defconst wokwi-mcp--pin-re
  ": \\(true\\|false\\)\\(?: (\\([^)]*\\)V)\\)?"
  "Match the value in a `wokwi_read_pin' reply.")

(defun wokwi-mcp-read-pin (root part pin callback)
  "Read PIN of PART in ROOT.

CALLBACK receives (VALUE ERROR) where VALUE is a cons of the logic level
\(t or nil) and the analog voltage as a number, or nil when the server
reports no voltage."
  (wokwi-mcp-call
   root "wokwi_read_pin" `(:partId ,part :pin ,pin)
   (lambda (text error)
     (cond
      (error (funcall callback nil error))
      ((and text (string-match wokwi-mcp--pin-re text))
       (let* ((level (string= (match-string 1 text) "true"))
              (raw (match-string 2 text))
              (volts (and raw (string-match-p "\\`[-+0-9.]+\\'" raw)
                          (string-to-number raw))))
         (funcall callback (cons level volts) nil)))
      (t (funcall callback nil (format "cannot parse pin reply: %s" text)))))))

(defun wokwi-mcp-set-control (root part control value callback)
  "Set CONTROL of PART in ROOT to VALUE.  CALLBACK receives (TEXT ERROR).

VALUE is a number: 0 or 1 for a button's `pressed' control, a fraction
between 0 and 1 for a potentiometer's `position'."
  (wokwi-mcp-call root "wokwi_set_control"
                  `(:partId ,part :control ,control :value ,value)
                  callback))

(defun wokwi-mcp-read-serial (root clear callback)
  "Read buffered serial output from ROOT, clearing it when CLEAR is non-nil."
  (wokwi-mcp-call root "wokwi_read_serial"
                  `(:clear ,(if clear t :false))
                  callback))

(defun wokwi-mcp-write-serial (root text callback)
  "Write TEXT to ROOT's simulated serial input."
  (wokwi-mcp-call root "wokwi_write_serial" `(:text ,text) callback))

(defconst wokwi-mcp-screenshot-unusable
  (concat "the MCP server truncates screenshots to a 100-character preview; "
          "use `wokwi-screenshot', which renders a full image through the CLI")
  "Why `wokwi-mcp-screenshot' cannot generally return a usable image.")

(defun wokwi-mcp-screenshot (root part callback)
  "Capture PART's framebuffer in ROOT.

CALLBACK receives (PNG ERROR) where PNG is the raw decoded image data.
Only parts with a framebuffer -- LCDs, OLEDs and similar displays -- can
be captured; the board itself has none.

Note that the server truncates its base64 payload to 100 characters and
appends an ellipsis, which is enough for a PNG header but not a whole
image.  A truncated reply is reported as an error rather than handed back
as corrupt image data; `wokwi-screenshot' renders full images by running
the CLI instead."
  (wokwi-mcp-call
   root "wokwi_take_screenshot" `(:partId ,part)
   (lambda (text error)
     (cond
      (error (funcall callback nil error))
      ((and text (string-suffix-p "..." (string-trim text)))
       (funcall callback nil wokwi-mcp-screenshot-unusable))
      ((and text (string-match "base64)?: *\\([A-Za-z0-9+/=]+\\)" text))
       (condition-case err
           (funcall callback (base64-decode-string (match-string 1 text)) nil)
         (error (funcall callback nil (error-message-string err)))))
      (t (funcall callback nil (format "cannot parse screenshot reply: %s" text)))))))

(defun wokwi-mcp-export-vcd (root output-path callback)
  "Write ROOT's logic-analyzer trace to OUTPUT-PATH."
  (wokwi-mcp-call root "wokwi_export_vcd" `(:outputPath ,output-path) callback))

(provide 'wokwi-mcp)

;;; wokwi-mcp.el ends here
