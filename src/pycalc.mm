// pycalc — macOS port
// Original Windows plugin: "pycalc" (CPython-3.8-powered live calculator),
// 2024-2025. https://github.com/pycalc-plugin
//
// WHAT IT DOES (faithful to the Windows plugin)
//   A live Python calculator inside the editor. When "enabled" (default on) and
//   you press Enter, the line you JUST finished is evaluated as Python by an
//   embedded, *persistent* CPython interpreter, and the result is echoed right
//   after the new line. Because the interpreter persists, variables carry
//   across lines:  x = 10  ⏎  then  x * 2  ⏎  prints  20.  A second command,
//   "Evaluate selection", runs the current selection as a code block.
//
// ── Platform mapping (Windows → macOS) ──────────────────────────────────────
//   • Enter trigger: the Windows build reacts in beNotified to SCN_CHARADDED
//     when the added char is the EOL Return/Linefeed. The macOS host forwards
//     SCN_CHARADDED to plugins (with notification->ch), so we use the SAME
//     trigger — no global keyboard hook needed, and it is inherently gated to
//     the editor pane (never fires in Find/Replace fields or dialogs).
//   • Embedded CPython: the Windows build links libpython at build time and
//     runs a code.InteractiveConsole on a worker thread (with an input()
//     override + a 30 s watchdog). On macOS we *dlopen* a Python framework at
//     runtime (see PyEmbed.{h,mm} for why) and run the same InteractiveConsole
//     synchronously on the main thread. Synchronous is fine — a calculator
//     eval is instant; this also drops the Windows watchdog/threading whose
//     only purpose was the blocking input() case (which we silence anyway).
//     Persistence + the push/runcode (interactive vs block) semantics are
//     preserved exactly.
//   • Result insertion: identical to Windows — the captured stdout is inserted
//     at the caret with SCI_ADDTEXT (so it lands on the fresh line under the
//     just-evaluated expression). stderr (tracebacks) → an NSAlert toast
//     (Windows showed a transient error dialog).
//   • Enable flag persistence: Windows used the registry (HKCU\Software\pycalc
//     "enabled"). macOS uses a small INI in NPPM_GETPLUGINSCONFIGDIR.
//   • MessageBox / error toast DIALOG → NSAlert. SetTimer worker pump → not
//     needed (synchronous eval).

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include "PyEmbed.h"

#include <string>
#include <vector>
#include <fstream>
#include <sstream>

// SCK_LINEFEED is not in the host Scintilla.h (only SCK_RETURN=13). Define the
// standard Scintilla value locally so the EOL-aware trigger matches Windows.
#ifndef SCK_LINEFEED
#define SCK_LINEFEED 10
#endif

static const char *PLUGIN_NAME = "pycalc";
static const int   NB_FUNC = 4;   // Enabled | (sep) | Evaluate selection | About…

namespace {

NppData  nppData;
FuncItem funcItem[NB_FUNC];

bool gEnabled = true;          // mirrors funcItem[0] checkmark + INI "enabled"
bool gReady   = false;         // NPPN_READY seen (host menu exists)
bool gPyWarned = false;        // showed the "no Python" alert once already
std::string gConfPath;         // …/pycalc.ini

// indices into funcItem[]
constexpr int CMD_ENABLED  = 0;
constexpr int CMD_SELECTED = 2;

// ── Scintilla helpers ────────────────────────────────────────────────────────
NppHandle curScintilla() {
    int which = -1;
    nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return (which == 0) ? nppData._scintillaMainHandle
         : (which == 1) ? nppData._scintillaSecondHandle
         : nppData._scintillaMainHandle;
}
intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
}

std::string eolString(NppHandle h) {
    switch (sci(h, SCI_GETEOLMODE)) {
        case SC_EOL_CRLF: return "\r\n";
        case SC_EOL_CR:   return "\r";
        case SC_EOL_LF:   return "\n";
        default:          return "\n";
    }
}

// True when the added char is the line-terminating key for the current EOL mode
// (verbatim port of the Windows is_press_enter()).
bool isPressEnter(NppHandle h, int ch) {
    auto mode = sci(h, SCI_GETEOLMODE);
    return (ch == SCK_RETURN  && (mode == SC_EOL_CRLF || mode == SC_EOL_CR)) ||
           (ch == SCK_LINEFEED && mode == SC_EOL_LF);
}

// ── Config (INI in the plugin config dir) ────────────────────────────────────
std::string configPath() {
    @autoreleasepool {
        char buf[2048] = {0};
        nppData._sendMessage(nppData._nppHandle, NPPM_GETPLUGINSCONFIGDIR,
                             (uintptr_t)sizeof(buf), (intptr_t)buf);
        NSString *root = (buf[0] != '\0')
            ? [NSString stringWithUTF8String:buf]
            : [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                  NSUserDomainMask, YES).firstObject
                  stringByAppendingPathComponent:@"Nextpad++/plugins/Config"];
        [[NSFileManager defaultManager] createDirectoryAtPath:root
            withIntermediateDirectories:YES attributes:nil error:nil];
        return std::string([[root stringByAppendingPathComponent:@"pycalc.ini"] UTF8String]);
    }
}
std::string trimStr(const std::string &s) {
    size_t a = s.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return "";
    size_t b = s.find_last_not_of(" \t\r\n");
    return s.substr(a, b - a + 1);
}
std::string iniGet(const std::string &key, const std::string &dflt) {
    std::ifstream f(gConfPath);
    if (!f.is_open()) return dflt;
    std::string line, section;
    while (std::getline(f, line)) {
        std::string t = trimStr(line);
        if (t.empty() || t[0] == ';' || t[0] == '#') continue;
        if (t.front() == '[' && t.back() == ']') { section = t.substr(1, t.size() - 2); continue; }
        if (section != "pycalc") continue;
        size_t eq = t.find('=');
        if (eq == std::string::npos) continue;
        if (trimStr(t.substr(0, eq)) == key) return trimStr(t.substr(eq + 1));
    }
    return dflt;
}
void iniWriteAll() {
    std::ofstream f(gConfPath, std::ios::trunc);
    if (!f.is_open()) return;
    f << "[pycalc]\n";
    f << "enabled=" << (gEnabled ? "1" : "0") << "\n";
}

// ── Error surface (replaces the Win32 error toast DIALOG) ────────────────────
void showError(NSString *title, NSString *msg) {
    @autoreleasepool {
        dispatch_block_t show = ^{
            NSAlert *a = [[NSAlert alloc] init];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = title;
            a.informativeText = msg;
            [a addButtonWithTitle:@"OK"];
            [a runModal];
        };
        if ([NSThread isMainThread]) show();
        else dispatch_async(dispatch_get_main_queue(), show);
    }
}

// Ensure Python is up; on failure show a one-time install hint and return false.
bool ensurePython() {
    if (pyembed::isReady()) return true;
    std::string err, lib;
    if (pyembed::ensureInitialized(err, lib)) return true;
    if (!gPyWarned) {
        gPyWarned = true;
        showError(@"pycalc: Python not found",
                  [NSString stringWithUTF8String:err.c_str()]);
    }
    return false;
}

// ── Core evaluation (faithful to Windows execute_python_code + print_result) ─
// Evaluates `code` (one line, or a selection block) and inserts captured stdout
// at the caret; stderr → alert. The macOS host editor is UTF-8 throughout, so
// (unlike Windows) no ANSI⇄UTF-8 transcoding is needed.
void evaluateAndInsert(NppHandle h, const std::string &code, bool asBlock) {
    if (!ensurePython()) return;

    pyembed::EvalResult res = pyembed::evalLine(code, asBlock);

    if (!res.err.empty()) {
        // Trim a trailing newline for a tidy dialog.
        std::string e = res.err;
        while (!e.empty() && (e.back() == '\n' || e.back() == '\r')) e.pop_back();
        showError(@"pycalc", [NSString stringWithUTF8String:e.c_str()]);
    }

    if (!res.out.empty()) {
        sci(h, SCI_ADDTEXT, (uintptr_t)res.out.size(), (intptr_t)res.out.c_str());
    }
}

// ── Enter trigger (verbatim port of Windows on_key_press) ────────────────────
// On the Return that finishes a line, grab the line ABOVE the new caret (the one
// we just completed) and evaluate it interactively.
void onCharAdded(int ch) {
    if (!gEnabled) return;
    NppHandle h = curScintilla();
    if (!h) return;
    if (!isPressEnter(h, ch)) return;
    if (sci(h, SCI_GETREADONLY)) return;

    auto pos  = sci(h, SCI_GETCURRENTPOS);
    auto line = sci(h, SCI_LINEFROMPOSITION, (uintptr_t)pos) - 1;   // the finished line
    if (line < 0) return;
    auto length = sci(h, SCI_LINELENGTH, (uintptr_t)line);
    if (length < 1) return;

    std::string code((size_t)length, '\0');
    sci(h, SCI_GETLINE, (uintptr_t)line, (intptr_t)code.data());
    // SCI_GETLINE includes the trailing EOL; the REPL helper rstrips it.

    evaluateAndInsert(h, code, /*asBlock=*/false);
}

// ── "Evaluate selection" command (verbatim port of Windows calc_selected) ────
void cmdEvaluateSelection() {
    @autoreleasepool {
        NppHandle h = curScintilla();
        if (!h) return;
        if (sci(h, SCI_GETREADONLY)) return;

        auto length = sci(h, SCI_GETSELTEXT);   // length incl. NUL on this build
        if (length < 1) return;
        std::string code((size_t)length, '\0');
        sci(h, SCI_GETSELTEXT, 0, (intptr_t)code.data());
        // Drop a trailing NUL if present.
        if (!code.empty() && code.back() == '\0') code.pop_back();
        if (trimStr(code).empty()) return;

        // Collapse the selection to its end and ensure we're on a fresh line so
        // the result lands below (matches the Windows behavior).
        auto selEnd = sci(h, SCI_GETSELECTIONEND);
        sci(h, SCI_SETEMPTYSELECTION, (uintptr_t)selEnd);
        if (code.back() != '\n' && code.back() != '\r') {
            std::string eol = eolString(h);
            sci(h, SCI_ADDTEXT, (uintptr_t)eol.size(), (intptr_t)eol.c_str());
        }

        evaluateAndInsert(h, code, /*asBlock=*/true);
    }
}

// ── Enable toggle (port of Windows enabled_toggle) ───────────────────────────
void applyMenuCheck() {
    if (gReady)
        nppData._sendMessage(nppData._nppHandle, NPPM_SETMENUITEMCHECK,
                             (uintptr_t)funcItem[CMD_ENABLED]._cmdID, gEnabled ? 1 : 0);
}
void cmdToggleEnabled() {
    gEnabled = !gEnabled;
    applyMenuCheck();
    iniWriteAll();
}

}  // namespace

// ── About dialog (programmatic AppKit) ───────────────────────────────────────
@interface PyCalcAbout : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@end
@implementation PyCalcAbout
- (void)run {
    NSRect rc = NSMakeRect(0, 0, 460, 250);
    self.window = [[NSWindow alloc] initWithContentRect:rc
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
          backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"About pycalc";
    self.window.delegate = self;
    [self.window setReleasedWhenClosed:NO];
    NSView *v = self.window.contentView;

    NSTextField *title = [NSTextField labelWithString:@"pycalc (macOS)"];
    title.font = [NSFont boldSystemFontOfSize:15];
    title.frame = NSMakeRect(20, 206, 420, 22);
    title.alignment = NSTextAlignmentCenter;
    [v addSubview:title];

    NSString *pyLine = pyembed::isReady()
        ? [NSString stringWithFormat:@"Embedded Python %s\n%s",
              pyembed::pythonVersion().c_str(), pyembed::loadedLibraryPath().c_str()]
        : @"Embedded Python: not yet loaded (loads on first use).";
    NSTextField *py = [NSTextField wrappingLabelWithString:pyLine];
    py.frame = NSMakeRect(20, 150, 420, 48);
    py.alignment = NSTextAlignmentCenter;
    py.textColor = [NSColor secondaryLabelColor];
    py.font = [NSFont systemFontOfSize:11];
    [v addSubview:py];

    NSTextField *desc = [NSTextField wrappingLabelWithString:
        @"A live Python calculator. With pycalc enabled, press Enter to evaluate "
         "the line you just finished; the result is printed below. Variables "
         "persist across lines (x = 10  ⏎  then  x * 2  ⏎  →  20). "
         "Use \"Evaluate selection\" to run a selected block."];
    desc.frame = NSMakeRect(30, 78, 400, 70);
    desc.alignment = NSTextAlignmentCenter;
    [v addSubview:desc];

    NSButton *gh = [NSButton buttonWithTitle:@"Project on GitHub"
                                      target:self action:@selector(openGitHub:)];
    gh.bezelStyle = NSBezelStyleInline;
    gh.bordered = NO;
    gh.attributedTitle = [[NSAttributedString alloc] initWithString:@"Project on GitHub"
        attributes:@{ NSForegroundColorAttributeName: [NSColor linkColor],
                      NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle) }];
    gh.frame = NSMakeRect(150, 46, 160, 20);
    [v addSubview:gh];

    NSButton *close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(closeIt:)];
    close.frame = NSMakeRect(370, 12, 76, 30);
    close.keyEquivalent = @"\r";
    [v addSubview:close];

    [self.window center];
    [NSApp runModalForWindow:self.window];
    [self.window orderOut:nil];
}
- (void)openGitHub:(id)s {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/pycalc-plugin"]];
}
- (void)closeIt:(id)s { [NSApp stopModal]; }
- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }
@end

static void cmdAbout() {
    @autoreleasepool {
        PyCalcAbout *c = [[PyCalcAbout alloc] init];
        [c run];
    }
}

// ── Plugin exports ────────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    gConfPath = configPath();
    gEnabled  = (iniGet("enabled", "1") == "1");   // default ON, like Windows

    memset(funcItem, 0, sizeof(funcItem));
    strncpy(funcItem[CMD_ENABLED]._itemName, "Enabled", NPP_MENU_ITEM_SIZE - 1);
    funcItem[CMD_ENABLED]._pFunc = cmdToggleEnabled;
    funcItem[CMD_ENABLED]._init2Check = gEnabled;
    funcItem[CMD_ENABLED]._pShKey = nullptr;

    funcItem[1]._itemName[0] = '\0';               // separator
    funcItem[1]._pFunc = nullptr;

    strncpy(funcItem[CMD_SELECTED]._itemName, "Evaluate selection", NPP_MENU_ITEM_SIZE - 1);
    funcItem[CMD_SELECTED]._pFunc = cmdEvaluateSelection;
    funcItem[CMD_SELECTED]._pShKey = nullptr;

    strncpy(funcItem[3]._itemName, "About...", NPP_MENU_ITEM_SIZE - 1);
    funcItem[3]._pFunc = cmdAbout;
    funcItem[3]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = NB_FUNC;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_READY:
            gReady = true;
            applyMenuCheck();   // sync the "Enabled" checkmark
            break;
        case SCN_CHARADDED:
            onCharAdded(n->ch);
            break;
        case NPPN_SHUTDOWN:
            iniWriteAll();
            pyembed::finalize();
            break;
        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t msg, uintptr_t wParam, intptr_t lParam) {
    (void)msg; (void)wParam; (void)lParam;
    return 1;
}
