;;; wokwi-tests.el --- Tests for wokwi.el  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:
;;   emacs -Q --batch -L . -L test -l test/wokwi-tests.el \
;;         -f ert-run-tests-batch-and-exit
;;
;; These tests are offline: nothing here contacts the Wokwi simulation API
;; or requires a token.  Tests that need the generated part catalog skip
;; themselves when it has not been built.

;;; Code:

(require 'ert)
(require 'wokwi)
(require 'wokwi-elements)
(require 'wokwi-build)
(require 'wokwi-canvas)
(require 'wokwi-debug)
(require 'wokwi-diagram)

(defmacro wokwi-tests--with-project (files &rest body)
  "Run BODY in a temporary project directory populated with FILES.
FILES is a list of (RELATIVE-NAME . CONTENT).  The project root is bound
to `root' and is also `default-directory'."
  (declare (indent 1) (debug t))
  `(let* ((root (file-name-as-directory (make-temp-file "wokwi-test" t)))
          (default-directory root)
          (wokwi--toml-cache (make-hash-table :test #'equal)))
     (unwind-protect
         (progn
           (dolist (file ,files)
             (let ((path (expand-file-name (car file) root)))
               (make-directory (file-name-directory path) t)
               (with-temp-file path (insert (cdr file)))))
           ,@body)
       (delete-directory root t))))


;;;; TOML reader

(ert-deftest wokwi-toml-parses-basic-table ()
  (let ((parsed (wokwi--toml-parse-string
                 "[wokwi]\nversion = 1\nfirmware = 'build/fw.bin'\nelf = \"build/fw.elf\"\n")))
    (should (equal (alist-get 'version (alist-get 'wokwi parsed)) 1))
    (should (equal (alist-get 'firmware (alist-get 'wokwi parsed)) "build/fw.bin"))
    (should (equal (alist-get 'elf (alist-get 'wokwi parsed)) "build/fw.elf"))))

(ert-deftest wokwi-toml-parses-scalars ()
  (let ((parsed (wokwi--toml-parse-string
                 (concat "[wokwi]\n"
                         "port = 3333\n"
                         "negative = -5\n"
                         "ratio = 1.5\n"
                         "yes = true\n"
                         "no = false\n"
                         "big = 1_000\n"))))
    (let ((table (alist-get 'wokwi parsed)))
      (should (equal (alist-get 'port table) 3333))
      (should (equal (alist-get 'negative table) -5))
      (should (equal (alist-get 'ratio table) 1.5))
      (should (eq (alist-get 'yes table) t))
      (should (eq (alist-get 'no table) nil))
      (should (equal (alist-get 'big table) 1000)))))

(ert-deftest wokwi-toml-ignores-comments-but-not-hashes-in-strings ()
  (let ((parsed (wokwi--toml-parse-string
                 "[wokwi]\n# a comment\nfirmware = 'a#b.bin' # trailing\n")))
    (should (equal (alist-get 'firmware (alist-get 'wokwi parsed)) "a#b.bin"))))

(ert-deftest wokwi-toml-parses-arrays-including-multiline ()
  (let ((parsed (wokwi--toml-parse-string
                 "[wokwi]\nflags = ['a', 'b']\nmore = [\n  'c',\n  'd',\n]\n")))
    (should (equal (alist-get 'flags (alist-get 'wokwi parsed)) '("a" "b")))
    (should (equal (alist-get 'more (alist-get 'wokwi parsed)) '("c" "d")))))

(ert-deftest wokwi-toml-parses-array-of-tables ()
  (let* ((parsed (wokwi--toml-parse-string
                  (concat "[wokwi]\nversion = 1\n"
                          "[[chip]]\nname = 'inverter'\nbinary = 'chips/inv.wasm'\n"
                          "[[chip]]\nname = 'adder'\nbinary = 'chips/add.wasm'\n")))
         (chips (alist-get 'chip parsed)))
    (should (= (length chips) 2))
    (should (equal (alist-get 'name (nth 0 chips)) "inverter"))
    (should (equal (alist-get 'binary (nth 1 chips)) "chips/add.wasm"))))

(ert-deftest wokwi-toml-get-reads-from-project ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\nelf = 'build/firmware.elf'\n"))
    (should (equal (wokwi-toml-get 'elf root) "build/firmware.elf"))
    (should (equal (wokwi-toml-get 'missing root nil 'fallback) 'fallback))))

(ert-deftest wokwi-toml-set-key-adds-and-updates ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n"))
    (should (wokwi--toml-set-key root 'gdbServerPort 3333))
    (clrhash wokwi--toml-cache)
    (should (equal (wokwi-toml-get 'gdbServerPort root) 3333))
    ;; Setting the same value again is a no-op.
    (should-not (wokwi--toml-set-key root 'gdbServerPort 3333))
    (should (wokwi--toml-set-key root 'gdbServerPort 4444))
    (clrhash wokwi--toml-cache)
    (should (equal (wokwi-toml-get 'gdbServerPort root) 4444))
    ;; The original content survives the edit.
    (with-temp-buffer
      (insert-file-contents (expand-file-name "wokwi.toml" root))
      (should (string-match-p "version = 1" (buffer-string))))))


;;;; Project discovery and paths

(ert-deftest wokwi-project-root-finds-dominating-file ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("src/main.go" . "package main\n"))
    (let ((default-directory (expand-file-name "src/" root)))
      (should (equal (wokwi-project-root) root)))))

(ert-deftest wokwi-project-root-falls-back-to-diagram ()
  (wokwi-tests--with-project
      '(("diagram.json" . "{\"version\":1,\"parts\":[],\"connections\":[]}"))
    (should (equal (wokwi-project-root) root))))

(ert-deftest wokwi-elf-path-prefers-explicit-setting ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\nelf = 'build/from-toml.elf'\n"))
    (should (equal (wokwi-elf-path root) (expand-file-name "build/from-toml.elf" root)))
    (let ((wokwi-elf-file "custom/other.elf"))
      (should (equal (wokwi-elf-path root) (expand-file-name "custom/other.elf" root))))))

(ert-deftest wokwi-elf-path-derives-from-firmware-when-elf-absent ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\nfirmware = 'build/fw.elf'\n"))
    (should (equal (wokwi-elf-path root) (expand-file-name "build/fw.elf" root))))
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\nfirmware = 'build/fw.bin'\n"))
    (should-not (wokwi-elf-path root))))


;;;; diagram.json reader

(defconst wokwi-tests--diagram
  "{
  \"version\": 1,
  \"parts\": [
    { \"type\": \"board-esp32-devkit-v1\", \"id\": \"esp\", \"top\": 0, \"left\": 0, \"attrs\": {} },
    { \"type\": \"wokwi-led\", \"id\": \"led1\", \"top\": 100, \"left\": 120,
      \"attrs\": { \"color\": \"green\" } },
    { \"type\": \"wokwi-lcd1602\", \"id\": \"lcd1\", \"top\": -80, \"left\": 200,
      \"attrs\": { \"pins\": \"i2c\" } }
  ],
  \"connections\": [
    [ \"esp:TX0\", \"$serialMonitor:RX\", \"\", [] ],
    [ \"esp:D2\", \"led1:A\", \"green\", [] ],
    [ \"lcd1:SDA\", \"esp:D21\", \"green\", [] ]
  ]
}")

(ert-deftest wokwi-diagram-reads-parts-and-board ()
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (should (equal (wokwi-part-ids root) '("esp" "led1" "lcd1")))
    (should (equal (alist-get 'id (wokwi-board-part root)) "esp"))
    (should (equal (wokwi-board-type root) "esp32-devkit-v1"))))

(ert-deftest wokwi-diagram-signals-on-invalid-json ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . "{ not json"))
    (should-error (wokwi-diagram-data root) :type 'user-error)))


;;;; Lint output rewriting

(ert-deftest wokwi-lint-extracts-part-id-from-trailing-parens ()
  (should (equal (wokwi--lint-part-id
                  "Part \"esp\" uses undocumented type \"board-x\". (esp)"
                  '("esp" "led1"))
                 "esp")))

(ert-deftest wokwi-lint-extracts-part-id-from-quotes ()
  (should (equal (wokwi--lint-part-id
                  "Connection references non-existent part \"led1\""
                  '("esp" "led1"))
                 "led1"))
  (should-not (wokwi--lint-part-id "Something about \"nobody\"" '("esp"))))

(ert-deftest wokwi-lint-maps-severity-glyphs ()
  (should (equal (wokwi--lint-severity "✗") "error"))
  (should (equal (wokwi--lint-severity "⚠") "warning"))
  (should (equal (wokwi--lint-severity "ℹ") "info")))

(ert-deftest wokwi-lint-message-regexp-matches-cli-output ()
  (let ((line "✗ [invalid-pin] Invalid pin \"TX0\" for part \"esp\" (esp)"))
    (should (string-match wokwi--lint-message-re line))
    (should (equal (match-string 1 line) "✗"))
    (should (equal (match-string 2 line) "invalid-pin"))
    (should (string-prefix-p "Invalid pin" (match-string 3 line)))))

(ert-deftest wokwi-lint-finds-part-line-in-diagram ()
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (should (= (wokwi--diagram-part-line "esp" root) 4))
    (should (= (wokwi--diagram-part-line "led1" root) 5))
    (should-not (wokwi--diagram-part-line "nope" root))))


;;;; Part catalog

(defun wokwi-tests--catalog-available-p ()
  (file-readable-p wokwi-elements-file))

(ert-deftest wokwi-elements-catalog-loads ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (should (> (length (wokwi-elements-types)) 40))
  (should (stringp (wokwi-elements-version))))

(ert-deftest wokwi-elements-aliases-board-prefix ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (let ((part (wokwi-elements-part "board-esp32-devkit-v1")))
    (should part)
    (should (> (plist-get part :width) 0))
    (should (> (length (plist-get part :pins)) 20))
    (should (string-prefix-p "<svg" (plist-get part :svg)))))

(ert-deftest wokwi-elements-unknown-part-is-nil ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (should-not (wokwi-elements-part "wokwi-does-not-exist")))

(ert-deftest wokwi-elements-pin-lookup ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (let ((pin (wokwi-elements-pin "board-esp32-devkit-v1" "D2")))
    (should (consp pin))
    (should (numberp (car pin)))
    (should (numberp (cdr pin))))
  (should-not (wokwi-elements-pin "wokwi-led" "NOSUCHPIN")))

(ert-deftest wokwi-elements-variant-inherits-base-fields ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (let ((base (wokwi-elements-part "wokwi-led"))
        (lit (wokwi-elements-part "wokwi-led" "red:on")))
    (should (equal (plist-get base :width) (plist-get lit :width)))
    (should (equal (plist-get base :pins) (plist-get lit :pins)))
    (should-not (equal (plist-get base :svg) (plist-get lit :svg)))))

(ert-deftest wokwi-elements-config-variant-changes-pinout ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (let ((parallel (wokwi-elements-part "wokwi-lcd1602"))
        (i2c (wokwi-elements-part "wokwi-lcd1602" "i2c")))
    (should (= (length (plist-get parallel :pins)) 16))
    (should (equal (mapcar #'car (plist-get i2c :pins)) '("GND" "VCC" "SDA" "SCL")))))

(ert-deftest wokwi-elements-variant-selection ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (should (equal (wokwi-elements-variant-for "wokwi-led" '((color . "green")) t) "green:on"))
  (should (equal (wokwi-elements-variant-for "wokwi-led" '((color . "green")) nil) "green:off"))
  (should (equal (wokwi-elements-variant-for "wokwi-led" nil t) "red:on"))
  ;; Configuration wins when the part has no state artwork.
  (should (equal (wokwi-elements-variant-for "wokwi-lcd1602" '((pins . "i2c")) t) "i2c"))
  ;; A part with neither uses the base rendering.
  (should-not (wokwi-elements-variant-for "wokwi-resistor" '((value . "220")) t)))

(ert-deftest wokwi-elements-placeholder-lays-out-pins ()
  (let ((ph (wokwi-elements-placeholder "board-unknown-thing" '("A" "B" "C"))))
    (should (plist-get ph :placeholder))
    (should (equal (mapcar #'car (plist-get ph :pins)) '("A" "B" "C")))
    (should (> (plist-get ph :width) 0))
    (should (string-match-p "board-unknown-thing\\|unknown-thing" (plist-get ph :svg)))))

(ert-deftest wokwi-elements-namespaces-ids-and-references ()
  (let ((out (wokwi-elements-namespace-svg
              "<svg><filter id=\"light1\"/><filter id=\"light11\"/><rect filter=\"url(#light1)\"/><use href=\"#light11\"/></svg>"
              "led1")))
    (should (string-match-p "id=\"led1_light1\"" out))
    (should (string-match-p "id=\"led1_light11\"" out))
    (should (string-match-p "url(#led1_light1)" out))
    (should (string-match-p "href=\"#led1_light11\"" out))
    (should-not (string-match-p "url(#light1)" out))))

(ert-deftest wokwi-elements-escapes-xml ()
  (should (equal (wokwi-elements-escape "a<b>&\"c\"") "a&lt;b&gt;&amp;&quot;c&quot;")))


;;;; Build backends

(ert-deftest wokwi-build-prefers-a-build-target-over-simulate ()
  ;; A `simulate' target would run the Wokwi CLI and recurse, so it must
  ;; never be chosen as the build step.
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("Makefile" . "simulate: build\n\twokwi-cli .\n\nbuild:\n\ttinygo build .\n"))
    (should (equal (wokwi-build--make-command root) "make build"))
    (should (equal (car (wokwi-build-backend root)) 'make))))

(ert-deftest wokwi-build-ignores-a-makefile-with-no-build-target ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("Makefile" . "simulate:\n\twokwi-cli .\n\nclean:\n\trm -rf build\n"))
    (should-not (wokwi-build--make-command root))))

(ert-deftest wokwi-build-command-honours-explicit-override ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("Makefile" . "build:\n\ttinygo build .\n"))
    (let ((wokwi-build-command "my-custom-build --flag"))
      (should (equal (wokwi-build-command root) "my-custom-build --flag")))))

(ert-deftest wokwi-build-detects-platformio ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("platformio.ini" . "[env:esp32]\nplatform = espressif32\n"))
    (should (equal (car (wokwi-build-backend root)) 'platformio))
    (should (equal (wokwi-build-command root) "pio run"))))

(ert-deftest wokwi-build-returns-nil-without-a-backend ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n"))
    (should-not (wokwi-build-command root))))

(ert-deftest wokwi-tinygo-target-derives-from-board ()
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (should (equal (wokwi-tinygo-target root) "esp32-coreboard-v2"))
    (let ((wokwi-tinygo-target "pico"))
      (should (equal (wokwi-tinygo-target root) "pico")))))

(ert-deftest wokwi-tinygo-command-errors-on-unknown-board ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . "{\"version\":1,\"parts\":[{\"type\":\"board-mystery-9000\",\"id\":\"b\",\"top\":0,\"left\":0}],\"connections\":[]}"))
    (should-error (wokwi-build--tinygo-command root) :type 'user-error)))


;;;; Debug target selection

(ert-deftest wokwi-debug-picks-architecture-from-board ()
  (cl-flet ((arch (board)
              (cl-letf (((symbol-function 'wokwi-board-type) (lambda (&rest _) board)))
                (wokwi-debug--architecture nil))))
    (should (eq (arch "esp32-devkit-v1") 'xtensa))
    (should (eq (arch "esp32-c3-devkitm-1") 'riscv))
    (should (eq (arch "pi-pico") 'arm))
    (should (eq (arch "arduino-uno") 'avr))
    (should (eq (arch "something-else") 'any))))


;;;; Canvas geometry

(ert-deftest wokwi-canvas-rotation-is-a-rigid-transform ()
  (let ((w 40) (h 10))
    (should (equal (wokwi-canvas--rotate-point 5 3 w h 0) '(5 . 3)))
    (should (equal (wokwi-canvas--rotate-point 5 3 w h 180) '(35 . 7)))
    ;; Rotating four times by 90 degrees must return to the start.
    (let ((point (cons 5 3)))
      (dotimes (_ 4)
        (setq point (wokwi-canvas--rotate-point (car point) (cdr point) w h 90)))
      (should (< (abs (- (car point) 5)) 0.001))
      (should (< (abs (- (cdr point) 3)) 0.001)))))

(ert-deftest wokwi-canvas-collects-pins-referenced-by-connections ()
  (let ((connections '(("esp:D2" "led1:A" "green" nil)
                       ("led1:C" "esp:GND.1" "black" nil)
                       ("esp:TX0" "$serialMonitor:RX" "" nil))))
    (should (equal (wokwi-canvas--part-connected-pins "esp" connections)
                   '("D2" "GND.1" "TX0")))
    (should (equal (wokwi-canvas--part-connected-pins "led1" connections)
                   '("A" "C")))))

(ert-deftest wokwi-canvas-builds-a-layout ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (pcase-let ((`(,layout ,pins ,wires ,bounds) (wokwi-canvas--build-layout root)))
      (should (= (length layout) 3))
      (should (> (hash-table-count pins) 30))
      ;; The $serialMonitor connection has no geometry and must be dropped.
      (should (= (length wires) 2))
      (should (gethash "led1:A" pins))
      ;; The LCD is configured for I2C, so its parallel pins must be absent.
      (should (gethash "lcd1:SDA" pins))
      (should-not (gethash "lcd1:D7" pins))
      (pcase-let ((`(,_x0 ,_y0 ,width ,height) bounds))
        (should (> width 100))
        (should (> height 100))))))

(ert-deftest wokwi-canvas-places-pins-absolutely ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (pcase-let ((`(,_layout ,pins ,_wires ,_bounds) (wokwi-canvas--build-layout root)))
      ;; led1 sits at left=120 top=100 and its anode is at (25, 42) locally.
      (let ((anode (gethash "led1:A" pins))
            (local (wokwi-elements-pin "wokwi-led" "A")))
        (should (= (car anode) (+ 120 (car local))))
        (should (= (cdr anode) (+ 100 (cdr local))))))))

(ert-deftest wokwi-canvas-hit-tests-parts ()
  (let ((wokwi-canvas--layout
         '((:id "a" :left 0 :top 0 :width 50 :height 50)
           (:id "b" :left 100 :top 100 :width 40 :height 40))))
    (should (equal (plist-get (wokwi-canvas--part-at 10 10) :id) "a"))
    (should (equal (plist-get (wokwi-canvas--part-at 120 120) :id) "b"))
    (should-not (wokwi-canvas--part-at 300 300))))

(ert-deftest wokwi-canvas-maps-parts-to-controls ()
  (should (equal (wokwi-canvas--interactive-control '(:type "wokwi-pushbutton"))
                 '("pressed" . button)))
  (should (equal (wokwi-canvas--interactive-control '(:type "wokwi-slide-potentiometer"))
                 '("position" . range)))
  (should (equal (wokwi-canvas--interactive-control '(:type "board-esp32-devkit-v1")) nil))
  (should (equal (wokwi-canvas--interactive-control '(:type "wokwi-resistor")) nil)))

(ert-deftest wokwi-canvas-knows-which-pin-carries-state ()
  (should (equal (wokwi-canvas--state-pin '(:type "wokwi-led")) "A"))
  (should (equal (wokwi-canvas--state-pin '(:type "wokwi-rgb-led")) "A"))
  (should-not (wokwi-canvas--state-pin '(:type "wokwi-resistor"))))

(ert-deftest wokwi-canvas-watches-only-stateful-pins-by-default ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (with-temp-buffer
      (setq wokwi--root root)
      (wokwi-canvas--reload)
      (should (equal (wokwi-canvas--watched-pins) '("led1:A")))
      (let ((wokwi-canvas-watch-all-pins t))
        (should (> (length (wokwi-canvas--watched-pins)) 1))))))

(ert-deftest wokwi-canvas-renders-valid-svg ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (with-temp-buffer
      (setq wokwi--root root)
      (wokwi-canvas--reload)
      (let ((svg (wokwi-canvas--svg)))
        (should (string-prefix-p "<svg" svg))
        (should (string-suffix-p "</svg>" svg))
        (should (string-match-p "viewBox=" svg))
        ;; Each instance must carry its own namespaced ids.
        (should (string-match-p "id=\"led1_" svg))
        ;; Wires are drawn beneath the parts.
        (should (< (string-match "<path" svg) (string-match "<g transform" svg)))))))

(ert-deftest wokwi-canvas-lights-a-led-from-live-state ()
  (skip-unless (wokwi-tests--catalog-available-p))
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (with-temp-buffer
      (setq wokwi--root root)
      (wokwi-canvas--reload)
      (let ((dark (wokwi-canvas--svg)))
        (wokwi-canvas--apply-pin "led1:A" t)
        (should (eq (gethash "led1" wokwi-canvas--state) t))
        (should-not (equal dark (wokwi-canvas--svg)))))))


;;;; Diagram editing

(ert-deftest wokwi-diagram-suggests-unused-ids ()
  (should (equal (wokwi-diagram--suggest-id "wokwi-led" nil) "led1"))
  (should (equal (wokwi-diagram--suggest-id "wokwi-led" '("led1" "led2")) "led3"))
  (should (equal (wokwi-diagram--suggest-id "board-esp32-devkit-v1" nil) "esp321")))

(ert-deftest wokwi-diagram-board-slug ()
  (cl-flet ((slug (board)
              (cl-letf (((symbol-function 'wokwi-board-type) (lambda (&rest _) board)))
                (wokwi-diagram--board-slug nil))))
    (should (equal (slug "esp32-devkit-v1") "esp32"))
    (should (equal (slug "esp32-c3-devkitm-1") "esp32-c3"))
    (should (equal (slug "pi-pico-w") "pi-pico"))
    (should (equal (slug "arduino-uno") "uno"))
    (should (equal (slug nil) wokwi-web-default-board))))

(ert-deftest wokwi-diagram-add-part-inserts-into-the-array ()
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    ;; Adding a part lints afterwards; stub that out to stay offline.
    (cl-letf (((symbol-function 'wokwi-lint) #'ignore))
      (wokwi-add-part "wokwi-buzzer" "bz1" root)
      (should (member "bz1" (wokwi-part-ids root)))
      (should (= (length (wokwi-diagram-parts root)) 4))
      ;; Existing parts survive intact.
      (should (member "esp" (wokwi-part-ids root)))
      (should-error (wokwi-add-part "wokwi-buzzer" "bz1" root) :type 'user-error))))


;;;; API token resolution

(defmacro wokwi-tests--with-token-sources (&rest body)
  "Run BODY with every token source stubbed out and the cache cleared.
`auth-source' is stubbed so tests never read the real ~/.authinfo."
  (declare (indent 0) (debug t))
  `(let ((wokwi--token-cache nil)
         (wokwi-cli-token nil)
         (wokwi-tests--auth-token nil)
         (process-environment (cons "WOKWI_CLI_TOKEN=" process-environment)))
     (cl-letf (((symbol-function 'wokwi--auth-source-token)
                (lambda () wokwi-tests--auth-token)))
       ,@body)))

(defvar wokwi-tests--auth-token nil
  "Stubbed auth-source secret for the token tests.")

(ert-deftest wokwi-token-prefers-explicit-string ()
  (wokwi-tests--with-token-sources
    (setq wokwi-cli-token "from-variable"
          wokwi-tests--auth-token "from-auth")
    (setenv "WOKWI_CLI_TOKEN" "from-env")
    (should (equal (wokwi--token) "from-variable"))
    (should (eq (cdr (wokwi-token-and-source)) 'wokwi-cli-token))))

(ert-deftest wokwi-token-accepts-a-function ()
  (wokwi-tests--with-token-sources
    (setq wokwi-cli-token (lambda () "from-function"))
    (should (equal (wokwi--token) "from-function"))
    (should (eq (cdr (wokwi-token-and-source)) 'wokwi-cli-token-function))))

(ert-deftest wokwi-token-prefers-auth-source-over-environment ()
  (wokwi-tests--with-token-sources
    (setq wokwi-tests--auth-token "from-auth")
    (setenv "WOKWI_CLI_TOKEN" "from-env")
    (should (equal (wokwi--token) "from-auth"))
    (should (eq (cdr (wokwi-token-and-source)) 'auth-source))))

(ert-deftest wokwi-token-falls-back-to-environment ()
  (wokwi-tests--with-token-sources
    (setenv "WOKWI_CLI_TOKEN" "from-env")
    (should (equal (wokwi--token) "from-env"))
    (should (eq (cdr (wokwi-token-and-source)) 'environment))))

(ert-deftest wokwi-token-is-nil-when-nothing-is-set ()
  (wokwi-tests--with-token-sources
    (setenv "WOKWI_CLI_TOKEN" "")
    (should-not (wokwi--token))
    (should-not (wokwi-token-and-source))))

(ert-deftest wokwi-token-ignores-empty-values ()
  (wokwi-tests--with-token-sources
    ;; An exported-but-empty variable is a common shell mistake and must
    ;; not shadow a perfectly good auth-source entry.
    (setenv "WOKWI_CLI_TOKEN" "")
    (setq wokwi-tests--auth-token "from-auth")
    (should (equal (wokwi--token) "from-auth")))
  (wokwi-tests--with-token-sources
    (setq wokwi-cli-token "")
    (setenv "WOKWI_CLI_TOKEN" "from-env")
    (should (equal (wokwi--token) "from-env"))))

(ert-deftest wokwi-token-is-cached-and-forgettable ()
  (wokwi-tests--with-token-sources
    (setq wokwi-tests--auth-token "first")
    (should (equal (wokwi--token) "first"))
    (setq wokwi-tests--auth-token "second")
    (should (equal (wokwi--token) "first"))   ; served from cache
    (wokwi-forget-token)
    (should (equal (wokwi--token) "second"))))

(ert-deftest wokwi-token-reaches-the-cli-environment ()
  (wokwi-tests--with-token-sources
    (setq wokwi-cli-token "abc123")
    (should (member "WOKWI_CLI_TOKEN=abc123" (wokwi--process-environment)))))

(ert-deftest wokwi-token-source-descriptions-are-distinct ()
  (let ((descriptions (mapcar #'wokwi--token-source-description
                              '(wokwi-cli-token wokwi-cli-token-function
                                auth-source environment))))
    (should (= (length descriptions) (length (delete-dups (copy-sequence descriptions)))))))


;;;; Simulation startup

(ert-deftest wokwi-start-runs-the-cli-in-the-project-root ()
  ;; `make-comint-in-buffer' starts the process in the target buffer's
  ;; `default-directory', which is not the caller's, so the CLI once ran
  ;; wherever Emacs happened to be and could not find wokwi.toml.
  (wokwi-tests--with-project
      `(("wokwi.toml" . "[wokwi]\nversion = 1\n")
        ("diagram.json" . ,wokwi-tests--diagram))
    (let ((observed nil)
          (wokwi--simulations (make-hash-table :test #'equal)))
      (cl-letf (((symbol-function 'wokwi--executable) (lambda () "wokwi-cli"))
                ((symbol-function 'display-buffer) #'ignore)
                ((symbol-function 'make-comint-in-buffer)
                 (lambda (_name buffer &rest _)
                   (with-current-buffer buffer (setq observed default-directory))
                   buffer)))
        ;; Run from somewhere that is definitely not the project.
        (let ((default-directory temporary-file-directory))
          (wokwi-start root))
        (should (equal observed root))))))

(ert-deftest wokwi-simulate-args-reflect-configuration ()
  (wokwi-tests--with-project
      '(("wokwi.toml" . "[wokwi]\nversion = 1\nfirmware = 'build/fw.elf'\n"))
    ;; With firmware named in wokwi.toml, --elf would be redundant noise.
    (let ((args (wokwi--simulate-args root)))
      (should (member "--interactive" args))
      (should (member "--timeout" args))
      (should-not (member "--elf" args)))
    (let* ((wokwi-scenario-file "test.yaml")
           (wokwi-interactive nil)
           (args (wokwi--simulate-args root)))
      (should-not (member "--interactive" args))
      (should (member "--scenario" args))
      (should (member "test.yaml" args)))))


;;;; MCP reply parsing

(ert-deftest wokwi-mcp-parses-pin-replies ()
  (should (string-match wokwi-mcp--pin-re "Pin 2 on esp: true (undefinedV)"))
  (should (equal (match-string 1 "Pin 2 on esp: true (undefinedV)") "true"))
  (should (string-match wokwi-mcp--pin-re "Pin SIG on pot1: false (3.3V)"))
  (should (equal (match-string 2 "Pin SIG on pot1: false (3.3V)") "3.3")))

(provide 'wokwi-tests)

;;; wokwi-tests.el ends here
