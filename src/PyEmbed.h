// PyEmbed.h — runtime-resolved embedded CPython (dlopen) for the pycalc macOS port.
//
// WHY dlopen (and not link-time embedding):
//   pycalc keeps a *persistent* Python interpreter so variables carry across
//   lines (x=5 then x+1 → 6) — the faithful behavior of the Windows plugin,
//   which runs a long-lived code.InteractiveConsole. A persistent in-process
//   interpreter rules out the NSTask fallback (separate process per eval = no
//   shared state). But link-time embedding is fragile on macOS: every Python
//   here is a *framework* (Python3.framework), variously inside Xcode (a path
//   on a removable SD volume), the Command Line Tools, Homebrew, or absent.
//   Hard-linking one would bake an absolute path that won't exist on another
//   machine (the user ships from a separate Tahoe VM) and — worst case — make
//   the plugin dylib fail to *load* if that Python is missing.
//
//   dlopen fixes all of it: the plugin links ZERO Python at build time, so the
//   dylib stays cleanly universal (arm64;x86_64) regardless of the local
//   Python's arch. At runtime we probe the known framework/dylib locations,
//   dlopen the first that works, and bind the handful of stable C-API symbols
//   we use. If none is found we report it (the caller shows an NSAlert) and
//   no-op — the host is never destabilized.
//
// The Python C-API used here is the public, stable subset shared by CPython
// 3.8 … 3.13+, so a single binding set works across whatever Python is found.

#ifndef PYCALC_PYEMBED_H
#define PYCALC_PYEMBED_H

#include <string>

namespace pyembed {

// Opaque CPython object pointer (we never dereference it — only pass it to the
// bound C-API functions). Mirrors PyObject* without pulling in Python.h.
typedef void PyObj;

// Resolve + dlopen a Python ≥3.8 runtime and bind the C-API symbols. Idempotent
// (returns the cached result on subsequent calls). On success, Py_Initialize has
// run and a persistent module dict ("__main__"-style namespace backing a
// code.InteractiveConsole) is ready. Returns true on success.
//   outError — on failure, a human-readable reason (which paths were tried).
//   outLib   — on success, the resolved dylib/framework path that was loaded.
bool ensureInitialized(std::string &outError, std::string &outLib);

// True once ensureInitialized() has successfully loaded + initialized Python.
bool isReady();

// The dylib/framework path that was loaded (empty until ready).
std::string loadedLibraryPath();

// The "X.Y" version of the loaded interpreter (e.g. "3.9"), empty until ready.
std::string pythonVersion();

// Result of evaluating one REPL line / one selection block.
struct EvalResult {
    std::string out;   // captured stdout (the echoed expression result, etc.)
    std::string err;   // captured stderr (tracebacks / exception repr)
    bool ok = false;   // false only on a hard binding failure (not a Python error)
};

// Feed one line to the persistent REPL.
//   line       — UTF-8 source (a single logical line for the Enter trigger).
//   asBlock    — false → repl.push(line)  (interactive: expressions echo their
//                repr, statements like x=5 stay silent) — the Enter-key path.
//                true  → repl.runcode(line) over a (possibly multi-line) block —
//                the "evaluate selection" path. Mirrors the Windows "multiline"
//                flag exactly.
// Captures stdout/stderr the same way the Windows worker did (redirect to
// io.StringIO around the push/runcode). Variable state persists across calls.
EvalResult evalLine(const std::string &line, bool asBlock);

// Tear down the interpreter (best-effort; called at host shutdown).
void finalize();

}  // namespace pyembed

#endif  // PYCALC_PYEMBED_H
