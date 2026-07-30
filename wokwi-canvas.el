;;; wokwi-canvas.el --- Native SVG circuit view for Wokwi simulations  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Victory

;; Author: Victory <osikwemhev@gmail.com>
;; Keywords: tools, hardware, multimedia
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

;; Draws a Wokwi circuit as a single SVG image inside an Emacs buffer, and
;; keeps it in step with a running simulation.
;;
;; Parts come from `wokwi-elements' -- the real Wokwi artwork, placed by
;; the coordinates in `diagram.json' -- and wires are routed between actual
;; pin positions.  While a simulation is running, `wokwi-mcp' polls pin
;; states so lit LEDs light up and pin indicators track their logic level.
;; Clicking a pushbutton presses it; clicking a potentiometer sets its
;; position.
;;
;;   M-x wokwi-canvas
;;
;; Emacs must be able to render SVG for this to work; see
;; `wokwi-canvas-available-p'.  Displays such as LCDs and OLEDs are drawn
;; with their static artwork, because the live framebuffer cannot be
;; fetched at full fidelity -- see `wokwi-mcp-screenshot-unusable'.  Use
;; \\[wokwi-screenshot] for a real render of a display.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'wokwi)
(require 'wokwi-elements)
(require 'wokwi-mcp)

(defgroup wokwi-canvas nil
  "Native SVG circuit view for Wokwi."
  :group 'wokwi
  :prefix "wokwi-canvas-")

(defcustom wokwi-canvas-zoom 1.0
  "Scale factor applied to the rendered circuit."
  :type 'number)

(defcustom wokwi-canvas-refresh-interval 0.5
  "Seconds between live state polls.

Each poll costs one request per watched pin, and every request is a round
trip to the Wokwi simulation API, so very small values mostly buy latency
rather than smoothness."
  :type 'number)

(defcustom wokwi-canvas-background "#1b2b34"
  "Background colour of the circuit view."
  :type 'color)

(defcustom wokwi-canvas-show-pin-states t
  "When non-nil, draw a coloured indicator at each connected board pin."
  :type 'boolean)

(defcustom wokwi-canvas-watch-all-pins nil
  "When non-nil, poll every connected pin rather than only stateful parts.

This makes pin indicators track the whole circuit, at the cost of one
request per pin per refresh."
  :type 'boolean)

(defcustom wokwi-canvas-margin 40
  "Blank space in pixels around the circuit."
  :type 'integer)

(defface wokwi-canvas-header
  '((t :inherit mode-line-emphasis))
  "Face for the status line above the circuit.")

;;;; Buffer-local state

(defvar-local wokwi-canvas--layout nil
  "List of plists describing each placed part; see `wokwi-canvas--build-layout'.")

(defvar-local wokwi-canvas--pins nil
  "Hash of \"PART:PIN\" to (X . Y) in circuit coordinates.")

(defvar-local wokwi-canvas--wires nil
  "List of (FROM TO COLOR) pin references to draw.")

(defvar-local wokwi-canvas--bounds nil
  "Circuit bounding box as (X0 Y0 WIDTH HEIGHT).")

(defvar-local wokwi-canvas--state nil
  "Hash of part id to live state: t when lit, pressed or closed.")

(defvar-local wokwi-canvas--pin-values nil
  "Hash of \"PART:PIN\" to the last logic level read.")

(defvar-local wokwi-canvas--timer nil
  "Repeating timer polling the simulation.")

(defvar-local wokwi-canvas--status "not started"
  "Short description of the simulation state, shown in the header.")

(defvar-local wokwi-canvas--inflight 0
  "Number of pin reads awaiting a reply.")

(defvar wokwi-canvas--buffers (make-hash-table :test #'equal)
  "Map of project root to its circuit buffer.")


;;;; Geometry

(defun wokwi-canvas-available-p ()
  "Return non-nil when this Emacs can display the circuit view."
  (and (display-graphic-p) (image-type-available-p 'svg)))

(defun wokwi-canvas--rotate-point (x y width height degrees)
  "Rotate (X . Y) by DEGREES about the centre of a WIDTH by HEIGHT box."
  (pcase (mod (or degrees 0) 360)
    (0 (cons x y))
    (90 (cons (- (/ (+ width height) 2.0) y) (+ (/ (- height width) 2.0) x)))
    (180 (cons (- width x) (- height y)))
    (270 (cons (+ (/ (- width height) 2.0) y) (- (/ (+ width height) 2.0) x)))
    (_ (cons x y))))

(defun wokwi-canvas--part-connected-pins (part-id connections)
  "Return the pin names of PART-ID referenced anywhere in CONNECTIONS."
  (let ((prefix (concat part-id ":")) (pins nil))
    (dolist (connection connections)
      (dolist (endpoint (list (nth 0 connection) (nth 1 connection)))
        (when (and (stringp endpoint) (string-prefix-p prefix endpoint))
          (push (substring endpoint (length prefix)) pins))))
    (nreverse (delete-dups pins))))

(defun wokwi-canvas--build-layout (root)
  "Analyse ROOT's diagram and return (LAYOUT PINS WIRES BOUNDS).

LAYOUT is a list of part plists, PINS a hash of \"PART:PIN\" to absolute
coordinates, WIRES the connections that can actually be drawn, and BOUNDS
the circuit's bounding box."
  (let* ((diagram (or (wokwi-diagram-data root)
                      (user-error "No %s in %s" wokwi-diagram-file-name
                                  (abbreviate-file-name root))))
         (parts (alist-get 'parts diagram))
         (connections (alist-get 'connections diagram))
         (pins (make-hash-table :test #'equal))
         (layout nil)
         (boxes nil))
    (dolist (part parts)
      (let* ((id (alist-get 'id part))
             (type (alist-get 'type part))
             (attrs (alist-get 'attrs part))
             (left (or (alist-get 'left part) 0))
             (top (or (alist-get 'top part) 0))
             (rotate (or (alist-get 'rotate part) 0))
             (variant (wokwi-elements-variant-for type attrs nil))
             (entry (or (wokwi-elements-part type variant)
                        (wokwi-elements-placeholder
                         type (wokwi-canvas--part-connected-pins id connections))))
             (width (plist-get entry :width))
             (height (plist-get entry :height)))
        (push (list :id id :type type :attrs attrs :left left :top top
                    :rotate rotate :width width :height height
                    :placeholder (plist-get entry :placeholder))
              layout)
        (push (list left top (+ left width) (+ top height)) boxes)
        (dolist (pin (plist-get entry :pins))
          (let* ((rotated (wokwi-canvas--rotate-point
                           (nth 1 pin) (nth 2 pin) width height rotate)))
            (puthash (format "%s:%s" id (car pin))
                     (cons (+ left (car rotated)) (+ top (cdr rotated)))
                     pins)))))
    (setq layout (nreverse layout))
    (let ((wires nil))
      (dolist (connection connections)
        (let ((from (nth 0 connection))
              (to (nth 1 connection))
              (color (nth 2 connection)))
          ;; $serialMonitor and friends are virtual endpoints with no
          ;; position; the serial buffer shows that traffic instead.
          (when (and (stringp from) (stringp to)
                     (not (string-prefix-p "$" from))
                     (not (string-prefix-p "$" to))
                     (gethash from pins) (gethash to pins))
            (push (list from to (if (and color (not (string-empty-p color))) color "#95a5a6"))
                  wires))))
      (setq wires (nreverse wires))
      (let* ((margin wokwi-canvas-margin)
             (x0 (- (apply #'min (or (mapcar #'car boxes) '(0))) margin))
             (y0 (- (apply #'min (or (mapcar #'cadr boxes) '(0))) margin))
             (x1 (+ (apply #'max (or (mapcar (lambda (b) (nth 2 b)) boxes) '(100))) margin))
             (y1 (+ (apply #'max (or (mapcar (lambda (b) (nth 3 b)) boxes) '(100))) margin)))
        (list layout pins wires (list x0 y0 (- x1 x0) (- y1 y0)))))))


;;;; Rendering

(defun wokwi-canvas--part-svg (part)
  "Return the SVG fragment placing PART, honouring its live state."
  (let* ((id (plist-get part :id))
         (type (plist-get part :type))
         (attrs (plist-get part :attrs))
         (state (and wokwi-canvas--state (gethash id wokwi-canvas--state)))
         (variant (wokwi-elements-variant-for type attrs state))
         (entry (or (wokwi-elements-part type variant)
                    (wokwi-elements-placeholder type nil)))
         (svg (wokwi-elements-namespace-svg (plist-get entry :svg) id))
         (rotate (plist-get part :rotate))
         (transform (if (and rotate (/= rotate 0))
                        (format "translate(%s,%s) rotate(%s,%s,%s)"
                                (plist-get part :left) (plist-get part :top)
                                rotate
                                (/ (plist-get part :width) 2.0)
                                (/ (plist-get part :height) 2.0))
                      (format "translate(%s,%s)"
                              (plist-get part :left) (plist-get part :top)))))
    (format "<g transform=\"%s\">%s</g>" transform svg)))

(defun wokwi-canvas--wire-svg (wire)
  "Return the SVG path for WIRE, a (FROM TO COLOR) triple."
  (let* ((from (gethash (nth 0 wire) wokwi-canvas--pins))
         (to (gethash (nth 1 wire) wokwi-canvas--pins))
         (color (nth 2 wire)))
    (when (and from to)
      (let* ((x1 (car from)) (y1 (cdr from))
             (x2 (car to)) (y2 (cdr to))
             ;; A gentle S-curve reads better than a straight line when
             ;; parts sit at different heights, and mirrors how Wokwi
             ;; draws its own wires.
             (mx (/ (+ x1 x2) 2.0)))
        (format (concat "<path d=\"M%s,%s C%s,%s %s,%s %s,%s\" stroke=\"%s\" "
                        "stroke-width=\"2.5\" fill=\"none\" stroke-linecap=\"round\" "
                        "opacity=\"0.9\"/>")
                x1 y1 mx y1 mx y2 x2 y2 (wokwi-elements-escape color))))))

(defun wokwi-canvas--pin-indicator-svg ()
  "Return SVG marks showing the logic level of every polled pin."
  (when (and wokwi-canvas-show-pin-states wokwi-canvas--pin-values)
    (mapconcat
     (lambda (key)
       (let ((position (gethash key wokwi-canvas--pins))
             (value (gethash key wokwi-canvas--pin-values)))
         (if (not position)
             ""
           (format (concat "<circle cx=\"%s\" cy=\"%s\" r=\"3.2\" fill=\"%s\" "
                           "stroke=\"#11181c\" stroke-width=\"0.8\"/>")
                   (car position) (cdr position)
                   (if (eq value t) "#f1c40f" "#34495e")))))
     (hash-table-keys wokwi-canvas--pin-values)
     "")))

(defun wokwi-canvas--svg ()
  "Return the complete SVG document for the current buffer's circuit."
  (pcase-let* ((`(,x0 ,y0 ,width ,height) wokwi-canvas--bounds)
               (zoom (max 0.1 wokwi-canvas-zoom)))
    (concat
     (format (concat "<svg xmlns=\"http://www.w3.org/2000/svg\" "
                     "xmlns:xlink=\"http://www.w3.org/1999/xlink\" "
                     "width=\"%d\" height=\"%d\" viewBox=\"%s %s %s %s\">")
             (round (* width zoom)) (round (* height zoom)) x0 y0 width height)
     (format "<rect x=\"%s\" y=\"%s\" width=\"%s\" height=\"%s\" fill=\"%s\"/>"
             x0 y0 width height (wokwi-elements-escape wokwi-canvas-background))
     (mapconcat #'wokwi-canvas--wire-svg wokwi-canvas--wires "")
     (mapconcat #'wokwi-canvas--part-svg wokwi-canvas--layout "")
     (or (wokwi-canvas--pin-indicator-svg) "")
     "</svg>")))

(defun wokwi-canvas--header ()
  "Return the status line shown above the circuit."
  (propertize
   (format " %s  %s  zoom %.0f%%  [s]tart [k]stop [r]estart [g]redraw [+/-]zoom [?]help\n"
           (wokwi-project-name wokwi--root)
           wokwi-canvas--status
           (* 100 wokwi-canvas-zoom))
   'face 'wokwi-canvas-header))

(defun wokwi-canvas--redraw ()
  "Repaint the circuit in the current buffer, preserving point and scroll."
  (let ((inhibit-read-only t)
        (position (point))
        (start (window-start (get-buffer-window (current-buffer)))))
    (erase-buffer)
    (insert (wokwi-canvas--header))
    (insert-image (create-image (wokwi-canvas--svg) 'svg t :scale 1))
    (goto-char (min position (point-max)))
    (when-let* ((window (get-buffer-window (current-buffer))))
      (set-window-start window (min start (point-max)) t))))


;;;; Live state

(defun wokwi-canvas--state-pin (part)
  "Return the pin of PART whose level determines its visual state, or nil."
  (let ((base (replace-regexp-in-string "\\`\\(?:board\\|wokwi\\)-" ""
                                        (plist-get part :type))))
    (pcase base
      ((or "led" "rgb-led") "A")
      ("buzzer" "1")
      (_ nil))))

(defun wokwi-canvas--watched-pins ()
  "Return the list of \"PART:PIN\" keys to poll this refresh."
  (let ((keys nil))
    (dolist (part wokwi-canvas--layout)
      (when-let* ((pin (wokwi-canvas--state-pin part))
                  (key (format "%s:%s" (plist-get part :id) pin)))
        (when (gethash key wokwi-canvas--pins) (push key keys))))
    (when wokwi-canvas-watch-all-pins
      (dolist (wire wokwi-canvas--wires)
        (push (nth 0 wire) keys)
        (push (nth 1 wire) keys)))
    (delete-dups (nreverse keys))))

(defun wokwi-canvas--apply-pin (key level)
  "Record that pin KEY currently reads LEVEL, updating part state."
  (puthash key level wokwi-canvas--pin-values)
  (let ((part-id (car (split-string key ":"))))
    (dolist (part wokwi-canvas--layout)
      (when (and (equal (plist-get part :id) part-id)
                 (wokwi-canvas--state-pin part))
        (puthash part-id level wokwi-canvas--state)))))

(defun wokwi-canvas--poll ()
  "Read every watched pin once and repaint when all replies are in."
  (let ((buffer (current-buffer))
        (root wokwi--root))
    (when (and (buffer-live-p buffer) (wokwi-mcp-live-p root))
      (let ((keys (wokwi-canvas--watched-pins)))
        ;; Skip this tick entirely if the previous one has not drained, so
        ;; a slow link cannot build an unbounded queue of requests.
        (when (and keys (zerop wokwi-canvas--inflight))
          (setq wokwi-canvas--inflight (length keys))
          (dolist (key keys)
            (pcase-let ((`(,part ,pin) (split-string key ":")))
              (wokwi-mcp-read-pin
               root part pin
               (lambda (value _error)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (when value (wokwi-canvas--apply-pin key (car value)))
                     (setq wokwi-canvas--inflight (max 0 (1- wokwi-canvas--inflight)))
                     (when (zerop wokwi-canvas--inflight)
                       (wokwi-canvas--redraw)))))))))))))

(defun wokwi-canvas--start-timer ()
  "Begin polling the simulation for this buffer."
  (wokwi-canvas--stop-timer)
  (let ((buffer (current-buffer)))
    (setq wokwi-canvas--timer
          (run-at-time wokwi-canvas-refresh-interval wokwi-canvas-refresh-interval
                       (lambda ()
                         (if (buffer-live-p buffer)
                             (with-current-buffer buffer (wokwi-canvas--poll))
                           (wokwi-canvas--stop-timer)))))))

(defun wokwi-canvas--stop-timer ()
  "Stop polling for this buffer."
  (when (timerp wokwi-canvas--timer)
    (cancel-timer wokwi-canvas--timer))
  (setq wokwi-canvas--timer nil))

(defun wokwi-canvas--set-status (text &optional redraw)
  "Set the header status to TEXT, repainting when REDRAW is non-nil."
  (setq wokwi-canvas--status text)
  (when redraw (wokwi-canvas--redraw)))


;;;; Commands

(defun wokwi-canvas-start ()
  "Start the simulation behind this circuit view and begin polling."
  (interactive nil wokwi-canvas-mode)
  (let ((buffer (current-buffer))
        (root wokwi--root))
    (wokwi-canvas--set-status "starting..." t)
    (wokwi-mcp-start-simulation
     root
     (lambda (_text error)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (if error
               (wokwi-canvas--set-status (format "failed: %s" error) t)
             (wokwi-canvas--set-status "running" t)
             (wokwi-canvas--start-timer))))))))

(defun wokwi-canvas-stop ()
  "Pause the simulation and stop polling."
  (interactive nil wokwi-canvas-mode)
  (let ((buffer (current-buffer)))
    (wokwi-canvas--stop-timer)
    (wokwi-mcp-stop-simulation
     wokwi--root
     (lambda (_text error)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (wokwi-canvas--set-status (if error (format "failed: %s" error) "paused") t)))))))

(defun wokwi-canvas-restart ()
  "Restart the simulation behind this circuit view."
  (interactive nil wokwi-canvas-mode)
  (let ((buffer (current-buffer)))
    (wokwi-canvas--set-status "restarting..." t)
    (wokwi-mcp-restart-simulation
     wokwi--root
     (lambda (_text error)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (if error
               (wokwi-canvas--set-status (format "failed: %s" error) t)
             (wokwi-canvas--set-status "running" t)
             (wokwi-canvas--start-timer))))))))

(defun wokwi-canvas-redraw ()
  "Re-read `diagram.json' and repaint the circuit."
  (interactive nil wokwi-canvas-mode)
  (wokwi-canvas--reload)
  (wokwi-canvas--redraw)
  (message "Wokwi: circuit reloaded"))

(defun wokwi-canvas-zoom-in ()
  "Enlarge the circuit view."
  (interactive nil wokwi-canvas-mode)
  (setq-local wokwi-canvas-zoom (* wokwi-canvas-zoom 1.2))
  (wokwi-canvas--redraw))

(defun wokwi-canvas-zoom-out ()
  "Shrink the circuit view."
  (interactive nil wokwi-canvas-mode)
  (setq-local wokwi-canvas-zoom (max 0.1 (/ wokwi-canvas-zoom 1.2)))
  (wokwi-canvas--redraw))

(defun wokwi-canvas-zoom-reset ()
  "Restore the default zoom level."
  (interactive nil wokwi-canvas-mode)
  (kill-local-variable 'wokwi-canvas-zoom)
  (wokwi-canvas--redraw))

(defun wokwi-canvas-toggle-all-pins ()
  "Toggle polling of every connected pin."
  (interactive nil wokwi-canvas-mode)
  (setq-local wokwi-canvas-watch-all-pins (not wokwi-canvas-watch-all-pins))
  (message "Wokwi: watching %s"
           (if wokwi-canvas-watch-all-pins "all connected pins" "stateful parts only")))


;;;; Interaction

(defun wokwi-canvas--event-position (event)
  "Return the circuit coordinates (X . Y) of mouse EVENT, or nil."
  (let* ((position (event-start event))
         (offset (posn-object-x-y position)))
    (when offset
      (pcase-let ((`(,x0 ,y0 ,_w ,_h) wokwi-canvas--bounds)
                  (zoom (max 0.1 wokwi-canvas-zoom)))
        (cons (+ x0 (/ (car offset) zoom))
              (+ y0 (/ (cdr offset) zoom)))))))

(defun wokwi-canvas--part-at (x y)
  "Return the topmost part whose box contains (X, Y), or nil."
  (seq-find (lambda (part)
              (let ((left (plist-get part :left))
                    (top (plist-get part :top)))
                (and (<= left x (+ left (plist-get part :width)))
                     (<= top y (+ top (plist-get part :height))))))
            (reverse wokwi-canvas--layout)))

(defun wokwi-canvas--interactive-control (part)
  "Return (CONTROL . KIND) for PART, or nil when it cannot be driven."
  (let ((base (replace-regexp-in-string "\\`\\(?:board\\|wokwi\\)-" ""
                                        (plist-get part :type))))
    (pcase base
      ((or "pushbutton" "pushbutton-6mm") '("pressed" . button))
      ((or "slide-switch" "tilt-switch") '("value" . toggle))
      ((or "potentiometer" "slide-potentiometer") '("position" . range))
      ("analog-joystick" '("xValue" . range))
      (_ nil))))

(defun wokwi-canvas--set-control (part control value)
  "Send VALUE for CONTROL of PART to the simulation."
  (let ((buffer (current-buffer))
        (id (plist-get part :id)))
    (wokwi-mcp-set-control
     wokwi--root id control value
     (lambda (_text error)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (if error
               (message "Wokwi: %s" error)
             (puthash id (and (numberp value) (> value 0)) wokwi-canvas--state)
             (wokwi-canvas--redraw))))))))

(defun wokwi-canvas-click (event)
  "Interact with whatever part EVENT landed on."
  (interactive "e" wokwi-canvas-mode)
  (let ((position (wokwi-canvas--event-position event)))
    (unless position (user-error "Click landed outside the circuit"))
    (let ((part (wokwi-canvas--part-at (car position) (cdr position))))
      (unless part (user-error "No part here"))
      (wokwi-canvas--activate part))))

(defun wokwi-canvas--activate (part)
  "Drive PART if it has a control, otherwise describe it."
  (let ((control (wokwi-canvas--interactive-control part))
        (id (plist-get part :id)))
    (unless (wokwi-mcp-live-p wokwi--root)
      (user-error "Start the simulation first with `s'"))
    (pcase control
      (`(,name . button)
       ;; Wokwi buttons are momentary: press, then release shortly after.
       (wokwi-canvas--set-control part name 1)
       (let ((buffer (current-buffer)))
         (run-at-time 0.25 nil
                      (lambda ()
                        (when (buffer-live-p buffer)
                          (with-current-buffer buffer
                            (wokwi-canvas--set-control part name 0)))))))
      (`(,name . toggle)
       (let ((new (if (gethash id wokwi-canvas--state) 0 1)))
         (wokwi-canvas--set-control part name new)))
      (`(,name . range)
       (let ((value (read-number (format "%s %s (0.0 - 1.0): " id name) 0.5)))
         (wokwi-canvas--set-control part name value)))
      (_ (wokwi-canvas-describe-part part)))))

(defun wokwi-canvas-describe-part (&optional part)
  "Show what is known about PART, or the part at point."
  (interactive nil wokwi-canvas-mode)
  (let ((part (or part (car wokwi-canvas--layout))))
    (unless part (user-error "No parts in this circuit"))
    (let* ((id (plist-get part :id))
           (pins (seq-filter (lambda (key) (string-prefix-p (concat id ":") key))
                             (hash-table-keys wokwi-canvas--pins)))
           (values (mapconcat
                    (lambda (key)
                      (let ((value (gethash key wokwi-canvas--pin-values)))
                        (format "%s=%s" (substring key (1+ (length id)))
                                (cond ((eq value t) "HIGH") ((eq value nil) "?") (t "LOW")))))
                    (seq-take (sort pins #'string<) 12) " ")))
      (message "%s (%s)%s %s" id (plist-get part :type)
               (if (plist-get part :placeholder) " [no artwork]" "")
               values))))

(defun wokwi-canvas-next-part ()
  "Move to the next part and describe it."
  (interactive nil wokwi-canvas-mode)
  (when wokwi-canvas--layout
    (setq wokwi-canvas--layout
          (append (cdr wokwi-canvas--layout) (list (car wokwi-canvas--layout))))
    (wokwi-canvas-describe-part (car (last wokwi-canvas--layout)))))


;;;; Mode

(defvar wokwi-canvas-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "s") #'wokwi-canvas-start)
    (define-key map (kbd "k") #'wokwi-canvas-stop)
    (define-key map (kbd "r") #'wokwi-canvas-restart)
    (define-key map (kbd "g") #'wokwi-canvas-redraw)
    (define-key map (kbd "+") #'wokwi-canvas-zoom-in)
    (define-key map (kbd "=") #'wokwi-canvas-zoom-in)
    (define-key map (kbd "-") #'wokwi-canvas-zoom-out)
    (define-key map (kbd "0") #'wokwi-canvas-zoom-reset)
    (define-key map (kbd "a") #'wokwi-canvas-toggle-all-pins)
    (define-key map (kbd "TAB") #'wokwi-canvas-next-part)
    (define-key map (kbd "d") #'wokwi-canvas-describe-part)
    (define-key map (kbd "c") #'wokwi-serial-buffer)
    (define-key map (kbd "P") #'wokwi-screenshot)
    (define-key map [mouse-1] #'wokwi-canvas-click)
    map)
  "Keymap for `wokwi-canvas-mode'.")

(define-derived-mode wokwi-canvas-mode special-mode "Wokwi-Circuit"
  "Major mode showing a Wokwi circuit as a live SVG image.

Clicking a pushbutton presses it; clicking a potentiometer prompts for a
position.  LEDs light up from the simulation's own pin states.

\\{wokwi-canvas-mode-map}"
  (setq-local cursor-type nil)
  (setq-local truncate-lines t)
  (buffer-disable-undo)
  (add-hook 'kill-buffer-hook #'wokwi-canvas--cleanup nil t))

(defun wokwi-canvas--cleanup ()
  "Stop polling and forget this buffer when it is killed."
  (wokwi-canvas--stop-timer)
  (when wokwi--root (remhash wokwi--root wokwi-canvas--buffers)))

(defun wokwi-canvas--reload ()
  "Rebuild this buffer's layout from `diagram.json'."
  (pcase-let ((`(,layout ,pins ,wires ,bounds)
               (wokwi-canvas--build-layout wokwi--root)))
    (setq wokwi-canvas--layout layout
          wokwi-canvas--pins pins
          wokwi-canvas--wires wires
          wokwi-canvas--bounds bounds)
    (unless wokwi-canvas--state
      (setq wokwi-canvas--state (make-hash-table :test #'equal)))
    (unless wokwi-canvas--pin-values
      (setq wokwi-canvas--pin-values (make-hash-table :test #'equal)))))

;;;###autoload
(defun wokwi-canvas (&optional root)
  "Open the live circuit view for ROOT.

Draws `diagram.json' using the real Wokwi part artwork and, once the
simulation is started with \\<wokwi-canvas-mode-map>\\[wokwi-canvas-start], animates it from live pin states."
  (interactive)
  (unless (wokwi-canvas-available-p)
    (user-error "This Emacs cannot display SVG images%s"
                (if (display-graphic-p) "" "; the circuit view needs a graphical frame")))
  (let* ((root (or root (wokwi-root)))
         (existing (gethash root wokwi-canvas--buffers))
         (buffer (if (buffer-live-p existing)
                     existing
                   (generate-new-buffer (format "*wokwi-circuit: %s*"
                                                (wokwi-project-name root))))))
    (puthash root buffer wokwi-canvas--buffers)
    (with-current-buffer buffer
      (unless (derived-mode-p 'wokwi-canvas-mode) (wokwi-canvas-mode))
      (setq wokwi--root root)
      (wokwi-canvas--reload)
      (when (wokwi-mcp-live-p root)
        (wokwi-canvas--set-status "running")
        (wokwi-canvas--start-timer))
      (wokwi-canvas--redraw))
    (pop-to-buffer buffer)
    buffer))

(provide 'wokwi-canvas)

;;; wokwi-canvas.el ends here
