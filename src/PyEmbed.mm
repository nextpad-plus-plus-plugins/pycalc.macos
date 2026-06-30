// PyEmbed.mm — runtime-resolved embedded CPython for pycalc (macOS).
// See PyEmbed.h for the rationale (dlopen, not link-time embedding).

#include "PyEmbed.h"

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <vector>
#include <string>

// ── Minimal CPython C-API typedefs (we never include Python.h) ───────────────
// Only the handful of stable functions pycalc needs. PyObject* is opaque here.
namespace {

typedef void  PyObject;
typedef long  Py_ssize_t_compat;  // not used directly; kept for clarity

// Function-pointer typedefs for the bound symbols.
typedef void        (*FN_Py_InitializeEx)(int);
typedef int         (*FN_Py_IsInitialized)(void);
typedef int         (*FN_Py_FinalizeEx)(void);
typedef void        (*FN_Py_Finalize)(void);
typedef PyObject*   (*FN_PyImport_AddModule)(const char*);
typedef PyObject*   (*FN_PyImport_ImportModule)(const char*);
typedef PyObject*   (*FN_PyModule_GetDict)(PyObject*);
typedef PyObject*   (*FN_PyRun_String)(const char*, int, PyObject*, PyObject*);
typedef PyObject*   (*FN_PyObject_GetAttrString)(PyObject*, const char*);
typedef int         (*FN_PyObject_SetAttrString)(PyObject*, const char*, PyObject*);
typedef PyObject*   (*FN_PyObject_CallObject)(PyObject*, PyObject*);
typedef PyObject*   (*FN_PyObject_CallFunctionObjArgs)(PyObject*, ...);
typedef PyObject*   (*FN_PyUnicode_FromString)(const char*);
typedef const char* (*FN_PyUnicode_AsUTF8)(PyObject*);
typedef PyObject*   (*FN_PyDict_GetItemString)(PyObject*, const char*);
typedef int         (*FN_PyDict_SetItemString)(PyObject*, const char*, PyObject*);
typedef PyObject*   (*FN_PyDict_New)(void);
typedef void        (*FN_PyErr_Clear)(void);
typedef PyObject*   (*FN_PyErr_Occurred)(void);
typedef void        (*FN_PyErr_Print)(void);
typedef void        (*FN_Py_IncRef)(PyObject*);
typedef void        (*FN_Py_DecRef)(PyObject*);
typedef const char* (*FN_Py_GetVersion)(void);

// Py_eval_input / Py_file_input / Py_single_input start-token constants are
// part of the stable ABI (graminit.h): 256/257/258 across all 3.x.
constexpr int PY_FILE_INPUT = 257;

struct PyAPI {
    void *handle = nullptr;
    FN_Py_InitializeEx           Py_InitializeEx = nullptr;
    FN_Py_IsInitialized          Py_IsInitialized = nullptr;
    FN_Py_FinalizeEx             Py_FinalizeEx = nullptr;
    FN_Py_Finalize               Py_Finalize = nullptr;
    FN_PyImport_AddModule        PyImport_AddModule = nullptr;
    FN_PyImport_ImportModule     PyImport_ImportModule = nullptr;
    FN_PyModule_GetDict          PyModule_GetDict = nullptr;
    FN_PyRun_String              PyRun_String = nullptr;
    FN_PyObject_GetAttrString    PyObject_GetAttrString = nullptr;
    FN_PyObject_SetAttrString    PyObject_SetAttrString = nullptr;
    FN_PyObject_CallObject       PyObject_CallObject = nullptr;
    FN_PyUnicode_FromString      PyUnicode_FromString = nullptr;
    FN_PyUnicode_AsUTF8          PyUnicode_AsUTF8 = nullptr;
    FN_PyDict_GetItemString      PyDict_GetItemString = nullptr;
    FN_PyDict_SetItemString      PyDict_SetItemString = nullptr;
    FN_PyDict_New                PyDict_New = nullptr;
    FN_PyErr_Clear               PyErr_Clear = nullptr;
    FN_PyErr_Occurred            PyErr_Occurred = nullptr;
    FN_Py_IncRef                 Py_IncRef = nullptr;
    FN_Py_DecRef                 Py_DecRef = nullptr;
    FN_Py_GetVersion             Py_GetVersion = nullptr;
};

PyAPI gApi;
bool  gReady = false;
std::string gLibPath;
std::string gVersion;

// The persistent namespace dict that backs our REPL (borrowed ref to
// __main__.__dict__). Variables defined here survive across evalLine() calls.
PyObject *gMainDict = nullptr;
// The code.InteractiveConsole instance + bound methods (strong refs).
PyObject *gConsole = nullptr;

// ── dlsym binding ────────────────────────────────────────────────────────────
template <typename T>
bool bind(void *h, const char *name, T &out) {
    out = reinterpret_cast<T>(dlsym(h, name));
    return out != nullptr;
}

bool bindAll(void *h, std::string &missing) {
    bool ok = true;
    auto need = [&](const char *n, auto &slot) {
        if (!bind(h, n, slot)) { if (!missing.empty()) missing += ", "; missing += n; ok = false; }
    };
    need("Py_InitializeEx",           gApi.Py_InitializeEx);
    need("Py_IsInitialized",          gApi.Py_IsInitialized);
    need("Py_Finalize",               gApi.Py_Finalize);
    need("PyImport_AddModule",        gApi.PyImport_AddModule);
    need("PyImport_ImportModule",     gApi.PyImport_ImportModule);
    need("PyModule_GetDict",          gApi.PyModule_GetDict);
    need("PyRun_String",              gApi.PyRun_String);
    need("PyObject_GetAttrString",    gApi.PyObject_GetAttrString);
    need("PyObject_SetAttrString",    gApi.PyObject_SetAttrString);
    need("PyObject_CallObject",       gApi.PyObject_CallObject);
    need("PyUnicode_FromString",      gApi.PyUnicode_FromString);
    need("PyUnicode_AsUTF8",          gApi.PyUnicode_AsUTF8);
    need("PyDict_GetItemString",      gApi.PyDict_GetItemString);
    need("PyDict_SetItemString",      gApi.PyDict_SetItemString);
    need("PyDict_New",                gApi.PyDict_New);
    need("PyErr_Clear",               gApi.PyErr_Clear);
    need("PyErr_Occurred",            gApi.PyErr_Occurred);
    need("Py_IncRef",                 gApi.Py_IncRef);
    need("Py_DecRef",                 gApi.Py_DecRef);
    need("Py_GetVersion",             gApi.Py_GetVersion);
    // Optional / version-dependent: Py_FinalizeEx (3.6+) is nice-to-have.
    bind(h, "Py_FinalizeEx", gApi.Py_FinalizeEx);
    return ok;
}

// ── candidate library discovery ──────────────────────────────────────────────
// Returns an ordered, de-duplicated list of dylib/framework paths to try.
// Strategy: prefer a real shared library (libpython3.x.dylib), then the
// framework binaries (which are also Mach-O dylibs and dlopen-able directly).
std::vector<std::string> candidatePaths() {
    std::vector<std::string> out;
    auto add = [&](const std::string &p) {
        if (p.empty()) return;
        for (const auto &e : out) if (e == p) return;
        out.push_back(p);
    };
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];

        // Roots that commonly contain a Python framework or lib dir.
        // Order = robustness preference. CLT framework is the most stable
        // system location; Homebrew next; the active Xcode last (its path can
        // live on a removable volume).
        NSArray<NSString *> *fwRoots = @[
            @"/Library/Developer/CommandLineTools/Library/Frameworks",
            @"/Library/Frameworks",
            @"/System/Library/Frameworks",
            @"/opt/homebrew/Frameworks",
            @"/usr/local/Frameworks",
            @"/opt/homebrew/opt",        // homebrew python@3.x kegs (Cellar symlinks)
            @"/usr/local/opt",
        ];
        // Probe versions newest→oldest so we pick a modern interpreter if several exist.
        NSArray<NSString *> *vers = @[ @"3.13", @"3.12", @"3.11", @"3.10", @"3.9", @"3.8" ];

        // (a) Python3.framework / Python.framework binaries.
        for (NSString *root in fwRoots) {
            for (NSString *fwName in @[ @"Python3.framework", @"Python.framework" ]) {
                for (NSString *v in vers) {
                    // Framework binary name matches the framework dir name (no ext).
                    NSString *base = [fwName stringByDeletingPathExtension]; // "Python3"/"Python"
                    NSString *p = [NSString stringWithFormat:@"%@/%@/Versions/%@/%@",
                                   root, fwName, v, base];
                    if ([fm fileExistsAtPath:p]) add(std::string(p.UTF8String));
                }
                // "Current" symlink fallback.
                NSString *base = [fwName stringByDeletingPathExtension];
                NSString *p = [NSString stringWithFormat:@"%@/%@/Versions/Current/%@",
                               root, fwName, base];
                if ([fm fileExistsAtPath:p]) add(std::string(p.UTF8String));
            }
        }

        // (b) Homebrew python@3.x kegs ship Python.framework under the keg.
        for (NSString *optRoot in @[ @"/opt/homebrew/opt", @"/usr/local/opt" ]) {
            for (NSString *v in vers) {
                NSString *keg = [NSString stringWithFormat:@"python@%@", v];
                NSString *p = [NSString stringWithFormat:
                    @"%@/%@/Frameworks/Python.framework/Versions/%@/Python", optRoot, keg, v];
                if ([fm fileExistsAtPath:p]) add(std::string(p.UTF8String));
            }
        }

        // (c) Plain libpython dylibs in common lib dirs (covers non-framework builds).
        NSArray<NSString *> *libDirs = @[
            @"/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/Current/lib",
            @"/opt/homebrew/lib", @"/usr/local/lib", @"/usr/lib",
        ];
        for (NSString *dir in libDirs) {
            for (NSString *v in vers) {
                add(std::string([NSString stringWithFormat:@"%@/libpython%@.dylib", dir, v].UTF8String));
                add(std::string([NSString stringWithFormat:@"%@/libpython%@m.dylib", dir, v].UTF8String));
            }
        }

        // (d) Derive from `python3` on PATH: ask it for its LIBDIR + LDLIBRARY.
        // This catches a Python in a venv/pyenv/conda or any nonstandard prefix.
        @try {
            NSString *probe =
                @"import sysconfig,os;"
                 "ld=sysconfig.get_config_var('LIBDIR') or '';"
                 "fw=sysconfig.get_config_var('PYTHONFRAMEWORKPREFIX') or '';"
                 "fn=sysconfig.get_config_var('PYTHONFRAMEWORK') or '';"
                 "ver=sysconfig.get_config_var('VERSION') or '';"
                 "ldl=sysconfig.get_config_var('LDLIBRARY') or '';"
                 "print(ld);print(fw);print(fn);print(ver);print(ldl);"
                 "print(os.path.join(ld, ldl) if ld and ldl else '')";
            NSTask *task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
            task.arguments = @[ @"python3", @"-c", probe ];
            NSPipe *pipe = [NSPipe pipe];
            task.standardOutput = pipe;
            task.standardError = [NSPipe pipe];
            NSError *err = nil;
            if ([task launchAndReturnError:&err]) {
                NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
                [task waitUntilExit];
                NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                NSArray<NSString *> *ln = [s componentsSeparatedByString:@"\n"];
                NSString *libdir = ln.count > 0 ? ln[0] : @"";
                NSString *fwpref = ln.count > 1 ? ln[1] : @"";
                NSString *fwname = ln.count > 2 ? ln[2] : @"";
                NSString *ver    = ln.count > 3 ? ln[3] : @"";
                NSString *full   = ln.count > 5 ? ln[5] : @"";
                // Full LIBDIR/LDLIBRARY (e.g. .../Python3) — the framework binary.
                if (full.length) { NSString *t=[full stringByExpandingTildeInPath]; if([fm fileExistsAtPath:t]) add(std::string(t.UTF8String)); }
                // Framework binary from PYTHONFRAMEWORKPREFIX + name + version.
                if (fwpref.length && fwname.length && ver.length) {
                    NSString *p = [NSString stringWithFormat:@"%@/%@.framework/Versions/%@/%@",
                                   fwpref, fwname, ver, fwname];
                    if ([fm fileExistsAtPath:p]) add(std::string(p.UTF8String));
                }
                // libpythonX.Y.dylib in LIBDIR.
                if (libdir.length && ver.length) {
                    add(std::string([NSString stringWithFormat:@"%@/libpython%@.dylib", libdir, ver].UTF8String));
                }
            }
        } @catch (__unused NSException *ex) { /* env without python3 — fine */ }
    }
    return out;
}

// Run a snippet in the persistent namespace; returns false if Python raised.
bool runInMain(const char *code) {
    if (!gApi.PyRun_String || !gMainDict) return false;
    PyObject *r = gApi.PyRun_String(code, PY_FILE_INPUT, gMainDict, gMainDict);
    if (!r) {
        if (gApi.PyErr_Clear) gApi.PyErr_Clear();
        return false;
    }
    gApi.Py_DecRef(r);
    return true;
}

// The persistent REPL bootstrap — a faithful port of the Windows worker's init
// string. Sets up code.InteractiveConsole + a silenced stdin/input, and an
// `__pycalc_eval(multiline, line)` helper that mirrors the Windows interact():
//   • redirects stdout to an io.StringIO for the duration of the push/runcode,
//   • multiline==1 → resetbuffer()+runcode(line); else push(line),
//   • returns the captured stdout (minus the bare echo of the input line),
//   • exceptions are written to stderr (repr) and returned via __pycalc_err.
const char *kBootstrap = R"PYCALC(
import sys, code
from io import StringIO

# Silence input()/stdin like the Windows build (a calculator never blocks on input).
input = lambda *a, **k: ""
try:
    sys.stdin = StringIO()
except Exception:
    pass

__pycalc_repl = code.InteractiveConsole(locals=globals())
__pycalc_out = ""
__pycalc_err = ""

def __pycalc_eval(multiline, line):
    global __pycalc_out, __pycalc_err, __pycalc_repl
    __pycalc_out = ""
    __pycalc_err = ""
    line = line.rstrip("\r\n")
    out = StringIO()
    err = StringIO()
    old_out, old_err = sys.stdout, sys.stderr
    sys.stdout, sys.stderr = out, err
    try:
        try:
            if multiline:
                __pycalc_repl.resetbuffer()
                __pycalc_repl.runcode(line)
            else:
                # InteractiveConsole.push compiles+runs; expression results echo
                # their repr, statements (x=5) stay silent — exactly like the
                # Windows plugin. push() returns True if more input is needed
                # (incomplete statement) — then there is simply no output.
                __pycalc_repl.push(line)
        except BaseException as e:
            sys.stderr.write(repr(e))
    finally:
        sys.stdout, sys.stderr = old_out, old_err
    buf = out.getvalue()
    # Drop the trivial echo of the input itself (Windows did the same).
    if buf == (line.strip() + "\n"):
        buf = ""
    __pycalc_out = buf
    __pycalc_err = err.getvalue()
)PYCALC";

}  // namespace

// ── public API ───────────────────────────────────────────────────────────────
namespace pyembed {

bool isReady() { return gReady; }
std::string loadedLibraryPath() { return gLibPath; }
std::string pythonVersion() { return gVersion; }

bool ensureInitialized(std::string &outError, std::string &outLib) {
    if (gReady) { outLib = gLibPath; return true; }

    std::vector<std::string> tried;
    std::string lastBindMiss;
    void *handle = nullptr;
    std::string chosen;

    for (const auto &p : candidatePaths()) {
        tried.push_back(p);
        // RTLD_GLOBAL so the interpreter's own dependent symbols (and any C
        // extension modules it later loads) resolve against this image.
        void *h = dlopen(p.c_str(), RTLD_NOW | RTLD_GLOBAL);
        if (!h) continue;
        std::string miss;
        // Bind against THIS handle (also probes the global namespace as fallback).
        if (bindAll(h, miss)) { handle = h; chosen = p; break; }
        lastBindMiss = miss;
        dlclose(h);
    }

    if (!handle) {
        std::string msg = "No usable Python 3 runtime found. Tried:\n";
        for (const auto &t : tried) msg += "  " + t + "\n";
        if (tried.empty()) msg += "  (no candidate paths)\n";
        if (!lastBindMiss.empty())
            msg += "A library loaded but lacked required symbols: " + lastBindMiss + "\n";
        msg += "Install Python 3.8+ (e.g. `brew install python3`, the python.org "
               "installer, or `xcode-select --install`).";
        outError = msg;
        return false;
    }

    gApi.handle = handle;

    if (gApi.Py_IsInitialized && !gApi.Py_IsInitialized()) {
        // Py_InitializeEx(0): don't install signal handlers (we're a plugin
        // inside the host's process — must not steal SIGINT etc.).
        gApi.Py_InitializeEx(0);
    }
    if (!gApi.Py_IsInitialized || !gApi.Py_IsInitialized()) {
        outError = "Py_Initialize failed for " + chosen;
        dlclose(handle);
        gApi = PyAPI{};
        return false;
    }

    // __main__.__dict__ is our persistent namespace.
    PyObject *mainMod = gApi.PyImport_AddModule("__main__");
    if (!mainMod) { outError = "PyImport_AddModule(__main__) failed"; return false; }
    gMainDict = gApi.PyModule_GetDict(mainMod);  // borrowed
    if (!gMainDict) { outError = "PyModule_GetDict(__main__) failed"; return false; }

    if (!runInMain(kBootstrap)) {
        outError = "Failed to initialize the embedded REPL (bootstrap error).";
        return false;
    }

    if (gApi.Py_GetVersion) {
        const char *v = gApi.Py_GetVersion();   // e.g. "3.9.6 (...) [Clang ...]"
        if (v) {
            std::string s(v);
            size_t sp = s.find(' ');
            gVersion = (sp == std::string::npos) ? s : s.substr(0, sp);
        }
    }

    gReady = true;
    gLibPath = chosen;
    outLib = chosen;
    return true;
}

EvalResult evalLine(const std::string &line, bool asBlock) {
    EvalResult r;
    std::string err, lib;
    if (!gReady && !ensureInitialized(err, lib)) {
        r.ok = false;
        r.err = err;
        return r;
    }
    if (!gApi.PyRun_String || !gMainDict) { r.ok = false; r.err = "Python API unavailable"; return r; }

    // Stash the source line as a Python str in the namespace, then call the
    // helper — avoids any quoting/escaping of arbitrary user input into source.
    PyObject *pyLine = gApi.PyUnicode_FromString(line.c_str());
    if (!pyLine) {
        if (gApi.PyErr_Clear) gApi.PyErr_Clear();
        r.ok = false; r.err = "Could not encode input"; return r;
    }
    gApi.PyDict_SetItemString(gMainDict, "__pycalc_line", pyLine);
    gApi.Py_DecRef(pyLine);

    char call[64];
    snprintf(call, sizeof(call), "__pycalc_eval(%d, __pycalc_line)", asBlock ? 1 : 0);
    if (!runInMain(call)) {
        // A failure here is in our harness, not user code (user errors are
        // captured into __pycalc_err). Report defensively.
        r.ok = false;
        r.err = "Internal evaluation error.";
        return r;
    }

    // Read back captured stdout / stderr strings.
    auto readStr = [&](const char *name) -> std::string {
        PyObject *o = gApi.PyDict_GetItemString(gMainDict, name);  // borrowed
        if (!o) return "";
        const char *c = gApi.PyUnicode_AsUTF8(o);
        return c ? std::string(c) : "";
    };
    r.out = readStr("__pycalc_out");
    r.err = readStr("__pycalc_err");
    r.ok = true;
    return r;
}

void finalize() {
    if (!gReady) return;
    if (gApi.Py_FinalizeEx) gApi.Py_FinalizeEx();
    else if (gApi.Py_Finalize) gApi.Py_Finalize();
    gReady = false;
    gMainDict = nullptr;
    gConsole = nullptr;
    // Intentionally do NOT dlclose() the Python image: finalize+reinit of
    // libpython within one process is notoriously unsafe, and the host is
    // shutting down anyway.
}

}  // namespace pyembed
