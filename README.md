# pycalc — macOS port (Nextpad++)

A live Python calculator inside the editor. Port of the Windows
[pycalc](https://github.com/pycalc-plugin) plugin (CPython-powered) to the
macOS build of Nextpad++ (Notepad++ macOS).

## What it does

With **pycalc → Enabled** checked (the default), press **Enter** and the line
you just finished is evaluated as a Python expression by an embedded, persistent
CPython interpreter; the result is printed on the new line. Because the
interpreter persists, variables carry across lines:

```
x = 10            ⏎
x * 2             ⏎   → 20
import math       ⏎
math.sqrt(144)    ⏎   → 12.0
```

Expressions echo their value (like a REPL); plain statements (`x = 10`) stay
silent. Python errors (syntax/runtime) are shown in an alert instead of being
inserted into your document. This mirrors the Windows plugin exactly, including
the EOL-aware Enter detection and the line-above-the-caret evaluation.

### Menu commands (Plugins → pycalc)

| Command | Behavior |
|---|---|
| **Enabled** | Toggle the Enter-to-evaluate behavior (checkmark = on). Persisted. |
| **Evaluate selection** | Run the current selection as a Python code *block* (`runcode`) and print any output below it. |
| **About…** | Version + which embedded Python was loaded. |

The enabled flag is stored in `pycalc.ini` in the host plugin config dir
(`NPPM_GETPLUGINSCONFIGDIR`), replacing the Windows registry value
`HKCU\Software\pycalc\enabled`.

## Embedding strategy (and why)

**Embedded CPython via `dlopen` at runtime (faithful Option A-dlopen).**

The faithful behavior — variables persisting across lines — requires a
long-lived in-process interpreter, so the `NSTask`-per-eval fallback (which
would lose all cross-line state) was rejected. But *link-time* embedding is
fragile on macOS:

- Every Python here is a **framework** (`Python3.framework` / `Python.framework`),
  variously inside Xcode (a path that can live on a removable volume), the
  Command Line Tools, Homebrew, or absent entirely.
- Hard-linking one bakes an absolute path that won't exist on another machine
  (releases are built on a separate VM) and — worst case — makes the plugin
  dylib fail to **load** if that exact Python is missing.
- The local Python may be a different arch than the universal plugin.

So pycalc links **zero** Python at build time and instead, on first use:

1. Probes the known framework/dylib locations (CLT framework → `/Library/Frameworks`
   → Homebrew arm64/intel → the active SDK → `python3` on `PATH`, whose
   `sysconfig` is queried for its real library path), newest version first.
2. `dlopen`s the first that works and binds the ~20 stable C-API symbols it uses
   (the public subset shared by CPython 3.8 … 3.13+).
3. Runs `Py_InitializeEx(0)` once (no signal handlers — it's a guest in the host
   process) and sets up a persistent `code.InteractiveConsole`.

If no Python ≥ 3.8 is found, the plugin shows a one-time alert with an install
hint (`brew install python3`, the python.org installer, or `xcode-select
--install`) and otherwise no-ops — **the host is never destabilized**.

**Trade-offs of this choice**

- The plugin **dylib stays cleanly universal** (`arm64;x86_64`) regardless of the
  local Python's architecture, and loads even when Python is absent. ✔
- Works across whatever Python version the user/VM has (3.8–3.13+), no rebuild. ✔
- It uses the *system/user* Python found at runtime (not a bundled one), so the
  exact interpreter can differ per machine. For a calculator this is desirable
  (full stdlib, user packages). A self-contained build would instead bundle a
  fixed Python — heavier and version-frozen; not done here.
- Evaluation runs **synchronously on the main thread** (a calculator eval is
  instant). The Windows build used a worker thread + a 30 s watchdog whose sole
  purpose was the blocking `input()` case; pycalc silences `input()`/`stdin`
  (as the Windows build also did), so no watchdog is needed. A pathological
  infinite loop in a typed expression would block the UI — same risk surface as
  any synchronous plugin command; just don't `while True:` on the Enter line.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
```

Produces a universal `pycalc.dylib`. Install it (with the host not running) to:

```
~/Library/Application Support/Nextpad++/plugins/pycalc/pycalc.dylib
```

(`cmake --install build` does this.)

## Notes / limitations

- The Enter trigger uses the host-forwarded `SCN_CHARADDED` notification (same
  signal the Windows plugin used), so it only fires inside the editor — never in
  Find/Replace fields or dialogs.
- Output is inserted with `SCI_ADDTEXT` at the caret, exactly like the Windows
  build. The macOS host editor is UTF-8 throughout, so the Windows ANSI⇄UTF-8
  transcoding was dropped.
- No toolbar icon: the Windows plugin shipped none (menu commands only).

Original plugin © its authors; this macOS port preserves the original license
(see `LICENSE`).
