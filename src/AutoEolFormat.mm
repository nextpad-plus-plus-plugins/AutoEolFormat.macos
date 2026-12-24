// AutoEolFormat — macOS port
// Original Windows plugin: "AutoEolFormat" by Andreas Heim (GPL v3, 2018-2023).
// Delphi/Object-Pascal (VCL) source under nppPluginsWin64/AutoEolFormat/.
//
// Automatically converts the active document's EOL format (Windows CRLF / Unix
// LF / Mac CR) based on user-defined "file classes" — groups of filename
// extensions, each mapped to a target EOL — whenever a file is loaded, saved or
// renamed, or its tab is activated. Ships a Settings dialog (manage file
// classes ↔ extensions ↔ target EOL) and an About dialog.
//
// The feature is reimplemented from scratch; the Delphi sources are NOT compiled.
// What is preserved verbatim from the original behaviour:
//   • The event flow: NPPN_FILEBEFORELOAD/BEFORESAVE/BEFORESHUTDOWN block events;
//     FILEOPENED/FILELOADFAILED/FILESAVED/CANCELSHUTDOWN unblock; BUFFERACTIVATED
//     + FILESAVED check buffer changes; FILERENAMED checks file changes;
//     FILEBEFORECLOSE drops the buffer from the catalog. (Main.pas)
//   • The "buffers catalog" (bufferId → filename) so the EOL is converted only
//     once per (buffer, filename) pair, exactly like TBufferCatalog. (Main.pas)
//   • Extension matching: case-insensitive, first matching file class wins;
//     classes sorted by name. (DataModule.pas / Main.pas GetCurFileClassIdx)
//   • The INI on-disk format ([Header] Version=1.0, [Groups] Name=active, per
//     class [Name] EolFormat=<IDM> Ext1=.x …) so a config produced on Windows is
//     read here and vice-versa. The stored EolFormat is the Windows IDM command
//     id (45001/45002/45003); it is mapped to a Scintilla EOL mode for applying.
//     (DataModule.pas)
//
// Platform mapping (the only thing that changes):
//   ::SendMessage(npp,…)              → nppData._sendMessage(nppData._nppHandle,…)
//   GetFileNameExt (NPPM_GETEXTPART)  → NPPM_GETFULLCURRENTPATH → pathExtension
//   PerformMenuCommand(IDM_FORMAT_TO…)→ SCI_CONVERTEOLS + SCI_SETEOLMODE (see below)
//   TIniFile                          → plain INI reader/writer (NSString I/O)
//   VCL TfrmSettings / TfrmAbout      → programmatic AppKit modal NSWindow/NSPanel
//   GetPluginConfigDir                → NPPM_GETPLUGINSCONFIGDIR
//
// ── EOL apply route (direct Scintilla, works on every host version) ──────────
// The Windows plugin applies the EOL by sending IDM_FORMAT_TODOS/TOUNIX/TOMAC via
// NPPM_MENUCOMMAND. Newer macOS hosts dispatch the full IDM command map, but the
// direct Scintilla route — SCI_CONVERTEOLS (convert the whole document's existing
// line endings) + SCI_SETEOLMODE (mode for new text) — is version-agnostic (works
// unchanged on 1.1.3/1.1.4) and functionally identical to what IDM_FORMAT_TO*
// does on Windows, so we keep it. (NppEditorConfig.macos uses the same route.)
// The host's tab/status-bar EOL indicator is driven by Scintilla, so it updates
// as expected. In a split view showing the SAME document cloned, the EOL mode is
// also applied to the sibling pane (doc-pointer-matched), since eolMode is a
// per-view setting while the converted text is shared.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <dlfcn.h>
#include <map>
#include <string>
#include <vector>

// ── Windows EOL menu-command ids (from NppMenuCmdID.pas; IDM=40000) ───────────
// Stored in the INI for cross-platform config compatibility. IDM_FORMAT = 45000.
static const int IDM_FORMAT_TODOS  = 45001;  // Windows  CR LF
static const int IDM_FORMAT_TOUNIX = 45002;  // Unix     LF
static const int IDM_FORMAT_TOMAC  = 45003;  // Macintosh CR
static const int IDM_FORMAT_ANSI   = 45004;  // default when no EolFormat stored (= no EOL change)

// ── plugin-wide state ────────────────────────────────────────────────────────
static const char *PLUGIN_NAME = "AutoEolFormat";
static const int   nbFunc      = 2;

NppData  nppData;          // global so _sendMessage resolves everywhere
FuncItem funcItem[nbFunc];

// Mirror of Main.pas instance state.
static std::map<intptr_t, std::string> g_buffers;   // bufferId → full path (TBufferCatalog)
static bool                            g_blockEvents = false;  // FBlockEvents

// ── data model (mirror of DataModule.pas TFileClass / TSettings) ─────────────
struct FileClass {
    std::string              name;
    int                      eolFormat = IDM_FORMAT_ANSI;
    std::vector<std::string> extensions;   // stored WITH a leading dot, e.g. ".txt"
};

struct Settings {
    bool                   valid = false;
    std::vector<FileClass> classes;        // kept sorted by name (case-insensitive)
};

static Settings g_settings;

// ── small string helpers ─────────────────────────────────────────────────────
static std::string trim(const std::string &s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return "";
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

static std::string toLower(const std::string &s) {
    std::string r = s;
    std::transform(r.begin(), r.end(), r.begin(),
                   [](unsigned char c) { return (char)std::tolower(c); });
    return r;
}

static bool iEquals(const std::string &a, const std::string &b) {
    return toLower(a) == toLower(b);
}

// CompareText-style ordering used by TFileClasses.Sort (case-insensitive).
static bool classLess(const FileClass &a, const FileClass &b) {
    return toLower(a.name) < toLower(b.name);
}

static void sortClasses() {
    std::stable_sort(g_settings.classes.begin(), g_settings.classes.end(), classLess);
}

// ── platform helpers ─────────────────────────────────────────────────────────
static NppHandle currentScintilla() {
    int which = -1;
    nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return (which == 0) ? nppData._scintillaMainHandle
         : (which == 1) ? nppData._scintillaSecondHandle : 0;
}

static intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return h ? nppData._sendMessage(h, msg, w, l) : 0;
}

static intptr_t currentBufferId() {
    return nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTBUFFERID, 0, 0);
}

// Full path of the current document (UTF-8). Empty if the buffer is untitled.
static std::string fullCurrentPath() {
    char buf[4096] = {0};
    intptr_t ok = nppData._sendMessage(nppData._nppHandle, NPPM_GETFULLCURRENTPATH,
                                       (uintptr_t)sizeof(buf), (intptr_t)buf);
    if (ok == 0) return std::string();
    return std::string(buf);
}

// Filename extension of the current document, normalised to ".ext" (lower case
// comparison happens later). Mirrors GetFileNameExt which returned ".ext".
// Returns "" when there is no extension / untitled buffer.
static std::string currentFileNameExt() {
    @autoreleasepool {
        std::string path = fullCurrentPath();
        if (path.empty()) return std::string();
        NSString *p   = [NSString stringWithUTF8String:path.c_str()];
        NSString *ext = [p pathExtension];        // "txt", no dot; "" if none
        if (ext.length == 0) return std::string();
        return std::string(".") + ext.UTF8String;  // → ".txt"
    }
}

// Map a stored Windows IDM EOL command id to a Scintilla SC_EOL_* mode.
// Returns -1 for IDM_FORMAT_ANSI / anything that is not a real EOL command, in
// which case no conversion is performed (matches the Windows default that does
// nothing useful when EolFormat is ANSI).
static int eolModeForIdm(int idm) {
    switch (idm) {
        case IDM_FORMAT_TODOS:  return SC_EOL_CRLF;
        case IDM_FORMAT_TOUNIX: return SC_EOL_LF;
        case IDM_FORMAT_TOMAC:  return SC_EOL_CR;
        default:                return -1;
    }
}

// ── settings persistence (INI under NPPM_GETPLUGINSCONFIGDIR) ─────────────────
// File name = plugin name with spaces removed + ".ini" (== Windows: GetName
// stripped of spaces). AutoEolFormat has no spaces, so "AutoEolFormat.ini".
static NSString *settingsFilePath() {
    @autoreleasepool {
        char buf[2048] = {0};
        nppData._sendMessage(nppData._nppHandle, NPPM_GETPLUGINSCONFIGDIR,
                             (uintptr_t)sizeof(buf), (intptr_t)buf);
        NSString *cfgRoot = (buf[0] != '\0')
            ? [NSString stringWithUTF8String:buf]
            : [[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                  NSUserDomainMask, YES).firstObject
                  stringByAppendingPathComponent:@"Nextpad++/plugins/Config"] copy];
        [[NSFileManager defaultManager] createDirectoryAtPath:cfgRoot
                                  withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
        return [cfgRoot stringByAppendingPathComponent:@"AutoEolFormat.ini"];
    }
}

// Parse the INI into g_settings. Mirrors TSettings.LoadSettings:
//   [Header] Version must equal "1.0" (if the file exists) else settings invalid.
//   [Groups] one "ClassName=active" line per file class.
//   [ClassName] EolFormat=<idm>, Ext1=.x, Ext2=.y, …  (key names beyond EolFormat
//   are arbitrary; only the values matter, exactly like the Delphi reader).
static void loadSettings() {
    @autoreleasepool {
        g_settings.classes.clear();
        g_settings.valid = false;

        NSString *path = settingsFilePath();
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path];

        // No file yet → start with an empty-but-VALID model (Windows: a missing
        // file skips the header check and is considered valid).
        if (!exists) {
            g_settings.valid = true;
            return;
        }

        NSString *content = [NSString stringWithContentsOfFile:path
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
        if (!content)
            content = [NSString stringWithContentsOfFile:path
                                                encoding:NSWindowsCP1252StringEncoding
                                                   error:nil];
        if (!content) { g_settings.valid = true; return; }

        // Parse into sections → ordered list of (key,value) pairs.
        std::map<std::string, std::vector<std::pair<std::string, std::string>>> sections;
        std::string curSection;
        for (NSString *raw in [content componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet newlineCharacterSet]]) {
            std::string line = trim(raw.UTF8String);
            if (line.empty() || line[0] == ';' || line[0] == '#') continue;
            if (line.front() == '[' && line.back() == ']') {
                curSection = trim(line.substr(1, line.size() - 2));
                sections[curSection];   // ensure section exists even if empty
                continue;
            }
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            std::string key = trim(line.substr(0, eq));
            std::string val = trim(line.substr(eq + 1));
            sections[curSection].emplace_back(key, val);
        }

        // Header version check.
        auto headerIt = sections.find("Header");
        if (headerIt != sections.end()) {
            std::string version;
            for (auto &kv : headerIt->second)
                if (iEquals(kv.first, "Version")) { version = kv.second; break; }
            if (!iEquals(version, "1.0")) return;   // invalid → leave classes empty
        }

        // File classes from [Groups].
        auto groupsIt = sections.find("Groups");
        if (groupsIt != sections.end()) {
            for (auto &kv : groupsIt->second) {
                const std::string &className = kv.first;
                if (className.empty()) continue;
                FileClass fc;
                fc.name = className;

                auto secIt = sections.find(className);
                if (secIt != sections.end()) {
                    for (auto &e : secIt->second) {
                        if (iEquals(e.first, "EolFormat")) {
                            fc.eolFormat = atoi(e.second.c_str());
                        } else {
                            // Any other key (Ext1, Ext2, …) is a filename extension.
                            std::string ext = e.second;
                            if (!ext.empty()) fc.extensions.push_back(ext);
                        }
                    }
                }
                if (fc.eolFormat == 0) fc.eolFormat = IDM_FORMAT_ANSI;

                // De-dup extensions case-insensitively, keep sorted (TStringList).
                std::sort(fc.extensions.begin(), fc.extensions.end(),
                          [](const std::string &a, const std::string &b) { return toLower(a) < toLower(b); });
                fc.extensions.erase(std::unique(fc.extensions.begin(), fc.extensions.end(),
                                                [](const std::string &a, const std::string &b) { return iEquals(a, b); }),
                                    fc.extensions.end());
                g_settings.classes.push_back(std::move(fc));
            }
        }

        sortClasses();
        g_settings.valid = true;
    }
}

// Serialise g_settings to the INI. Mirrors TSettings.SaveSettings byte-format.
static void saveSettings() {
    @autoreleasepool {
        if (!g_settings.valid) return;

        std::string s;
        s += "[Header]\n";
        s += "Version=1.0\n";

        if (!g_settings.classes.empty()) {
            // [Groups] block.
            s += "\n[Groups]\n";
            for (auto &fc : g_settings.classes)
                s += fc.name + "=active\n";

            // One section per file class.
            for (auto &fc : g_settings.classes) {
                s += "\n[" + fc.name + "]\n";
                s += "EolFormat=" + std::to_string(fc.eolFormat) + "\n";
                int n = 1;
                for (auto &ext : fc.extensions)
                    s += "Ext" + std::to_string(n++) + "=" + ext + "\n";
            }
        }

        NSString *str = [NSString stringWithUTF8String:s.c_str()];
        [str writeToFile:settingsFilePath() atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
    }
}

// ── data-model mutators used by the Settings dialog (mirror DataModule.pas) ───
static int findClassIndex(const std::string &name) {
    for (size_t i = 0; i < g_settings.classes.size(); ++i)
        if (iEquals(g_settings.classes[i].name, name)) return (int)i;
    return -1;
}

static void addFileClass(const std::string &name, int eolFormat) {
    if (!g_settings.valid) return;
    if (findClassIndex(name) != -1) return;            // no duplicates
    FileClass fc; fc.name = name; fc.eolFormat = eolFormat;
    g_settings.classes.push_back(std::move(fc));
    sortClasses();
}

static void updateFileClass(const std::string &oldName, const std::string &newName, int eolFormat) {
    if (!g_settings.valid) return;
    int idx = findClassIndex(oldName);
    if (idx == -1) return;
    g_settings.classes[idx].name      = newName;
    g_settings.classes[idx].eolFormat = eolFormat;
    sortClasses();
}

static void deleteFileClass(const std::string &name) {
    if (!g_settings.valid) return;
    int idx = findClassIndex(name);
    if (idx == -1) return;
    g_settings.classes.erase(g_settings.classes.begin() + idx);
}

// Replace a class's whole extension list (mirrors SetExtensions). Keeps the list
// sorted + de-duplicated case-insensitively like the Delphi TStringList.
static void setExtensions(const std::string &className, const std::vector<std::string> &exts) {
    if (!g_settings.valid) return;
    int idx = findClassIndex(className);
    if (idx == -1) return;
    std::vector<std::string> v = exts;
    std::sort(v.begin(), v.end(), [](const std::string &a, const std::string &b) { return toLower(a) < toLower(b); });
    v.erase(std::unique(v.begin(), v.end(), [](const std::string &a, const std::string &b) { return iEquals(a, b); }), v.end());
    g_settings.classes[idx].extensions = std::move(v);
}

// ── core matching + EOL apply (mirror Main.pas worker/test methods) ───────────
//
// GetCurFileClassIdx: index of the file class whose extension list contains the
// active document's extension, or -1. First match wins (classes are sorted).
static int curFileClassIdx() {
    if (!g_settings.valid) return -1;

    std::string ext = currentFileNameExt();     // ".txt" or ""
    if (ext.empty()) return -1;

    for (size_t c = 0; c < g_settings.classes.size(); ++c) {
        for (auto &e : g_settings.classes[c].extensions) {
            if (iEquals(e, ext)) return (int)c;
        }
    }
    return -1;
}

// SwitchToEolFormat: apply the matched class's EOL to the active document via
// Scintilla (see HOST LIMITATION note at top of file).
static void switchToEolFormat(int classIdx) {
    if (classIdx < 0 || classIdx >= (int)g_settings.classes.size()) return;
    int mode = eolModeForIdm(g_settings.classes[classIdx].eolFormat);
    if (mode < 0) return;                        // ANSI / unset → nothing to do

    NppHandle h = currentScintilla();
    if (!h) return;

    // Whole-document conversion + set the mode for subsequently typed text.
    // Wrapped in an undo action so the user can revert with the editor's Undo,
    // honouring the upstream note "you are always able to discard the changes".
    sci(h, SCI_BEGINUNDOACTION);
    sci(h, SCI_CONVERTEOLS, (uintptr_t)mode);
    sci(h, SCI_SETEOLMODE,  (uintptr_t)mode);
    sci(h, SCI_ENDUNDOACTION);

    // Split-view clone: eolMode is per VIEW, the text is per document. If the
    // other pane shows the same document (doc pointers match), set its mode
    // too so text typed there uses the new EOL. Safe on every host: if the
    // other handle routes nowhere its doc pointer reads 0 and never matches.
    NppHandle other = (h == nppData._scintillaMainHandle)
                          ? nppData._scintillaSecondHandle
                          : nppData._scintillaMainHandle;
    if (other && other != h) {
        intptr_t docA = sci(h, SCI_GETDOCPOINTER);
        intptr_t docB = sci(other, SCI_GETDOCPOINTER);
        if (docA != 0 && docA == docB)
            sci(other, SCI_SETEOLMODE, (uintptr_t)mode);
    }
}

// CheckBufferChanges: convert the EOL only if this (buffer, filename) pair hasn't
// been converted before (mirror of the TBufferCatalog gate in Main.pas).
static void checkBufferChanges() {
    int idx = curFileClassIdx();
    if (idx < 0) return;                         // MatchFileNameExt = false

    intptr_t bufId      = currentBufferId();
    std::string fileName = fullCurrentPath();

    auto it = g_buffers.find(bufId);
    bool sameKey = (it != g_buffers.end());
    bool sameVal = false;
    for (auto &kv : g_buffers) if (kv.second == fileName) { sameVal = true; break; }

    // Windows: convert unless (key already present) AND (value already present).
    if (!sameKey || !sameVal) {
        g_buffers[bufId] = fileName;             // AddOrSetValue
        switchToEolFormat(idx);
    }
}

static void removeCurrentBufferFromCatalog() {
    g_buffers.erase(currentBufferId());
}

// CheckFileChanges (after rename): drop from catalog if the new extension no
// longer matches a class, else (re)check the buffer.
static void checkFileChanges() {
    if (curFileClassIdx() < 0)
        removeCurrentBufferFromCatalog();
    else
        checkBufferChanges();
}

// Emulate DoNppnBufferActivated() — used on NPPN_READY and after the Settings
// dialog closes (Plugin.UpdateCurBuffer).
static void updateCurBuffer() {
    if (g_blockEvents) return;
    checkBufferChanges();
}

// =============================================================================
// Settings dialog (programmatic AppKit modal — replaces VCL TfrmSettings)
// =============================================================================
//
// Faithful to dialog_TfrmSettings.pas: two list boxes (file classes | filename
// extensions), the "+ / Update / -" group buttons, an "EOL format to set"
// popup, the "Group name" and "New filename extension(s)" edit fields, and a
// Close button. The data model is g_settings; edits persist on every action
// (the Delphi version saved on TSettings destruction — we save eagerly, which
// is equivalent and survives unexpected closes). On close the active document
// is re-evaluated (Plugin.LoadSettings + UpdateCurBuffer).

@interface AEFSettingsController : NSObject <NSWindowDelegate>
@end

@implementation AEFSettingsController {
    NSWindow    *_window;
    NSTableView *_groupsTable;
    NSTableView *_extTable;
    NSPopUpButton *_eolPopup;
    NSTextField *_groupNameField;
    NSTextField *_extField;
    NSButton    *_btnAddGroup;
    NSButton    *_btnUpdateGroup;
    NSButton    *_btnDeleteGroup;
    NSButton    *_btnAddExt;
    NSButton    *_btnDeleteExt;
    NSArray<NSNumber *> *_eolIdms;   // popup index → IDM command id
    BOOL         _inUpdateGUI;
}

// EOL popup entries (mirror EolFormatMappings in dialog_TfrmSettings.pas).
- (void)initEolList {
    _eolIdms = @[ @(IDM_FORMAT_TODOS), @(IDM_FORMAT_TOUNIX), @(IDM_FORMAT_TOMAC) ];
    [_eolPopup addItemWithTitle:@"Windows (CR LF)"];
    [_eolPopup addItemWithTitle:@"Unix (LF)"];
    [_eolPopup addItemWithTitle:@"Macintosh (CR)"];
    [_eolPopup selectItemAtIndex:-1];
}

- (NSTextField *)label:(NSString *)s frame:(NSRect)f to:(NSView *)v {
    NSTextField *t = [NSTextField labelWithString:s];
    t.frame = f;
    [v addSubview:t];
    return t;
}

- (NSTableView *)scrollingTableInFrame:(NSRect)f to:(NSView *)v
                                  ident:(NSString *)ident multi:(BOOL)multi {
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:f];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTableView *table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:ident];
    col.width = f.size.width - 4;
    [table addTableColumn:col];
    table.headerView = nil;
    table.allowsMultipleSelection = multi;
    table.dataSource = (id)self;
    table.delegate = (id)self;
    scroll.documentView = table;
    [v addSubview:scroll];
    return table;
}

- (void)build {
    const CGFloat W = 470, H = 430;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"AutoEolFormat";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    NSView *root = _window.contentView;

    const CGFloat listW = 200, listH = 200, topY = H - 20 - listH;
    const CGFloat leftX = 20, rightX = W - 20 - listW;

    // Column headers.
    [self label:@"File classes" frame:NSMakeRect(leftX, H - 18, listW, 16) to:root];
    [self label:@"Filename extensions" frame:NSMakeRect(rightX, H - 18, listW, 16) to:root];

    // The two list boxes.
    _groupsTable = [self scrollingTableInFrame:NSMakeRect(leftX, topY, listW, listH)
                                            to:root ident:@"group" multi:NO];
    _extTable    = [self scrollingTableInFrame:NSMakeRect(rightX, topY, listW, listH)
                                            to:root ident:@"ext" multi:YES];

    // ── left column: group +/Update/- buttons ──
    CGFloat btnY = topY - 34;
    _btnAddGroup = [NSButton buttonWithTitle:@"+" target:self action:@selector(addGroup:)];
    _btnAddGroup.frame = NSMakeRect(leftX, btnY, 40, 28);
    _btnAddGroup.toolTip = @"Add group";
    [root addSubview:_btnAddGroup];

    _btnUpdateGroup = [NSButton buttonWithTitle:@"Update" target:self action:@selector(updateGroup:)];
    _btnUpdateGroup.frame = NSMakeRect(leftX + 50, btnY, 80, 28);
    _btnUpdateGroup.toolTip = @"Update group";
    [root addSubview:_btnUpdateGroup];

    _btnDeleteGroup = [NSButton buttonWithTitle:@"-" target:self action:@selector(deleteGroup:)];
    _btnDeleteGroup.frame = NSMakeRect(leftX + listW - 40, btnY, 40, 28);
    _btnDeleteGroup.toolTip = @"Delete group";
    [root addSubview:_btnDeleteGroup];

    // ── right column: extension +/- buttons ──
    _btnAddExt = [NSButton buttonWithTitle:@"+" target:self action:@selector(addExtension:)];
    _btnAddExt.frame = NSMakeRect(rightX, btnY, 40, 28);
    _btnAddExt.toolTip = @"Add extension";
    [root addSubview:_btnAddExt];

    _btnDeleteExt = [NSButton buttonWithTitle:@"-" target:self action:@selector(deleteExtension:)];
    _btnDeleteExt.frame = NSMakeRect(rightX + listW - 40, btnY, 40, 28);
    _btnDeleteExt.toolTip = @"Delete extension";
    [root addSubview:_btnDeleteExt];

    // ── left column: Group name + EOL format ──
    CGFloat fieldY = btnY - 50;
    [self label:@"Group name" frame:NSMakeRect(leftX, fieldY + 22, listW, 16) to:root];
    _groupNameField = [[NSTextField alloc] initWithFrame:NSMakeRect(leftX, fieldY, listW, 22)];
    _groupNameField.delegate = (id)self;
    [root addSubview:_groupNameField];

    [self label:@"EOL format to set" frame:NSMakeRect(leftX, fieldY - 28, listW, 16) to:root];
    _eolPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(leftX, fieldY - 52, listW, 24) pullsDown:NO];
    _eolPopup.target = self;
    _eolPopup.action = @selector(eolChanged:);
    [root addSubview:_eolPopup];
    [self initEolList];

    // ── right column: New filename extension(s) ──
    [self label:@"New filename extension(s)" frame:NSMakeRect(rightX, fieldY + 22, listW, 16) to:root];
    _extField = [[NSTextField alloc] initWithFrame:NSMakeRect(rightX, fieldY, listW, 22)];
    _extField.delegate = (id)self;
    _extField.toolTip = @"Separate multiple extensions by semicolon";
    [root addSubview:_extField];

    // ── Close ──
    NSButton *close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(closeDialog:)];
    close.frame = NSMakeRect(W - 20 - 95, 16, 95, 30);
    close.keyEquivalent = @"\e";
    [root addSubview:close];

    // Initial state: select first class (Windows shows the first group).
    if (!g_settings.classes.empty()) {
        [_groupsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    }
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

// ── helpers bridging the data model to the controls ──
- (NSInteger)selectedGroupRow { return _groupsTable.selectedRow; }

- (void)refreshExtensionsForSelectedGroup {
    [_extTable reloadData];
    NSInteger g = [self selectedGroupRow];
    if (g >= 0 && g < (NSInteger)g_settings.classes.size() &&
        !g_settings.classes[g].extensions.empty()) {
        [_extTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    }
}

// Mirror of UpdateGUI: refresh the name field + EOL popup from the selected
// class and recompute button enablement. SkipControls excludes controls the
// caller already set (passed as string tokens).
- (void)updateGUISkipping:(NSArray<NSString *> *)skip {
    if (_inUpdateGUI) return;
    _inUpdateGUI = YES;

    NSInteger g = [self selectedGroupRow];
    BOOL hasGroup = (g >= 0 && g < (NSInteger)g_settings.classes.size());

    if (![skip containsObject:@"name"] && hasGroup)
        _groupNameField.stringValue = [NSString stringWithUTF8String:g_settings.classes[g].name.c_str()];

    if (![skip containsObject:@"eol"] && hasGroup) {
        int idm = g_settings.classes[g].eolFormat;
        NSInteger sel = -1;
        for (NSUInteger i = 0; i < _eolIdms.count; ++i)
            if (_eolIdms[i].intValue == idm) { sel = (NSInteger)i; break; }
        [_eolPopup selectItemAtIndex:sel];
    }

    std::string nameText = trim(_groupNameField.stringValue.UTF8String);
    BOOL nameNonEmpty = !nameText.empty();
    BOOL eolChosen    = (_eolPopup.indexOfSelectedItem >= 0);
    std::string selName = hasGroup ? g_settings.classes[g].name : std::string();

    _btnAddGroup.enabled    = nameNonEmpty && eolChosen &&
                              (!hasGroup || !iEquals(nameText, selName));
    _btnDeleteGroup.enabled = hasGroup;
    _btnUpdateGroup.enabled = hasGroup && nameNonEmpty && eolChosen;
    _btnAddExt.enabled      = !trim(_extField.stringValue.UTF8String).empty() && hasGroup;
    _btnDeleteExt.enabled   = (_extTable.selectedRow >= 0);

    _inUpdateGUI = NO;
}

- (int)selectedEolIdm {
    NSInteger i = _eolPopup.indexOfSelectedItem;
    if (i < 0 || i >= (NSInteger)_eolIdms.count) return IDM_FORMAT_ANSI;
    return _eolIdms[(NSUInteger)i].intValue;
}

// Reselect a class by name after the list is re-sorted, and reload the table.
- (void)reloadGroupsSelecting:(const std::string &)name {
    [_groupsTable reloadData];
    int idx = findClassIndex(name);
    if (idx >= 0)
        [_groupsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:idx] byExtendingSelection:NO];
}

// ── button actions (mirror dialog_TfrmSettings.pas handlers) ──
- (void)addGroup:(id)sender {
    if (!g_settings.valid) return;
    std::string name = trim(_groupNameField.stringValue.UTF8String);
    if (name.empty()) return;
    if (findClassIndex(name) == -1) {           // only if not already present
        addFileClass(name, [self selectedEolIdm]);
        saveSettings();
        [self reloadGroupsSelecting:name];
    }
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

- (void)updateGroup:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;
    std::string oldName = g_settings.classes[g].name;
    std::string newName = trim(_groupNameField.stringValue.UTF8String);
    if (newName.empty()) return;
    // Allow if the name is unchanged or no other class already uses it.
    int collide = findClassIndex(newName);
    if (iEquals(oldName, newName) || collide == -1 || collide == (int)g) {
        updateFileClass(oldName, newName, [self selectedEolIdm]);
        saveSettings();
        [self reloadGroupsSelecting:newName];
    }
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

- (void)deleteGroup:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;
    deleteFileClass(g_settings.classes[g].name);
    saveSettings();

    [_groupsTable reloadData];
    _groupNameField.stringValue = @"";
    [_eolPopup selectItemAtIndex:-1];
    if (!g_settings.classes.empty())
        [_groupsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

- (void)addExtension:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;

    // Start from the class's current list, add the validated new ones.
    std::vector<std::string> list = g_settings.classes[g].extensions;
    std::string firstAdded;

    NSString *text = _extField.stringValue;
    for (NSString *piece in [text componentsSeparatedByString:@";"]) {
        std::string raw = trim(piece.UTF8String);
        if (raw.empty()) continue;
        // Validate filename chars (mirror TPath.IsValidFileNameChar — reject
        // path separators and the reserved Windows set).
        bool ok = true;
        for (char c : raw) {
            if (c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' ||
                c == '"' || c == '<' || c == '>' || c == '|' || (unsigned char)c < 0x20) {
                ok = false; break;
            }
        }
        if (!ok) continue;
        // ".X" with any embedded dots removed, exactly like the Delphi version.
        std::string noDots;
        for (char c : raw) if (c != '.') noDots += c;
        if (noDots.empty()) continue;
        std::string ext = "." + noDots;
        if (firstAdded.empty()) firstAdded = ext;
        list.push_back(ext);
    }

    setExtensions(g_settings.classes[g].name, list);
    saveSettings();
    _extField.stringValue = @"";
    [_extTable reloadData];

    // Select the first newly-added extension (mirrors the Delphi selection).
    if (!firstAdded.empty()) {
        for (size_t i = 0; i < g_settings.classes[g].extensions.size(); ++i)
            if (iEquals(g_settings.classes[g].extensions[i], firstAdded)) {
                [_extTable selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
                break;
            }
    }
    [self updateGUISkipping:@[]];
}

- (void)deleteExtension:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;

    NSIndexSet *sel = _extTable.selectedRowIndexes;
    std::vector<std::string> &exts = g_settings.classes[g].extensions;
    std::vector<std::string> remaining;
    for (size_t i = 0; i < exts.size(); ++i)
        if (![sel containsIndex:i]) remaining.push_back(exts[i]);

    setExtensions(g_settings.classes[g].name, remaining);
    saveSettings();
    _extField.stringValue = @"";
    [_extTable reloadData];
    if (!g_settings.classes[g].extensions.empty())
        [_extTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self updateGUISkipping:@[]];
}

- (void)eolChanged:(id)sender   { [self updateGUISkipping:@[@"name", @"eol"]]; }

- (void)closeDialog:(id)sender  { [_window close]; }

// ── NSControl/text + table delegates ──
- (void)controlTextDidChange:(NSNotification *)n {
    if (n.object == _groupNameField || n.object == _extField)
        [self updateGUISkipping:@[@"name", @"eol"]];
}

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    if (n.object == _groupsTable) {
        [self refreshExtensionsForSelectedGroup];
        [self updateGUISkipping:@[]];
    } else if (n.object == _extTable) {
        [self updateGUISkipping:@[]];
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    if (tableView == _groupsTable) return (NSInteger)g_settings.classes.size();
    NSInteger g = [self selectedGroupRow];
    if (g >= 0 && g < (NSInteger)g_settings.classes.size())
        return (NSInteger)g_settings.classes[g].extensions.size();
    return 0;
}

- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    if (tableView == _groupsTable) {
        if (row >= 0 && row < (NSInteger)g_settings.classes.size())
            return [NSString stringWithUTF8String:g_settings.classes[row].name.c_str()];
        return @"";
    }
    NSInteger g = [self selectedGroupRow];
    if (g >= 0 && g < (NSInteger)g_settings.classes.size() &&
        row >= 0 && row < (NSInteger)g_settings.classes[g].extensions.size())
        return [NSString stringWithUTF8String:g_settings.classes[g].extensions[row].c_str()];
    return @"";
}

- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }

- (void)run {
    [self build];
    [_window center];
    [NSApp runModalForWindow:_window];
    [_window orderOut:nil];
}
@end

// ShowSettings (Main.pas): reload from disk, run modal, then reload + re-apply to
// the active document.
static void showSettings() {
    @autoreleasepool {
        loadSettings();
        AEFSettingsController *c = [[AEFSettingsController alloc] init];
        [c run];
        loadSettings();
        updateCurBuffer();
    }
}

// =============================================================================
// About dialog (programmatic AppKit modal — replaces VCL TfrmAbout)
// =============================================================================
@interface AEFAboutHelper : NSObject
+ (instancetype)shared;
- (void)readInfos:(id)sender;
- (void)closeAbout:(id)sender;
@end

@implementation AEFAboutHelper
+ (instancetype)shared {
    static AEFAboutHelper *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[AEFAboutHelper alloc] init]; });
    return s;
}
// "Read some infos" → open the bundled doc file in Nextpad++ (mirror
// Plugin.OpenFile(GetPluginDocDir + 'AutoEolFormat.txt')). The doc ships in the
// plugin's resources/ folder (resolved relative to the dylib).
- (void)readInfos:(id)sender {
    @autoreleasepool {
        Dl_info info;
        NSString *docPath = nil;
        if (dladdr((const void *)&PLUGIN_NAME, &info) && info.dli_fname) {
            NSString *dylib = [NSString stringWithUTF8String:info.dli_fname];
            NSString *dir = [dylib stringByDeletingLastPathComponent];
            docPath = [[dir stringByAppendingPathComponent:@"resources"]
                          stringByAppendingPathComponent:@"AutoEolFormat.txt"];
        }
        if (docPath && [[NSFileManager defaultManager] fileExistsAtPath:docPath]) {
            nppData._sendMessage(nppData._nppHandle, NPPM_DOOPEN, 0, (intptr_t)docPath.UTF8String);
        }
        [NSApp stopModal];
    }
}
- (void)closeAbout:(id)sender { [NSApp stopModal]; }
@end

static void showAbout() {
    @autoreleasepool {
        NSRect frame = NSMakeRect(0, 0, 420, 200);
        NSPanel *panel = [[NSPanel alloc]
            initWithContentRect:frame
                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                        backing:NSBackingStoreBuffered defer:NO];
        panel.title = @"About";
        [panel center];
        NSView *content = panel.contentView;

        // Header (mirror "Notepad++ %s Plugin v%d.%d.%d").
        NSTextField *header = [NSTextField labelWithString:@"Nextpad++ AutoEolFormat Plugin v1.0.0"];
        header.font = [NSFont boldSystemFontOfSize:14];
        header.frame = NSMakeRect(20, 150, 380, 22);
        [content addSubview:header];

        // Info / copyright (mirror lblInfo = Plugin.GetCopyRight).
        NSTextField *info = [NSTextField wrappingLabelWithString:
            @"Automatically converts the EOL format of a document based on "
            @"user-defined file classes.\n© 2018-2023 Andreas Heim — macOS port."];
        info.frame = NSMakeRect(20, 96, 380, 48);
        info.editable = NO; info.bordered = NO; info.drawsBackground = NO;
        [content addSubview:info];

        // "Read some infos" clickable link (mirror lblReadInfos → opens the doc).
        NSButton *read = [NSButton buttonWithTitle:@"Read some infos"
                                            target:[AEFAboutHelper shared]
                                            action:@selector(readInfos:)];
        read.bezelStyle = NSBezelStyleInline;
        read.bordered = NO;
        read.frame = NSMakeRect(16, 64, 380, 20);
        read.contentTintColor = [NSColor linkColor];
        [content addSubview:read];

        // OK.
        NSButton *ok = [NSButton buttonWithTitle:@"OK"
                                          target:[AEFAboutHelper shared]
                                          action:@selector(closeAbout:)];
        ok.frame = NSMakeRect(320, 12, 80, 30);
        ok.bezelStyle = NSBezelStyleRounded;
        ok.keyEquivalent = @"\r";
        [content addSubview:ok];

        [NSApp runModalForWindow:panel];
        [panel close];
    }
}

// ── plugin exports ───────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    loadSettings();   // Windows loads on NPPN_READY; loading eagerly is harmless.

    memset(funcItem, 0, sizeof(funcItem));
    strncpy(funcItem[0]._itemName, "Settings", NPP_MENU_ITEM_SIZE - 1);
    funcItem[0]._pFunc  = showSettings;
    funcItem[0]._pShKey = nullptr;

    strncpy(funcItem[1]._itemName, "About", NPP_MENU_ITEM_SIZE - 1);
    funcItem[1]._pFunc  = showAbout;
    funcItem[1]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) { *nbF = nbFunc; return funcItem; }

// Event handling — direct map of the DoNppn* overrides in Main.pas.
extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_READY:                 // DoNppnReady
            loadSettings();
            updateCurBuffer();
            break;

        case NPPN_FILEBEFORELOAD:        // DoNppnFileBeforeLoad
            g_blockEvents = true;
            break;
        case NPPN_FILELOADFAILED:        // DoNppnFileLoadFailed
            g_blockEvents = false;
            break;
        case NPPN_FILEOPENED:            // DoNppnFileOpened
            g_blockEvents = false;
            break;
        case NPPN_FILEBEFORESAVE:        // DoNppnFileBeforeSave
            g_blockEvents = true;
            break;
        case NPPN_BEFORESHUTDOWN:        // DoNppnBeforeShutDown
            g_blockEvents = true;
            break;
        case NPPN_CANCELSHUTDOWN:        // DoNppnCancelShutDown
            g_blockEvents = false;
            break;

        case NPPN_BUFFERACTIVATED:       // DoNppnBufferActivated
            if (!g_blockEvents) checkBufferChanges();
            break;
        case NPPN_FILESAVED:             // DoNppnFileSaved
            g_blockEvents = false;
            checkBufferChanges();
            break;
        case NPPN_FILERENAMED:           // DoNppnFileRenamed
            if (!g_blockEvents) checkFileChanges();
            break;
        case NPPN_FILEBEFORECLOSE:       // DoNppnFileBeforeClose
        case NPPN_FILECLOSED:
            // Evict by the notification's buffer id, NOT the current buffer:
            // on this host the closing tab need not be current (background-tab
            // close, window-close loop). FILEBEFORECLOSE only exists on hosts
            // >= 1.1.5; FILECLOSED covers 1.1.4 and older (the double erase on
            // new hosts is a harmless no-op). Without eviction a recycled
            // buffer pointer could make the catalog skip a due conversion.
            if (!g_blockEvents) g_buffers.erase((intptr_t)n->nmhdr.idFrom);
            break;

        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
