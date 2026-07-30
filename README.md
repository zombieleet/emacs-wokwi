# wokwi.el — a Wokwi simulator for Emacs

Build, run, watch and debug [Wokwi](https://wokwi.com) embedded simulations
without leaving Emacs — including a **live circuit view rendered natively as
SVG**, animated from the running simulation.

![The circuit view](docs/circuit-view.png)

That image is an actual Emacs buffer: real Wokwi part artwork, wires routed
between real pin coordinates, and LEDs that light up from live pin reads.
Clicking the pushbutton presses it in the simulation.

## Why not embed the Wokwi web UI?

That was the obvious idea, and it does not work well:

- **Emacs xwidgets are not available.** No Debian Emacs package (`emacs-gtk`,
  `emacs-pgtk`, `emacs-lucid`, `emacs-nox`) is built with `--with-xwidgets`;
  none of them link `libwebkit2gtk`. You would have to compile Emacs yourself.
- **Wokwi's editor is not embeddable.** It is a login-gated web app with no
  documented iframe or embed API.
- **xwidget-webkit is unreliable under Wayland**, which is where a lot of
  modern desktops now live.

So this package goes the other way and draws the circuit itself. Emacs already
renders SVG, and `wokwi-cli mcp` exposes a live simulation-control API — which
turns out to be everything needed.

## Requirements

| | |
|---|---|
| Emacs | 28.1+, graphical, with SVG support (`(image-type-available-p 'svg)`) |
| [`wokwi-cli`](https://docs.wokwi.com/wokwi-ci/getting-started) | `curl -L https://wokwi.com/ci/install.sh \| sh` |
| API token | from the [Wokwi CI dashboard](https://wokwi.com/dashboard/ci) — see [The API token](#the-api-token) |
| A toolchain | TinyGo, PlatformIO, ESP-IDF, Arduino CLI or your own Makefile |

The circuit view degrades gracefully: without SVG support, everything except
`wokwi-canvas` still works.

## Install

> **One thing to get right, whichever method you use.** This package ships a
> data file, `wokwi-elements.json` — the part artwork the circuit view draws
> from. Package managers copy `*.el` and nothing else by default, so if your
> recipe doesn't mention that file, everything loads fine and then
> `wokwi-canvas` fails with *"Missing part catalog"*. The recipes below already
> account for it.

Pick whichever matches your setup. The first two need nothing beyond Emacs
itself; the rest assume you already use that package manager.

<details open>
<summary><b>Built into Emacs 30+ — <code>use-package</code> with <code>:vc</code></b></summary>

```elisp
(use-package wokwi
  :vc (:url "https://github.com/zombieleet/emacs-wokwi" :rev :newest)
  :config (wokwi-global-mode 1))
```

`:vc` clones the whole repository, so the part catalog comes along with no
extra configuration.
</details>

<details>
<summary><b>Built into Emacs 29+ — <code>package-vc-install</code></b></summary>

```
M-x package-vc-install RET https://github.com/zombieleet/emacs-wokwi RET
```

Then in your init file:

```elisp
(require 'wokwi)
(wokwi-global-mode 1)
```
</details>

<details>
<summary><b>Manual — any Emacs 28.1+</b></summary>

```sh
git clone https://github.com/zombieleet/emacs-wokwi ~/.emacs.d/site-lisp/wokwi
```

```elisp
(add-to-list 'load-path "~/.emacs.d/site-lisp/wokwi")
(require 'wokwi)
(wokwi-global-mode 1)
```
</details>

<details>
<summary><b>straight.el</b></summary>

```elisp
(straight-use-package
 '(wokwi :host github :repo "zombieleet/emacs-wokwi"
         :files (:defaults "wokwi-elements.json")))
(wokwi-global-mode 1)
```
</details>

<details>
<summary><b>elpaca</b></summary>

```elisp
(elpaca (wokwi :host github :repo "zombieleet/emacs-wokwi"
               :files (:defaults "wokwi-elements.json"))
  (wokwi-global-mode 1))
```
</details>

<details>
<summary><b>Doom Emacs</b></summary>

In `~/.config/doom/packages.el`:

```elisp
(package! wokwi
  :recipe (:host github :repo "zombieleet/emacs-wokwi"
           :files (:defaults "wokwi-elements.json")))
```

In `~/.config/doom/config.el`:

```elisp
(use-package! wokwi
  :config
  (wokwi-global-mode 1))
```

Then `doom sync` and restart Emacs.

Name the package `wokwi`, not `emacs-wokwi`. The repository is called
`emacs-wokwi`, but the feature `wokwi.el` provides is `wokwi`, and that is what
`use-package!` matches on.
</details>

`wokwi-global-mode` turns on `wokwi-mode` in any file inside a directory
containing `wokwi.toml`, which is what binds `C-c C-w`.

### Check it worked

```
M-x wokwi-elements-version    →  1.9.2
```

If that errors with *"Missing part catalog"*, your package manager did not copy
`wokwi-elements.json`; revisit `:files` above.

## The API token

Simulations run on Wokwi's servers, so you need a token from the
[Wokwi CI dashboard](https://wokwi.com/dashboard/ci). Then, in Emacs:

```
M-x wokwi-set-token
```

Paste it at the prompt (it isn't echoed) and you're done. That's the whole
setup — it's stored through `auth-source`, and it persists.

You don't have to run it first, either: the first time you start a simulation
without a token, Emacs offers to set one there and then.

To check everything at once:

```
M-x wokwi-doctor
```

```
Wokwi setup

  ✓ wokwi-cli     /home/you/bin/wokwi-cli
  ✓ API token     found via auth-source (wokwi.com)
  ✓ Circuit view  SVG rendering available
  ✓ Part catalog  @wokwi/elements 1.9.2, 50 parts

  ✓ Project       ~/src/blink/
  ✓ Diagram       diagram.json, 5 parts
  ✓ Build         make build
  ✗ Firmware      build/firmware.elf (not built yet)
      → M-x wokwi-build
```

Every failed check comes with the command that fixes it.

<details>
<summary><b>Why not just use <code>WOKWI_CLI_TOKEN</code>?</b></summary>

You can — it's still honoured, and it's what `wokwi-cli` reads on its own.
It's just the option that fails most confusingly.

An Emacs started by systemd, a desktop launcher, or macOS `launchd` never sees
your shell's exports. The token is then present in every terminal and absent in
Emacs, which looks like a bug in this package rather than a missing variable.
If you go this route and run Emacs as a daemon, put it where systemd reads it:

```sh
mkdir -p ~/.config/environment.d
printf 'WOKWI_CLI_TOKEN=%s\n' "wok_..." > ~/.config/environment.d/wokwi.conf
chmod 600 ~/.config/environment.d/wokwi.conf
systemctl --user daemon-reload && systemctl --user restart emacs.service
```

`auth-source` avoids all of this, because it's a file Emacs reads for itself —
independent of how Emacs was started.
</details>

<details>
<summary><b>Other ways to supply it</b></summary>

Sources are checked in this order, first one wins:

| | Source |
|---|---|
| 1 | `wokwi-cli-token` — a string, or a function of no arguments |
| 2 | `auth-source`, under `wokwi-auth-source-host` (default `wokwi.com`) |
| 3 | the `WOKWI_CLI_TOKEN` environment variable |

A hand-written `auth-source` entry, if you'd rather not use
`wokwi-set-token`, in `~/.authinfo.gpg`:

```
machine wokwi.com login ci password wok_...
```

Fetching it from a password manager:

```elisp
(setq wokwi-cli-token
      (lambda () (string-trim (shell-command-to-string "pass show wokwi/ci"))))
```

The resolved token is cached; `M-x wokwi-forget-token` re-reads it after you
change where it lives.
</details>

## Quick start

```sh
cd examples/tinygo-esp32
make build
```

Then in Emacs, open `main.go` and press `C-c C-w m` for the menu, or:

- `C-c C-w s` — build the firmware and start the simulation
- `C-c C-w v` — open the live circuit view
- `C-c C-w c` — jump to the serial console

In the circuit view press `s` to start the simulation; the LED begins blinking
and clicking the pushbutton prints `button pressed` on the serial console.

## Commands

All bound behind `C-c C-w` (see `wokwi-keymap-prefix`), and gathered in the
`wokwi-menu` transient.

| Key | Command | Does |
|---|---|---|
| `s` | `wokwi-simulate` | Build, then start the simulation |
| `S` | `wokwi-start` | Start without building |
| `r` | `wokwi-restart` | Stop, rebuild, start |
| `k` | `wokwi-stop` | Stop the simulation |
| `c` | `wokwi-serial-buffer` | Switch to the serial console |
| `b` | `wokwi-build` | Build the firmware only |
| `v` | `wokwi-canvas` | Live circuit view |
| `l` | `wokwi-lint` | Lint `diagram.json` |
| `L` | `wokwi-list-parts` | Tabulated list of parts |
| `a` | `wokwi-add-part` | Insert a new part |
| `p` | `wokwi-screenshot` | Render a part to an image |
| `d` / `t` | `wokwi-find-diagram` / `-config` | Open `diagram.json` / `wokwi.toml` |
| `w` | `wokwi-browse` | Open the Wokwi web editor |
| `y` / `Y` | `wokwi-copy-diagram` / `-paste-` | Move a diagram to/from the browser |
| `n` | `wokwi-run-scenario` | Run an automation scenario |
| `g` | `wokwi-debug` | Attach GDB |
| `T` | `wokwi-set-token` | Store your API token |
| `?` | `wokwi-doctor` | Check the setup |
| `m` | `wokwi-menu` | Transient menu |

### The serial console

Serial output lands in a `comint` buffer, so anything you type at the prompt is
sent to the device's serial input. `C-c C-k` sends a single raw keystroke, for
firmware that reads one character at a time rather than whole lines.

### The circuit view

| Key | Does |
|---|---|
| `s` / `k` / `r` | Start / pause / restart the simulation |
| `mouse-1` | Press a button, set a potentiometer, describe a part |
| `+` / `-` / `0` | Zoom |
| `a` | Toggle polling of every connected pin |
| `TAB` / `d` | Cycle parts and describe them |
| `g` | Re-read `diagram.json` and repaint |

Live state is polled every `wokwi-canvas-refresh-interval` seconds (0.5 by
default). Each watched pin costs one round trip to the Wokwi API, so by default
only pins that drive visible state are polled; `a` widens that at a cost.

### Linting jumps to the offending part

`wokwi-cli lint` reports problems by part id, not by file and line. `wokwi-lint`
rewrites each diagnostic into `diagram.json:LINE: error: …` by resolving the id
back to its position, so `C-x \`` and `M-x next-error` work as they do for a
compiler.

### Building

The backend is detected, in this order:

1. **Make** — only when the Makefile has a `build`, `firmware` or `all` target.
   A `simulate` target is deliberately never used, since it would launch the
   Wokwi CLI and recurse.
2. **PlatformIO** — `platformio.ini` → `pio run`
3. **ESP-IDF** — `CMakeLists.txt` plus `sdkconfig` or `main/` → `idf.py build`
4. **TinyGo** — `go.mod` or `*.go`; the target is derived from the board in
   `diagram.json` via `wokwi-tinygo-target-alist`
5. **Arduino CLI** — `*.ino`, once you set `wokwi-arduino-fqbn`

`M-x wokwi-describe-build` shows what would run. Override it entirely with
`wokwi-build-command`, usefully in `.dir-locals.el`:

```elisp
((nil . ((wokwi-build-command . "cargo build --release"))))
```

### Debugging

`wokwi-debug` adds `gdbServerPort` to `wokwi.toml` if missing, starts the
simulation, waits for the port, then runs Emacs's GDB interface against the
firmware ELF and attaches it. The debugger is chosen from the board's
architecture — `xtensa-esp32-elf-gdb`, `riscv32-esp-elf-gdb`,
`arm-none-eabi-gdb`, `avr-gdb`, falling back to `gdb-multiarch`. Override with
`wokwi-gdb-program`.

### Editing circuits

Wokwi's graphical editor is still the pleasant way to lay out a board, so the
round trip is explicit: `wokwi-browse` opens the web editor, `wokwi-copy-diagram`
puts your circuit on the clipboard to paste in, and `wokwi-paste-diagram` brings
it back. Pasting validates the JSON and checks for a `parts` array before
overwriting anything, and keeps a `.bak`.

## How the artwork works

`wokwi-elements.json` is a generated catalog of part SVG and pin geometry,
extracted from the MIT-licensed [`@wokwi/elements`](https://github.com/wokwi/wokwi-elements)
package by `tools/extract-elements.mjs`. It holds 50 parts and 40 state
variants — a lit LED, a pressed button, an LCD wired for I2C (which exposes 4
pins instead of 16).

The catalog is checked in, so **the package has no Node dependency at runtime**.
Regenerate it after an upstream release with:

```sh
make catalog
```

## Limitations

These are real and worth knowing before you start:

- **Not every board has artwork.** `@wokwi/elements` ships the older `wokwi-*`
  parts; Wokwi's newer `board-*` boards (`board-esp32-devkit-c-v4`,
  `board-pi-pico`, …) are not open source. Those render as a labelled schematic
  box with their connected pins along the edges — readable, and wires still
  route correctly, but not the real picture. `board-esp32-devkit-v1`,
  `board-arduino-uno`, `board-arduino-mega` and `board-arduino-nano` all alias
  onto real artwork.
- **Live display framebuffers are not available.** The MCP server truncates
  `wokwi_take_screenshot` to a 100-character base64 preview, which is a PNG
  header and nothing else. LCDs and OLEDs therefore render as static artwork in
  the circuit view. Use `wokwi-screenshot` for a real image — it renders through
  the CLI, which produces a complete PNG, though as a separate deterministic run
  rather than from your live session.
- **Refresh rate is bounded by the network.** Every pin read is a round trip to
  Wokwi's cloud simulation API. Half-second polling is comfortable; smooth
  animation is not on offer.
- **The MCP server is experimental**, per the Wokwi CLI's own help text. The
  plain `--interactive` CLI path (serial console, build, lint, scenarios) does
  not depend on it.
- **Simulations consume your Wokwi CI quota.**

## Layout

| File | Contents |
|---|---|
| `wokwi.el` | Project discovery, TOML reader, `diagram.json` reader, process handling, serial console, lint, screenshots |
| `wokwi-elements.el` | Part catalog reader, variant resolution, placeholder artwork |
| `wokwi-mcp.el` | JSON-RPC client for `wokwi-cli mcp` |
| `wokwi-canvas.el` | The live SVG circuit view |
| `wokwi-build.el` | Build backend detection |
| `wokwi-diagram.el` | Parts list, adding parts, browser round trip |
| `wokwi-debug.el` | GDB integration |
| `wokwi-transient.el` | The menu |
| `tools/extract-elements.mjs` | Offline artwork generator |

## Development

```sh
make check     # byte-compile with warnings as errors, then run the tests
make test      # tests only
make catalog   # regenerate the part artwork
```

The test suite is entirely offline — it never contacts the Wokwi API and needs
no token.

## Licence

GPL-3.0-or-later.

Part artwork is derived from [`@wokwi/elements`](https://github.com/wokwi/wokwi-elements),
MIT licensed; see `docs/LICENSE-wokwi-elements`. This project is not affiliated
with or endorsed by Wokwi.
