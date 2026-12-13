/* Microsoft Edge WebView2 renders and receives input directly in the SDL
 * window: one controller per tab, parented to a clip host child window.
 * Implements the same opal_browser_* ABI as src/macos/native_browser.m.
 *
 * Threading: every entry point runs on the UI thread (COM STA). WebView2
 * completion handlers and events arrive as window messages on that thread,
 * dispatched by SDL_PumpEvents or by the bounded waits below.
 *
 * Loader: WebView2Loader.dll is not shipped. The Evergreen runtime is found in
 * the registry and its EmbeddedBrowserWebView.dll is loaded directly, the same
 * lookup the official loader performs. No runtime means attach fails and the
 * Zig side reports "Could not open the browser". */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "WebView2.h"
#include <SDL2/SDL.h>
#include <SDL2/SDL_syswm.h>
#include "browser_windows.h"

#define MAX_TABS 32
#define MAX_SCRIPTS 8

static const GUID opal_iid_unknown = {0x00000000, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}};

/* ---------------------------------------------------------------- handlers */
/* Every WebView2 handler interface is IUnknown plus a single Invoke with two
 * pointer-sized arguments (an HRESULT travels in the first register). */
typedef struct Handler Handler;
typedef HRESULT (*HandlerFn)(Handler *h, void *a, void *b);
struct Handler {
    const void *vtbl;
    LONG refs;
    const IID *iid;
    HandlerFn fn;
    unsigned serial;
    void *data;
    void (*free_data)(void *);
};
static HRESULT STDMETHODCALLTYPE handler_qi(Handler *h, REFIID riid, void **out) {
    if (IsEqualGUID(riid, &opal_iid_unknown) || IsEqualGUID(riid, h->iid)) {
        InterlockedIncrement(&h->refs);
        *out = h;
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}
static ULONG STDMETHODCALLTYPE handler_add(Handler *h) { return (ULONG)InterlockedIncrement(&h->refs); }
static ULONG STDMETHODCALLTYPE handler_release(Handler *h) {
    LONG n = InterlockedDecrement(&h->refs);
    if (n == 0) {
        if (h->free_data) h->free_data(h->data);
        free(h);
    }
    return (ULONG)n;
}
static HRESULT STDMETHODCALLTYPE handler_invoke(Handler *h, void *a, void *b) { return h->fn(h, a, b); }
static const struct {
    void *qi, *add, *release, *invoke;
} handler_vtbl = {(void *)handler_qi, (void *)handler_add, (void *)handler_release, (void *)handler_invoke};
static Handler *handler(const IID *iid, HandlerFn fn, unsigned serial, void *data, void (*free_data)(void *)) {
    Handler *h = calloc(1, sizeof(Handler));
    if (!h) return NULL;
    h->vtbl = &handler_vtbl;
    h->refs = 1;
    h->iid = iid;
    h->fn = fn;
    h->serial = serial;
    h->data = data;
    h->free_data = free_data;
    return h;
}

/* ------------------------------------------------------------------- state */
typedef struct Tab {
    int used;
    unsigned id, serial;
    int private_mode;
    ICoreWebView2Controller *controller;
    ICoreWebView2 *web;
    int loading;
    double zoom;
    unsigned applied_revision;
    int filter_all;
    wchar_t *scripts[MAX_SCRIPTS];
    int script_count;
    unsigned script_generation;
    wchar_t *waiting_url;
    char *html;
    double bx, by, bw, bh;
    int visible;
    int theme_set, theme_dark;
    unsigned theme_rgb;
} Tab;

static ICoreWebView2Environment *environment;
static wchar_t *environment_args;
static volatile LONG browser_exited = 1;
static int environment_broken;
static HMODULE runtime_dll;
static int runtime_type;
typedef HRESULT(STDMETHODCALLTYPE *CreateEnvironmentInternal)(BOOL, int, PCWSTR, IUnknown *, ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *);
static CreateEnvironmentInternal create_environment_internal;

static Tab tabs[MAX_TABS];
static Tab *view;
static unsigned active_tab_id = 1;
static unsigned tab_serials;
static unsigned long long tabs_revision, metadata_reads, presentation_writes, settings_applications;
static void (*wake_ui)(void);
static unsigned changes;
static int find_result = -1;
static char *reader_text;
static char last_error[256];
static int private_mode;
static int attached;
static int page_focused;
static unsigned lifetime;
static char *new_tab_url;
static SDL_Window *native_window;
static HWND sdl_hwnd, clip_host;
static double cover_right;
static double host_x, host_y, host_w, host_h;
static int host_visible;
static RECT hole;
static int hole_set, host_region_set;
static double hole_host_w, hole_host_h;
static HBRUSH host_brush;
static unsigned host_brush_rgb = 0xffffffffu;
static SDL_EventFilter previous_event_filter;
static void *previous_event_userdata;
static int keyboard_filter_installed;
static int com_ready;
static volatile LONG sweeping[2];

unsigned long long opal_browser_tabs_revision(void) { return tabs_revision; }
unsigned long long opal_browser_test_metadata_reads(void) { return metadata_reads; }
unsigned long long opal_browser_test_presentation_writes(void) { return presentation_writes; }
unsigned long long opal_win_browser_settings_applications(void) { return settings_applications; }

static void changed(unsigned flags) {
    changes |= flags;
    if (wake_ui) wake_ui();
}
void opal_win_browser_wake(void) {
    if (wake_ui) wake_ui();
}

/* ----------------------------------------------------------------- strings */
static wchar_t *wide(const char *s) {
    if (!s) s = "";
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (n <= 0) n = 1;
    wchar_t *w = malloc((size_t)n * sizeof(wchar_t));
    if (!w) return NULL;
    if (!MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n)) w[0] = 0;
    return w;
}
static char *utf8(const wchar_t *w) {
    if (!w) w = L"";
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (n <= 0) n = 1;
    char *s = malloc((size_t)n);
    if (!s) return NULL;
    if (!WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL)) s[0] = 0;
    return s;
}
static size_t copy_text(const char *s, char *out, size_t cap) {
    if (!cap) return 0;
    if (!s) s = "";
    size_t len = strlen(s), n = len < cap - 1 ? len : cap - 1;
    if (n < len) while (n && ((unsigned char)s[n] & 0xc0) == 0x80) --n;
    if (n) memcpy(out, s, n);
    out[n] = 0;
    return n;
}
static size_t copy_wide(const wchar_t *w, char *out, size_t cap) {
    char *s = utf8(w);
    size_t n = copy_text(s, out, cap);
    free(s);
    return n;
}
static wchar_t *wdup(const wchar_t *w) {
    if (!w) return NULL;
    size_t n = wcslen(w) + 1;
    wchar_t *copy = malloc(n * sizeof(wchar_t));
    if (copy) memcpy(copy, w, n * sizeof(wchar_t));
    return copy;
}
/* ExecuteScript answers with JSON. Strings decode to their text and booleans
 * to "1"/"0", matching NSObject descriptions the shared tests read. */
static char *json_result_text(const wchar_t *json) {
    if (!json) return utf8(L"");
    if (json[0] != L'"') {
        if (!wcscmp(json, L"true")) return utf8(L"1");
        if (!wcscmp(json, L"false")) return utf8(L"0");
        if (!wcscmp(json, L"null")) return utf8(L"<null>");
        return utf8(json);
    }
    size_t len = wcslen(json);
    wchar_t *out = malloc((len + 1) * sizeof(wchar_t));
    if (!out) return utf8(L"");
    size_t n = 0;
    for (size_t i = 1; i < len && json[i] != L'"'; ++i) {
        wchar_t c = json[i];
        if (c == L'\\' && i + 1 < len) {
            wchar_t e = json[++i];
            switch (e) {
            case L'n': c = L'\n'; break;
            case L'r': c = L'\r'; break;
            case L't': c = L'\t'; break;
            case L'b': c = L'\b'; break;
            case L'f': c = L'\f'; break;
            case L'u':
                if (i + 4 < len) {
                    wchar_t hex[5] = {json[i + 1], json[i + 2], json[i + 3], json[i + 4], 0};
                    c = (wchar_t)wcstoul(hex, NULL, 16);
                    i += 4;
                }
                break;
            default: c = e; break;
            }
        }
        out[n++] = c;
    }
    out[n] = 0;
    char *text = utf8(out);
    free(out);
    return text;
}
/* JavaScript string literal for untrusted text. */
static wchar_t *js_string(const char *text) {
    wchar_t *w = wide(text);
    if (!w) return NULL;
    size_t len = wcslen(w);
    wchar_t *out = malloc((len * 6 + 3) * sizeof(wchar_t));
    if (!out) { free(w); return NULL; }
    size_t n = 0;
    out[n++] = L'"';
    for (size_t i = 0; i < len; ++i) {
        wchar_t c = w[i];
        if (c == L'"' || c == L'\\') { out[n++] = L'\\'; out[n++] = c; }
        else if (c < 0x20 || c == 0x2028 || c == 0x2029 || c == L'<') {
            static const wchar_t digits[] = L"0123456789abcdef";
            out[n++] = L'\\';
            out[n++] = L'u';
            for (int k = 12; k >= 0; k -= 4) out[n++] = digits[(c >> k) & 15];
        }
        else out[n++] = c;
    }
    out[n++] = L'"';
    out[n] = 0;
    free(w);
    return out;
}
static int has_prefix(const wchar_t *s, const wchar_t *prefix) { return s && !_wcsnicmp(s, prefix, wcslen(prefix)); }
static int safe_main_frame(const wchar_t *uri) {
    return has_prefix(uri, L"http:") || has_prefix(uri, L"https:") || has_prefix(uri, L"blob:") || (uri && !_wcsicmp(uri, L"about:blank"));
}

/* -------------------------------------------------------------------- tabs */
static Tab *tab_by_id(unsigned id) {
    for (int i = 0; i < MAX_TABS; ++i) if (tabs[i].used && tabs[i].id == id) return &tabs[i];
    return NULL;
}
static Tab *tab_by_serial(unsigned serial) {
    for (int i = 0; i < MAX_TABS; ++i) if (tabs[i].used && tabs[i].serial == serial) return &tabs[i];
    return NULL;
}
static int tab_count(void) {
    int n = 0;
    for (int i = 0; i < MAX_TABS; ++i) n += tabs[i].used;
    return n;
}
int opal_win_browser_tab_count(void) { return tab_count(); }
static wchar_t *tab_source(Tab *tab) {
    LPWSTR uri = NULL;
    if (!tab || !tab->web || FAILED(ICoreWebView2_get_Source(tab->web, &uri)) || !uri) return NULL;
    wchar_t *copy = wdup(uri);
    CoTaskMemFree(uri);
    return copy;
}
static int tab_blank(Tab *tab) {
    wchar_t *uri = tab_source(tab);
    int blank = !uri || !uri[0] || !_wcsicmp(uri, L"about:blank");
    free(uri);
    return blank;
}
static void tab_title(Tab *tab, char *out, size_t cap) {
    LPWSTR title = NULL;
    if (tab && tab->web && SUCCEEDED(ICoreWebView2_get_DocumentTitle(tab->web, &title)) && title && title[0] && _wcsicmp(title, L"about:blank")) copy_wide(title, out, cap);
    else copy_text(tab && tab_blank(tab) ? "New tab" : "", out, cap);
    if (title) CoTaskMemFree(title);
}
static void tab_url(Tab *tab, char *out, size_t cap) {
    wchar_t *uri = tab_source(tab);
    copy_wide(uri ? uri : L"about:blank", out, cap);
    free(uri);
}
static int pump_until(volatile LONG *flag, DWORD timeout_ms) {
    ULONGLONG end = GetTickCount64() + timeout_ms;
    for (;;) {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) { PostQuitMessage((int)msg.wParam); return *flag != 0; }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (*flag) return 1;
        ULONGLONG now = GetTickCount64();
        if (now >= end) return 0;
        DWORD wait = (DWORD)(end - now);
        MsgWaitForMultipleObjectsEx(0, NULL, wait < 10 ? wait : 10, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    }
}

/* ------------------------------------------------------------- environment */
typedef struct EnvironmentOptions {
    const void *vtbl;
    LONG refs;
    wchar_t *args;
} EnvironmentOptions;
static HRESULT STDMETHODCALLTYPE options_qi(EnvironmentOptions *o, REFIID riid, void **out) {
    if (IsEqualGUID(riid, &opal_iid_unknown) || IsEqualGUID(riid, &IID_ICoreWebView2EnvironmentOptions)) {
        InterlockedIncrement(&o->refs);
        *out = o;
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}
static ULONG STDMETHODCALLTYPE options_add(EnvironmentOptions *o) { return (ULONG)InterlockedIncrement(&o->refs); }
static ULONG STDMETHODCALLTYPE options_release(EnvironmentOptions *o) {
    LONG n = InterlockedDecrement(&o->refs);
    if (!n) { free(o->args); free(o); }
    return (ULONG)n;
}
static HRESULT options_string(const wchar_t *value, LPWSTR *out) {
    size_t n = (wcslen(value) + 1) * sizeof(wchar_t);
    *out = CoTaskMemAlloc(n);
    if (!*out) return E_OUTOFMEMORY;
    memcpy(*out, value, n);
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE options_get_args(EnvironmentOptions *o, LPWSTR *out) { return options_string(o->args ? o->args : L"", out); }
static HRESULT STDMETHODCALLTYPE options_get_language(EnvironmentOptions *o, LPWSTR *out) { (void)o; return options_string(L"", out); }
/* The oldest runtime whose interfaces this file needs (controller options). */
static HRESULT STDMETHODCALLTYPE options_get_version(EnvironmentOptions *o, LPWSTR *out) { (void)o; return options_string(L"101.0.1210.39", out); }
static HRESULT STDMETHODCALLTYPE options_get_sso(EnvironmentOptions *o, BOOL *out) { (void)o; *out = FALSE; return S_OK; }
static HRESULT STDMETHODCALLTYPE options_put(EnvironmentOptions *o, void *value) { (void)o; (void)value; return S_OK; }
static const struct {
    void *qi, *add, *release, *get_args, *put_args, *get_language, *put_language, *get_version, *put_version, *get_sso, *put_sso;
} options_vtbl = {(void *)options_qi, (void *)options_add, (void *)options_release, (void *)options_get_args, (void *)options_put, (void *)options_get_language, (void *)options_put, (void *)options_get_version, (void *)options_put, (void *)options_get_sso, (void *)options_put};

static int runtime_from_folder(const wchar_t *folder, int type) {
    wchar_t path[MAX_PATH * 2];
    if (_snwprintf(path, MAX_PATH * 2, L"%ls\\EBWebView\\x64\\EmbeddedBrowserWebView.dll", folder) < 0) return 0;
    path[MAX_PATH * 2 - 1] = 0;
    if (GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES) return 0;
    HMODULE dll = LoadLibraryExW(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    if (!dll) return 0;
    CreateEnvironmentInternal create = (CreateEnvironmentInternal)(void *)GetProcAddress(dll, "CreateWebViewEnvironmentWithOptionsInternal");
    if (!create) { FreeLibrary(dll); return 0; }
    runtime_dll = dll;
    create_environment_internal = create;
    runtime_type = type;
    return 1;
}
static int load_runtime(void) {
    if (create_environment_internal) return 1;
    wchar_t folder[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", folder, MAX_PATH);
    if (n && n < MAX_PATH && runtime_from_folder(folder, 1)) return 1;
    static const wchar_t *keys[] = {
        L"SOFTWARE\\WOW6432Node\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}",
        L"SOFTWARE\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}",
    };
    struct { HKEY root; const wchar_t *key; } places[] = {{HKEY_LOCAL_MACHINE, keys[0]}, {HKEY_LOCAL_MACHINE, keys[1]}, {HKEY_CURRENT_USER, keys[1]}};
    for (size_t i = 0; i < sizeof(places) / sizeof(places[0]); ++i) {
        wchar_t version[64], location[MAX_PATH];
        DWORD version_size = sizeof(version), location_size = sizeof(location);
        if (RegGetValueW(places[i].root, places[i].key, L"pv", RRF_RT_REG_SZ, NULL, version, &version_size) != ERROR_SUCCESS) continue;
        if (!version[0] || !wcscmp(version, L"0.0.0.0")) continue;
        if (RegGetValueW(places[i].root, places[i].key, L"location", RRF_RT_REG_SZ, NULL, location, &location_size) != ERROR_SUCCESS) continue;
        wchar_t dir[MAX_PATH * 2];
        _snwprintf(dir, MAX_PATH * 2, L"%ls\\%ls", location, version);
        dir[MAX_PATH * 2 - 1] = 0;
        if (runtime_from_folder(dir, 0)) return 1;
    }
    return 0;
}
static void user_data_folder(wchar_t *out, size_t cap) {
    wchar_t base[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", base, MAX_PATH);
    if (!n || n >= MAX_PATH) {
        n = GetEnvironmentVariableW(L"USERPROFILE", base, MAX_PATH);
        if (!n || n >= MAX_PATH) wcscpy(base, L"C:\\Temp");
        else wcsncat(base, L"\\AppData\\Local", MAX_PATH - wcslen(base) - 1);
    }
    _snwprintf(out, cap, L"%ls\\opal\\WebView2", base);
    out[cap - 1] = 0;
    for (wchar_t *p = out; *p; ++p) if (*p == L'/') *p = L'\\';
    SHCreateDirectoryExW(NULL, out, NULL);
}
typedef struct Pending {
    volatile LONG done;
    int abandoned;
    HRESULT result;
    IUnknown *value;
} Pending;
static void free_pending(void *data) {
    Pending *p = data;
    if (p->value) IUnknown_Release(p->value);
    free(p);
}
static HRESULT on_environment(Handler *h, void *a, void *b) {
    Pending *p = h->data;
    p->result = (HRESULT)(LONG_PTR)a;
    if (b && SUCCEEDED(p->result)) { p->value = b; IUnknown_AddRef(p->value); }
    p->done = 1;
    return S_OK;
}
static HRESULT on_browser_exited(Handler *h, void *a, void *b) {
    (void)a; (void)b; (void)h;
    InterlockedExchange(&browser_exited, 1);
    return S_OK;
}
static void release_environment(void) {
    if (!environment) return;
    ICoreWebView2Environment_Release(environment);
    environment = NULL;
}
static int ensure_environment(void) {
    if (environment && !environment_broken) return 1;
    release_environment();
    environment_broken = 0;
    if (!load_runtime()) return 0;
    const wchar_t *args = opal_win_privacy_arguments();
    EnvironmentOptions *options = calloc(1, sizeof(EnvironmentOptions));
    Pending *p = calloc(1, sizeof(Pending));
    if (!options || !p) { free(options); free(p); return 0; }
    options->vtbl = &options_vtbl;
    options->refs = 1;
    options->args = wdup(args ? args : L"");
    wchar_t folder[MAX_PATH * 2];
    user_data_folder(folder, MAX_PATH * 2);
    for (int attempt = 0; attempt < 2; ++attempt) {
        memset(p, 0, sizeof(*p));
        Handler *h = handler(&IID_ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, on_environment, 0, p, NULL);
        if (!h) break;
        handler_add(h);
        HRESULT hr = create_environment_internal(TRUE, runtime_type, folder, (IUnknown *)options, (void *)h);
        handler_release(h);
        if (SUCCEEDED(hr)) pump_until(&p->done, 20000);
        int done = p->done;
        if (!done) p->abandoned = 1;
        handler_release(h);
        if (!done) { p = NULL; break; }
        /* A browser process started with other arguments still owns the
         * profile; wait for it to exit once, then retry. */
        if (p->value || p->result != HRESULT_FROM_WIN32(ERROR_INVALID_STATE) || attempt) break;
        pump_until(&browser_exited, 8000);
    }
    options_release(options);
    if (!p || !p->value) {
        if (p) free_pending(p);
        return 0;
    }
    environment = (ICoreWebView2Environment *)p->value;
    p->value = NULL;
    free_pending(p);
    free(environment_args);
    environment_args = wdup(args ? args : L"");
    InterlockedExchange(&browser_exited, 0);
    ICoreWebView2Environment5 *env5 = NULL;
    if (SUCCEEDED(ICoreWebView2Environment_QueryInterface(environment, &IID_ICoreWebView2Environment5, (void **)&env5)) && env5) {
        Handler *exited = handler(&IID_ICoreWebView2BrowserProcessExitedEventHandler, on_browser_exited, 0, NULL, NULL);
        EventRegistrationToken token;
        if (exited) { ICoreWebView2Environment5_add_BrowserProcessExited(env5, (void *)exited, &token); handler_release(exited); }
        ICoreWebView2Environment5_Release(env5);
    }
    return 1;
}

/* ------------------------------------------------------------- privacy glue */
static HRESULT on_script_added(Handler *h, void *a, void *b) {
    Tab *tab = tab_by_serial(h->serial);
    unsigned generation = (unsigned)(UINT_PTR)h->data;
    LPCWSTR id = b;
    if (FAILED((HRESULT)(LONG_PTR)a) || !id) return S_OK;
    if (!tab || !tab->web) return S_OK;
    if (tab->script_generation != generation || tab->script_count >= MAX_SCRIPTS) { ICoreWebView2_RemoveScriptToExecuteOnDocumentCreated(tab->web, id); return S_OK; }
    tab->scripts[tab->script_count++] = wdup(id);
    return S_OK;
}
static void add_filter(Tab *tab, const wchar_t *uri) {
    ICoreWebView2_22 *w22 = NULL;
    if (SUCCEEDED(ICoreWebView2_QueryInterface(tab->web, &IID_ICoreWebView2_22, (void **)&w22)) && w22) {
        ICoreWebView2_22_AddWebResourceRequestedFilterWithRequestSourceKinds(w22, uri, COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL, COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL);
        ICoreWebView2_22_Release(w22);
    } else ICoreWebView2_AddWebResourceRequestedFilter(tab->web, uri, COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
}
static void remove_filter(Tab *tab, const wchar_t *uri) {
    ICoreWebView2_22 *w22 = NULL;
    if (SUCCEEDED(ICoreWebView2_QueryInterface(tab->web, &IID_ICoreWebView2_22, (void **)&w22)) && w22) {
        ICoreWebView2_22_RemoveWebResourceRequestedFilterWithRequestSourceKinds(w22, uri, COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL, COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL);
        ICoreWebView2_22_Release(w22);
    } else ICoreWebView2_RemoveWebResourceRequestedFilter(tab->web, uri, COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
}
static void apply_privacy(Tab *tab) {
    if (!tab || !tab->web) return;
    unsigned revision = opal_win_privacy_revision();
    if (tab->applied_revision == revision) return;
    tab->applied_revision = revision;
    ++settings_applications;
    for (int i = 0; i < tab->script_count; ++i) {
        ICoreWebView2_RemoveScriptToExecuteOnDocumentCreated(tab->web, tab->scripts[i]);
        free(tab->scripts[i]);
    }
    tab->script_count = 0;
    unsigned generation = ++tab->script_generation;
    const wchar_t *scripts[MAX_SCRIPTS];
    size_t count = opal_win_privacy_scripts(scripts, MAX_SCRIPTS);
    for (size_t i = 0; i < count; ++i) {
        Handler *h = handler(&IID_ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler, on_script_added, tab->serial, (void *)(UINT_PTR)generation, NULL);
        if (!h) continue;
        ICoreWebView2_AddScriptToExecuteOnDocumentCreated(tab->web, scripts[i], (void *)h);
        handler_release(h);
    }
    int all = opal_win_privacy_filter_all();
    if (all && !tab->filter_all) add_filter(tab, L"*");
    else if (!all && tab->filter_all) remove_filter(tab, L"*");
    tab->filter_all = all;
}
static HRESULT on_cookies(Handler *h, void *a, void *b) {
    int private_cookies = (int)(UINT_PTR)h->data;
    ICoreWebView2CookieList *list = b;
    ICoreWebView2CookieManager *manager = NULL;
    Tab *tab = tab_by_serial(h->serial);
    if (SUCCEEDED((HRESULT)(LONG_PTR)a) && list && tab && tab->web && opal_win_privacy_clean_cookies()) {
        ICoreWebView2_2 *w2 = NULL;
        if (SUCCEEDED(ICoreWebView2_QueryInterface(tab->web, &IID_ICoreWebView2_2, (void **)&w2)) && w2) {
            ICoreWebView2_2_get_CookieManager(w2, &manager);
            ICoreWebView2_2_Release(w2);
        }
        UINT count = 0;
        ICoreWebView2CookieList_get_Count(list, &count);
        for (UINT i = 0; manager && i < count; ++i) {
            ICoreWebView2Cookie *cookie = NULL;
            if (FAILED(ICoreWebView2CookieList_GetValueAtIndex(list, i, &cookie)) || !cookie) continue;
            LPWSTR name = NULL;
            if (SUCCEEDED(ICoreWebView2Cookie_get_Name(cookie, &name)) && name && opal_win_privacy_tracking_cookie(name) && SUCCEEDED(ICoreWebView2CookieManager_DeleteCookie(manager, cookie))) opal_win_privacy_cookie_removed(private_cookies);
            if (name) CoTaskMemFree(name);
            ICoreWebView2Cookie_Release(cookie);
        }
    }
    if (manager) ICoreWebView2CookieManager_Release(manager);
    InterlockedExchange(&sweeping[private_cookies != 0], 0);
    return S_OK;
}
static void sweep_cookies(Tab *tab) {
    if (!tab || !tab->web || !opal_win_privacy_clean_cookies()) return;
    if (InterlockedCompareExchange(&sweeping[tab->private_mode != 0], 1, 0) != 0) return;
    ICoreWebView2_2 *w2 = NULL;
    ICoreWebView2CookieManager *manager = NULL;
    if (SUCCEEDED(ICoreWebView2_QueryInterface(tab->web, &IID_ICoreWebView2_2, (void **)&w2)) && w2) {
        ICoreWebView2_2_get_CookieManager(w2, &manager);
        ICoreWebView2_2_Release(w2);
    }
    Handler *h = manager ? handler(&IID_ICoreWebView2GetCookiesCompletedHandler, on_cookies, tab->serial, (void *)(UINT_PTR)tab->private_mode, NULL) : NULL;
    if (!h || FAILED(ICoreWebView2CookieManager_GetCookies(manager, L"", (void *)h))) InterlockedExchange(&sweeping[tab->private_mode != 0], 0);
    if (h) handler_release(h);
    if (manager) ICoreWebView2CookieManager_Release(manager);
}

/* ------------------------------------------------------------------ events */
static void focus_opal(void) {
    page_focused = 0;
    if (sdl_hwnd && IsWindow(sdl_hwnd)) SetFocus(sdl_hwnd);
}
static int handle_shortcut(UINT key, int ctrl, int shift) {
    if (!ctrl || !view) return 0;
    if (key == 'T') { changed(256); return 1; }
    if (key == 'W') { changed(512); return 1; }
    unsigned flag = key == 'L' ? 2 : key == 'F' ? 4 : key == 'K' ? 8 : 0;
    if (flag) { focus_opal(); changed(flag); return 1; }
    if (key == 'R') { ICoreWebView2_Reload(view->web); return 1; }
    if (key == VK_OEM_4) { ICoreWebView2_GoBack(view->web); return 1; }
    if (key == VK_OEM_6) { ICoreWebView2_GoForward(view->web); return 1; }
    if (key == VK_TAB) { changed(shift ? 2048 : 1024); return 1; }
    return 0;
}
static HRESULT on_accelerator(Handler *h, void *a, void *b) {
    (void)a;
    ICoreWebView2AcceleratorKeyPressedEventArgs *args = b;
    Tab *tab = tab_by_serial(h->serial);
    if (!tab || tab != view) return S_OK;
    COREWEBVIEW2_KEY_EVENT_KIND kind;
    UINT key = 0;
    if (FAILED(ICoreWebView2AcceleratorKeyPressedEventArgs_get_KeyEventKind(args, &kind)) || (kind != COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN && kind != COREWEBVIEW2_KEY_EVENT_KIND_SYSTEM_KEY_DOWN)) return S_OK;
    ICoreWebView2AcceleratorKeyPressedEventArgs_get_VirtualKey(args, &key);
    if (handle_shortcut(key, GetKeyState(VK_CONTROL) < 0, GetKeyState(VK_SHIFT) < 0)) ICoreWebView2AcceleratorKeyPressedEventArgs_put_Handled(args, TRUE);
    return S_OK;
}
static HRESULT on_focus(Handler *h, void *a, void *b) {
    (void)a; (void)b;
    Tab *tab = tab_by_serial(h->serial);
    if (tab && tab == view) page_focused = h->data != NULL;
    if (wake_ui) wake_ui();
    return S_OK;
}
static void wait_for_route(Tab *tab, const wchar_t *uri) {
    if (opal_win_privacy_route_ready()) return;
    free(tab->waiting_url);
    tab->waiting_url = wdup(uri);
}
static HRESULT on_navigation_starting(Handler *h, void *a, void *b) {
    (void)a;
    ICoreWebView2NavigationStartingEventArgs *args = b;
    Tab *tab = tab_by_serial(h->serial);
    if (!tab) return S_OK;
    LPWSTR uri = NULL;
    ICoreWebView2NavigationStartingEventArgs_get_Uri(args, &uri);
    if (!safe_main_frame(uri)) {
        ICoreWebView2NavigationStartingEventArgs_put_Cancel(args, TRUE);
    } else {
        char error[256] = {0};
        int verdict = opal_win_privacy_navigation(uri, error, sizeof(error));
        if (verdict <= 0) {
            ICoreWebView2NavigationStartingEventArgs_put_Cancel(args, TRUE);
            if (verdict == 0) wait_for_route(tab, uri);
            if (tab == view && error[0]) { copy_text(error, last_error, sizeof(last_error)); changed(1); }
        } else {
            tab->loading = 1;
            ++tabs_revision;
            if (tab == view) last_error[0] = 0;
            changed(tab == view ? 129 : 128);
        }
    }
    if (uri) CoTaskMemFree(uri);
    return S_OK;
}
static HRESULT on_frame_navigation_starting(Handler *h, void *a, void *b) {
    (void)a; (void)h;
    ICoreWebView2NavigationStartingEventArgs *args = b;
    LPWSTR uri = NULL;
    ICoreWebView2NavigationStartingEventArgs_get_Uri(args, &uri);
    int safe = safe_main_frame(uri) || (uri && !_wcsicmp(uri, L"about:srcdoc"));
    if (safe && (has_prefix(uri, L"http:") || has_prefix(uri, L"https:"))) {
        char error[8];
        safe = opal_win_privacy_navigation(uri, error, sizeof(error)) > 0;
    }
    if (!safe) ICoreWebView2NavigationStartingEventArgs_put_Cancel(args, TRUE);
    if (uri) CoTaskMemFree(uri);
    return S_OK;
}
static const char *web_error_text(COREWEBVIEW2_WEB_ERROR_STATUS status) {
    switch (status) {
    case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_COMMON_NAME_IS_INCORRECT:
    case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_EXPIRED:
    case COREWEBVIEW2_WEB_ERROR_STATUS_CLIENT_CERTIFICATE_CONTAINS_ERRORS:
    case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_REVOKED:
    case COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_IS_INVALID: return "The certificate for this server is invalid.";
    case COREWEBVIEW2_WEB_ERROR_STATUS_SERVER_UNREACHABLE:
    case COREWEBVIEW2_WEB_ERROR_STATUS_CANNOT_CONNECT: return "Could not connect to the server.";
    case COREWEBVIEW2_WEB_ERROR_STATUS_TIMEOUT: return "The request timed out.";
    case COREWEBVIEW2_WEB_ERROR_STATUS_HOST_NAME_NOT_RESOLVED: return "A server with the specified hostname could not be found.";
    case COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_ABORTED:
    case COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_RESET:
    case COREWEBVIEW2_WEB_ERROR_STATUS_DISCONNECTED: return "The network connection was lost.";
    case COREWEBVIEW2_WEB_ERROR_STATUS_ERROR_HTTP_INVALID_SERVER_RESPONSE: return "The server returned an invalid response.";
    case COREWEBVIEW2_WEB_ERROR_STATUS_REDIRECT_FAILED: return "Too many redirects.";
    case COREWEBVIEW2_WEB_ERROR_STATUS_UNEXPECTED_ERROR:
    default: return "The page could not be loaded.";
    }
}
static HRESULT on_navigation_completed(Handler *h, void *a, void *b) {
    (void)a;
    ICoreWebView2NavigationCompletedEventArgs *args = b;
    Tab *tab = tab_by_serial(h->serial);
    if (!tab) return S_OK;
    tab->loading = 0;
    ++tabs_revision;
    BOOL ok = TRUE;
    ICoreWebView2NavigationCompletedEventArgs_get_IsSuccess(args, &ok);
    if (!ok) {
        COREWEBVIEW2_WEB_ERROR_STATUS status = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
        ICoreWebView2NavigationCompletedEventArgs_get_WebErrorStatus(args, &status);
        if (tab == view && (status == COREWEBVIEW2_WEB_ERROR_STATUS_CANNOT_CONNECT || status == COREWEBVIEW2_WEB_ERROR_STATUS_TIMEOUT || status == COREWEBVIEW2_WEB_ERROR_STATUS_DISCONNECTED || status == COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_RESET)) opal_win_privacy_route_failed();
        if (tab == view && status != COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED && status != COREWEBVIEW2_WEB_ERROR_STATUS_VALID_AUTHENTICATION_CREDENTIALS_REQUIRED && status != COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN) copy_text(web_error_text(status), last_error, sizeof(last_error));
    }
    sweep_cookies(tab);
    changed(tab == view ? 129 : 128);
    return S_OK;
}
static HRESULT on_metadata(Handler *h, void *a, void *b) {
    (void)a; (void)b;
    Tab *tab = tab_by_serial(h->serial);
    if (!tab) return S_OK;
    ++tabs_revision;
    changed(tab == view ? 129 : 128);
    return S_OK;
}
static HRESULT on_new_window(Handler *h, void *a, void *b) {
    (void)a; (void)h;
    ICoreWebView2NewWindowRequestedEventArgs *args = b;
    LPWSTR uri = NULL;
    ICoreWebView2NewWindowRequestedEventArgs_put_Handled(args, TRUE);
    if (SUCCEEDED(ICoreWebView2NewWindowRequestedEventArgs_get_Uri(args, &uri)) && uri && (has_prefix(uri, L"http:") || has_prefix(uri, L"https:") || !_wcsicmp(uri, L"about:blank"))) {
        free(new_tab_url);
        new_tab_url = utf8(uri);
        changed(64);
    }
    if (uri) CoTaskMemFree(uri);
    return S_OK;
}
static HRESULT on_process_failed(Handler *h, void *a, void *b) {
    (void)a; (void)h;
    ICoreWebView2ProcessFailedEventArgs *args = b;
    COREWEBVIEW2_PROCESS_FAILED_KIND kind = COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED;
    ICoreWebView2ProcessFailedEventArgs_get_ProcessFailedKind(args, &kind);
    if (kind == COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED) environment_broken = 1;
    strcpy(last_error, "Page stopped responding. Reload to try again.");
    changed(1);
    return S_OK;
}
static IStream *memory_stream(const char *bytes) {
    return SHCreateMemStream((const BYTE *)(bytes ? bytes : ""), (UINT)(bytes ? strlen(bytes) : 0));
}
static HRESULT on_resource(Handler *h, void *a, void *b) {
    (void)a;
    ICoreWebView2WebResourceRequestedEventArgs *args = b;
    Tab *tab = tab_by_serial(h->serial);
    ICoreWebView2WebResourceRequest *request = NULL;
    LPWSTR uri = NULL;
    if (!tab || !environment || FAILED(ICoreWebView2WebResourceRequestedEventArgs_get_Request(args, &request)) || !request) return S_OK;
    ICoreWebView2WebResourceRequest_get_Uri(request, &uri);
    ICoreWebView2WebResourceResponse *response = NULL;
    if (has_prefix(uri, L"https://opal.invalid/")) {
        /* Test documents get an https origin, like WebKit's baseURL. */
        int document = !_wcsicmp(uri, L"https://opal.invalid/");
        IStream *body = memory_stream(document ? tab->html : "");
        ICoreWebView2Environment_CreateWebResourceResponse(environment, body, document ? 200 : 404, document ? L"OK" : L"Not Found", L"Content-Type: text/html; charset=utf-8", &response);
        if (body) IStream_Release(body);
    } else if (uri && opal_win_privacy_request(uri, tab->private_mode)) {
        ICoreWebView2Environment_CreateWebResourceResponse(environment, NULL, 403, L"Blocked", L"", &response);
    }
    if (response) {
        ICoreWebView2WebResourceRequestedEventArgs_put_Response(args, response);
        ICoreWebView2WebResourceResponse_Release(response);
    }
    if (uri) CoTaskMemFree(uri);
    ICoreWebView2WebResourceRequest_Release(request);
    return S_OK;
}
static HRESULT on_message(Handler *h, void *a, void *b) {
    (void)a;
    ICoreWebView2WebMessageReceivedEventArgs *args = b;
    Tab *tab = tab_by_serial(h->serial);
    LPWSTR source = NULL, json = NULL;
    if (!tab) return S_OK;
    ICoreWebView2WebMessageReceivedEventArgs_get_Source(args, &source);
    if ((has_prefix(source, L"http:") || has_prefix(source, L"https:")) && SUCCEEDED(ICoreWebView2WebMessageReceivedEventArgs_get_WebMessageAsJson(args, &json)) && json) {
        opal_win_privacy_message(json, tab->private_mode);
        sweep_cookies(tab);
    }
    if (source) CoTaskMemFree(source);
    if (json) CoTaskMemFree(json);
    return S_OK;
}
static HRESULT on_download_state(Handler *h, void *a, void *b) {
    (void)b; (void)h;
    ICoreWebView2DownloadOperation *download = a;
    COREWEBVIEW2_DOWNLOAD_STATE state = COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS;
    COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON reason = COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_NONE;
    ICoreWebView2DownloadOperation_get_State(download, &state);
    ICoreWebView2DownloadOperation_get_InterruptReason(download, &reason);
    if (state == COREWEBVIEW2_DOWNLOAD_STATE_INTERRUPTED && reason != COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_USER_CANCELED && reason != COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_USER_SHUTDOWN) {
        strcpy(last_error, "Download failed. Try again.");
        changed(1);
    }
    return S_OK;
}
static HRESULT on_download(Handler *h, void *a, void *b) {
    (void)a; (void)h;
    ICoreWebView2DownloadStartingEventArgs *args = b;
    LPWSTR path = NULL;
    /* WebView2's own download UI and Save As dialog stay in charge; make sure
     * the default destination exists. */
    if (SUCCEEDED(ICoreWebView2DownloadStartingEventArgs_get_ResultFilePath(args, &path)) && path) {
        wchar_t folder[MAX_PATH];
        wcsncpy(folder, path, MAX_PATH - 1);
        folder[MAX_PATH - 1] = 0;
        PathRemoveFileSpecW(folder);
        if (folder[0]) SHCreateDirectoryExW(NULL, folder, NULL);
        CoTaskMemFree(path);
    }
    ICoreWebView2DownloadOperation *download = NULL;
    if (SUCCEEDED(ICoreWebView2DownloadStartingEventArgs_get_DownloadOperation(args, &download)) && download) {
        Handler *state = handler(&IID_ICoreWebView2StateChangedEventHandler, on_download_state, 0, NULL, NULL);
        EventRegistrationToken token;
        if (state) { ICoreWebView2DownloadOperation_add_StateChanged(download, (void *)state, &token); handler_release(state); }
        ICoreWebView2DownloadOperation_Release(download);
    }
    return S_OK;
}

/* -------------------------------------------------------------- clip host */
static LRESULT CALLBACK host_proc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_ERASEBKGND) {
        RECT r;
        GetClientRect(hwnd, &r);
        if (host_brush) FillRect((HDC)wparam, &r, host_brush);
        return 1;
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
}
static HWND create_host(HWND parent) {
    static ATOM atom;
    if (!atom) {
        WNDCLASSEXW wc = {0};
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = host_proc;
        wc.hInstance = GetModuleHandleW(NULL);
        wc.lpszClassName = L"OpalWebViewHost";
        wc.hCursor = LoadCursor(NULL, IDC_ARROW);
        atom = RegisterClassExW(&wc);
        if (!atom) return NULL;
    }
    return CreateWindowExW(0, L"OpalWebViewHost", L"", WS_CHILD | WS_CLIPCHILDREN | WS_CLIPSIBLINGS, 0, 0, 0, 0, parent, NULL, GetModuleHandleW(NULL), NULL);
}

/* ------------------------------------------------------------- tab create */
static HRESULT on_controller(Handler *h, void *a, void *b) { return on_environment(h, a, b); }
static void dispose_tab(Tab *tab) {
    if (!tab->used) return;
    if (tab->controller) {
        ICoreWebView2Controller_Close(tab->controller);
        ICoreWebView2Controller_Release(tab->controller);
    }
    if (tab->web) ICoreWebView2_Release(tab->web);
    for (int i = 0; i < tab->script_count; ++i) free(tab->scripts[i]);
    free(tab->waiting_url);
    free(tab->html);
    if (view == tab) view = NULL;
    memset(tab, 0, sizeof(*tab));
}
static Tab *create_tab(unsigned identity) {
    if (!environment || !clip_host) return NULL;
    Tab *tab = NULL;
    for (int i = 0; i < MAX_TABS && !tab; ++i) if (!tabs[i].used) tab = &tabs[i];
    if (!tab) return NULL;
    Pending *p = calloc(1, sizeof(Pending));
    Handler *h = p ? handler(&IID_ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, on_controller, 0, p, free_pending) : NULL;
    if (!h) { free(p); return NULL; }
    HRESULT hr = E_FAIL;
    ICoreWebView2Environment10 *env10 = NULL;
    if (SUCCEEDED(ICoreWebView2Environment_QueryInterface(environment, &IID_ICoreWebView2Environment10, (void **)&env10)) && env10) {
        ICoreWebView2ControllerOptions *options = NULL;
        if (SUCCEEDED(ICoreWebView2Environment10_CreateCoreWebView2ControllerOptions(env10, &options)) && options) {
            ICoreWebView2ControllerOptions_put_ProfileName(options, private_mode ? L"OpalPrivate" : L"Opal");
            ICoreWebView2ControllerOptions_put_IsInPrivateModeEnabled(options, private_mode ? TRUE : FALSE);
            hr = ICoreWebView2Environment10_CreateCoreWebView2ControllerWithOptions(env10, clip_host, options, (void *)h);
            ICoreWebView2ControllerOptions_Release(options);
        }
        ICoreWebView2Environment10_Release(env10);
    } else if (!private_mode) {
        hr = ICoreWebView2Environment_CreateCoreWebView2Controller(environment, clip_host, (void *)h);
    }
    if (SUCCEEDED(hr)) pump_until(&p->done, 20000);
    if (!p->done || !p->value) {
        p->abandoned = 1;
        handler_release(h);
        return NULL;
    }
    memset(tab, 0, sizeof(*tab));
    tab->controller = (ICoreWebView2Controller *)p->value;
    p->value = NULL;
    handler_release(h);
    if (FAILED(ICoreWebView2Controller_get_CoreWebView2(tab->controller, &tab->web)) || !tab->web) {
        ICoreWebView2Controller_Close(tab->controller);
        ICoreWebView2Controller_Release(tab->controller);
        memset(tab, 0, sizeof(*tab));
        return NULL;
    }
    tab->used = 1;
    tab->id = identity;
    tab->serial = ++tab_serials;
    tab->private_mode = private_mode;
    tab->zoom = 1;
    unsigned s = tab->serial;
    ICoreWebView2Settings *settings = NULL;
    if (SUCCEEDED(ICoreWebView2_get_Settings(tab->web, &settings)) && settings) {
        ICoreWebView2Settings_put_AreDevToolsEnabled(settings, FALSE);
        ICoreWebView2Settings_put_IsWebMessageEnabled(settings, TRUE);
        ICoreWebView2Settings_put_AreDefaultScriptDialogsEnabled(settings, TRUE);
        ICoreWebView2Settings_Release(settings);
    }
    ICoreWebView2Controller_put_IsVisible(tab->controller, FALSE);
    {
        Handler *hs[8];
        EventRegistrationToken t;
        hs[0] = handler(&IID_ICoreWebView2NavigationStartingEventHandler, on_navigation_starting, s, NULL, NULL);
        hs[1] = handler(&IID_ICoreWebView2NavigationCompletedEventHandler, on_navigation_completed, s, NULL, NULL);
        hs[2] = handler(&IID_ICoreWebView2SourceChangedEventHandler, on_metadata, s, NULL, NULL);
        hs[3] = handler(&IID_ICoreWebView2DocumentTitleChangedEventHandler, on_metadata, s, NULL, NULL);
        hs[4] = handler(&IID_ICoreWebView2NewWindowRequestedEventHandler, on_new_window, s, NULL, NULL);
        hs[5] = handler(&IID_ICoreWebView2ProcessFailedEventHandler, on_process_failed, s, NULL, NULL);
        hs[6] = handler(&IID_ICoreWebView2WebResourceRequestedEventHandler, on_resource, s, NULL, NULL);
        hs[7] = handler(&IID_ICoreWebView2WebMessageReceivedEventHandler, on_message, s, NULL, NULL);
        if (hs[0]) ICoreWebView2_add_NavigationStarting(tab->web, (void *)hs[0], &t);
        if (hs[1]) ICoreWebView2_add_NavigationCompleted(tab->web, (void *)hs[1], &t);
        if (hs[2]) ICoreWebView2_add_SourceChanged(tab->web, (void *)hs[2], &t);
        if (hs[3]) ICoreWebView2_add_DocumentTitleChanged(tab->web, (void *)hs[3], &t);
        if (hs[4]) ICoreWebView2_add_NewWindowRequested(tab->web, (void *)hs[4], &t);
        if (hs[5]) ICoreWebView2_add_ProcessFailed(tab->web, (void *)hs[5], &t);
        if (hs[6]) ICoreWebView2_add_WebResourceRequested(tab->web, (void *)hs[6], &t);
        if (hs[7]) ICoreWebView2_add_WebMessageReceived(tab->web, (void *)hs[7], &t);
        for (int i = 0; i < 8; ++i) if (hs[i]) handler_release(hs[i]);
        Handler *frame = handler(&IID_ICoreWebView2NavigationStartingEventHandler, on_frame_navigation_starting, s, NULL, NULL);
        if (frame) { ICoreWebView2_add_FrameNavigationStarting(tab->web, (void *)frame, &t); handler_release(frame); }
        ICoreWebView2_4 *w4 = NULL;
        if (SUCCEEDED(ICoreWebView2_QueryInterface(tab->web, &IID_ICoreWebView2_4, (void **)&w4)) && w4) {
            Handler *download = handler(&IID_ICoreWebView2DownloadStartingEventHandler, on_download, s, NULL, NULL);
            if (download) { ICoreWebView2_4_add_DownloadStarting(w4, (void *)download, &t); handler_release(download); }
            ICoreWebView2_4_Release(w4);
        }
        Handler *accelerator = handler(&IID_ICoreWebView2AcceleratorKeyPressedEventHandler, on_accelerator, s, NULL, NULL);
        Handler *got = handler(&IID_ICoreWebView2FocusChangedEventHandler, on_focus, s, (void *)1, NULL);
        Handler *lost = handler(&IID_ICoreWebView2FocusChangedEventHandler, on_focus, s, NULL, NULL);
        if (accelerator) { ICoreWebView2Controller_add_AcceleratorKeyPressed(tab->controller, (void *)accelerator, &t); handler_release(accelerator); }
        if (got) { ICoreWebView2Controller_add_GotFocus(tab->controller, (void *)got, &t); handler_release(got); }
        if (lost) { ICoreWebView2Controller_add_LostFocus(tab->controller, (void *)lost, &t); handler_release(lost); }
    }
    add_filter(tab, L"https://opal.invalid/*");
    apply_privacy(tab);
    ++tabs_revision;
    ICoreWebView2_Navigate(tab->web, L"about:blank");
    return tab;
}

/* --------------------------------------------------------- keyboard filter */
int opal_browser_has_focus(void);
static int browser_event_filter(void *unused, SDL_Event *event) {
    (void)unused;
    int keyboard = event->type == SDL_KEYDOWN || event->type == SDL_KEYUP || event->type == SDL_TEXTINPUT || event->type == SDL_TEXTEDITING;
    if (keyboard && native_window && (!event->key.windowID || event->key.windowID == SDL_GetWindowID(native_window)) && view && view->visible && opal_browser_has_focus()) {
        if (SDL_IsTextInputActive()) { SDL_StopTextInput(); if (wake_ui) wake_ui(); }
        return 0;
    }
    /* Clicking Opal's own controls takes keyboard focus back from the page;
     * Win32 does not move focus between sibling children on its own. */
    if (event->type == SDL_MOUSEBUTTONDOWN && page_focused && native_window && event->button.windowID == SDL_GetWindowID(native_window)) focus_opal();
    return previous_event_filter ? previous_event_filter(previous_event_userdata, event) : 1;
}
static void install_keyboard_filter(void) {
    if (keyboard_filter_installed) return;
    if (!SDL_GetEventFilter(&previous_event_filter, &previous_event_userdata) ||
        previous_event_filter == browser_event_filter) {
        previous_event_filter = NULL;
        previous_event_userdata = NULL;
    }
    SDL_SetEventFilter(browser_event_filter, NULL);
    keyboard_filter_installed = 1;
}
static void remove_keyboard_filter(void) {
    if (!keyboard_filter_installed) return;
    SDL_EventFilter current = NULL;
    void *userdata = NULL;
    SDL_GetEventFilter(&current, &userdata);
    if (current == browser_event_filter) SDL_SetEventFilter(previous_event_filter, previous_event_userdata);
    keyboard_filter_installed = 0;
}

/* --------------------------------------------------------------- ABI: tabs */
int opal_browser_is_start_page(void) { return !view || tab_blank(view); }
static void show_tab(Tab *tab, int visible) {
    if (!tab || !tab->controller || tab->visible == visible) return;
    tab->visible = visible;
    ICoreWebView2Controller_put_IsVisible(tab->controller, visible ? TRUE : FALSE);
}
static void place_tab(Tab *tab, double x, double y, double w, double h) {
    if (!tab || !tab->controller) return;
    if (tab->bx == x && tab->by == y && tab->bw == w && tab->bh == h) return;
    ++presentation_writes;
    tab->bx = x; tab->by = y; tab->bw = w; tab->bh = h;
    RECT r = {(LONG)floor(x + 0.5), (LONG)floor(y + 0.5), (LONG)floor(x + w + 0.5), (LONG)floor(y + h + 0.5)};
    ICoreWebView2Controller_put_Bounds(tab->controller, r);
}
int opal_browser_tab_select(unsigned identity) {
    if (!view || identity == 0) return 0;
    if (active_tab_id == identity && view->id == identity) return 1;
    Tab *next = tab_by_id(identity);
    if (!next) {
        if (tab_count() >= MAX_TABS) return 0;
        next = create_tab(identity);
        if (!next) return 0;
    }
    Tab *previous = view;
    int visible = previous && previous->visible;
    if (page_focused) focus_opal();
    if (previous) {
        show_tab(previous, 0);
        place_tab(next, previous->bx, previous->by, previous->bw, previous->bh);
    }
    view = next;
    active_tab_id = identity;
    show_tab(view, visible && host_visible);
    apply_privacy(view);
    last_error[0] = 0;
    free(reader_text);
    reader_text = NULL;
    find_result = -1;
    changed(129);
    return 1;
}
void opal_browser_tab_close(unsigned identity) {
    Tab *tab = tab_by_id(identity);
    if (!tab) return;
    if (tab == view) {
        if (tab_count() == 1) return;
        for (int i = 0; i < MAX_TABS; ++i) if (tabs[i].used && tabs[i].id != identity) { opal_browser_tab_select(tabs[i].id); break; }
    }
    dispose_tab(tab);
    ++tabs_revision;
    changed(128);
}
static void navigate_tab(Tab *tab, const char *url) {
    if (!tab || !tab->web || !url) return;
    wchar_t *w = wide(url);
    if (w) ICoreWebView2_Navigate(tab->web, w);
    free(w);
}
void opal_browser_tab_navigate(unsigned identity, const char *url) { navigate_tab(tab_by_id(identity), url); }
int opal_browser_tab_info(unsigned identity, char *url, size_t url_cap, char *title, size_t title_cap, int *loading) {
    ++metadata_reads;
    Tab *tab = tab_by_id(identity);
    if (!tab) return 0;
    tab_url(tab, url, url_cap);
    tab_title(tab, title, title_cap);
    *loading = tab->loading;
    return 1;
}
int opal_browser_tab_requested(char *url, size_t cap) {
    if (!new_tab_url) return 0;
    copy_text(new_tab_url, url, cap);
    free(new_tab_url);
    new_tab_url = NULL;
    return 1;
}

/* ----------------------------------------------------- ABI: attach/present */
void opal_browser_close(void) {
    ++lifetime;
    remove_keyboard_filter();
    wake_ui = NULL;
    for (int i = 0; i < MAX_TABS; ++i) dispose_tab(&tabs[i]);
    view = NULL;
    if (clip_host && IsWindow(clip_host)) DestroyWindow(clip_host);
    clip_host = NULL;
    cover_right = 0;
    host_x = host_y = host_w = host_h = 0;
    host_visible = 0;
    hole_set = host_region_set = 0;
    active_tab_id = 1;
    free(new_tab_url);
    new_tab_url = NULL;
    ++tabs_revision;
    free(reader_text);
    reader_text = NULL;
    changes = 0;
    last_error[0] = 0;
    find_result = -1;
    page_focused = 0;
    attached = 0;
    native_window = NULL;
    sdl_hwnd = NULL;
    /* The environment (browser process) stays for the next attach. */
}
int opal_browser_attach(void *sdl_window, int incognito, void (*wake)(void)) {
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!sdl_window || !SDL_GetWindowWMInfo(sdl_window, &info) || info.subsystem != SDL_SYSWM_WINDOWS) return 0;
    HWND hwnd = info.info.win.window;
    if (!hwnd) return 0;
    if (!com_ready) {
        HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
        if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return 0;
        /* WebView2 requires a single-threaded apartment on the UI thread. */
        if (hr == RPC_E_CHANGED_MODE) {
            APTTYPE type;
            APTTYPEQUALIFIER qualifier;
            if (FAILED(CoGetApartmentType(&type, &qualifier)) || (type != APTTYPE_STA && type != APTTYPE_MAINSTA)) return 0;
        }
        com_ready = 1;
    }
    if (view && private_mode != (incognito != 0)) opal_browser_close();
    if (view && (!clip_host || !IsWindow(clip_host))) opal_browser_close();
    if (!ensure_environment()) return 0;
    wake_ui = wake;
    native_window = sdl_window;
    sdl_hwnd = hwnd;
    LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_STYLE);
    if (!(style & WS_CLIPCHILDREN)) SetWindowLongPtrW(hwnd, GWL_STYLE, style | WS_CLIPCHILDREN);
    if (!clip_host) clip_host = create_host(hwnd);
    if (!clip_host) return 0;
    if (GetParent(clip_host) != hwnd) SetParent(clip_host, hwnd);
    install_keyboard_filter();
    if (!view) {
        private_mode = incognito != 0;
        active_tab_id = 1;
        view = create_tab(active_tab_id);
        if (!view) { opal_browser_close(); return 0; }
        /* Its first navigation may have reported while it was not yet the
         * active view; publish the start page now. */
        changed(129);
    }
    attached = 1;
    return 1;
}
void opal_browser_occlude_left(double right) { cover_right = right; }
static void update_region(void) {
    if (!clip_host) return;
    int want = hole_set && host_w > 0 && host_h > 0;
    if (!want) {
        if (host_region_set) { SetWindowRgn(clip_host, NULL, TRUE); host_region_set = 0; }
        return;
    }
    HRGN region = CreateRectRgn(0, 0, (int)(host_w + 0.5), (int)(host_h + 0.5));
    HRGN cut = CreateRoundRectRgn(hole.left - (LONG)host_x, hole.top - (LONG)host_y, hole.right - (LONG)host_x + 1, hole.bottom - (LONG)host_y + 1, 16, 16);
    CombineRgn(region, region, cut, RGN_DIFF);
    DeleteObject(cut);
    SetWindowRgn(clip_host, region, TRUE); /* the window owns the region */
    host_region_set = 1;
    hole_host_w = host_w;
    hole_host_h = host_h;
}
static void ensure_environment_alive(void);
void opal_browser_present(double x, double y, double width, double height, double pixel_w, double pixel_h, int visible, unsigned rgb, int dark) {
    if (!view || !clip_host) return;
    ensure_environment_alive();
    if (!view) return;
    RECT client;
    GetClientRect(sdl_hwnd, &client);
    if (pixel_w > 0 && pixel_h > 0) {
        double sx = (client.right - client.left) / pixel_w, sy = (client.bottom - client.top) / pixel_h;
        double cover = cover_right - x;
        double covered = (cover > 0 ? (cover < width ? cover : width) : 0) * sx;
        double nx = x * sx + covered, ny = y * sy, nw = width * sx - covered, nh = height * sy;
        if (nx != host_x || ny != host_y || nw != host_w || nh != host_h) {
            ++presentation_writes;
            host_x = nx; host_y = ny; host_w = nw; host_h = nh;
            SetWindowPos(clip_host, HWND_TOP, (int)floor(nx + 0.5), (int)floor(ny + 0.5), (int)floor(nw + 0.5), (int)floor(nh + 0.5), SWP_NOACTIVATE);
            if (hole_set) update_region();
        }
        /* Crop beneath hover navigation without changing the page's viewport. */
        place_tab(view, -covered, 0, width * sx, height * sy);
    }
    if (!view->theme_set || view->theme_dark != (dark != 0) || view->theme_rgb != rgb) {
        ++presentation_writes;
        view->theme_set = 1;
        view->theme_dark = dark != 0;
        view->theme_rgb = rgb;
        ICoreWebView2Controller2 *c2 = NULL;
        if (SUCCEEDED(ICoreWebView2Controller_QueryInterface(view->controller, &IID_ICoreWebView2Controller2, (void **)&c2)) && c2) {
            COREWEBVIEW2_COLOR color = {255, (BYTE)((rgb >> 16) & 255), (BYTE)((rgb >> 8) & 255), (BYTE)(rgb & 255)};
            ICoreWebView2Controller2_put_DefaultBackgroundColor(c2, color);
            ICoreWebView2Controller2_Release(c2);
        }
        ICoreWebView2_13 *w13 = NULL;
        if (SUCCEEDED(ICoreWebView2_QueryInterface(view->web, &IID_ICoreWebView2_13, (void **)&w13)) && w13) {
            ICoreWebView2Profile *profile = NULL;
            if (SUCCEEDED(ICoreWebView2_13_get_Profile(w13, &profile)) && profile) {
                ICoreWebView2Profile_put_PreferredColorScheme(profile, dark ? COREWEBVIEW2_PREFERRED_COLOR_SCHEME_DARK : COREWEBVIEW2_PREFERRED_COLOR_SCHEME_LIGHT);
                ICoreWebView2Profile_Release(profile);
            }
            ICoreWebView2_13_Release(w13);
        }
        if (host_brush_rgb != rgb) {
            if (host_brush) DeleteObject(host_brush);
            host_brush = CreateSolidBrush(RGB((rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255));
            host_brush_rgb = rgb;
        }
    }
    if (!visible && page_focused) focus_opal();
    if (host_visible != (visible != 0)) {
        ++presentation_writes;
        host_visible = visible != 0;
        ShowWindow(clip_host, visible ? SW_SHOWNOACTIVATE : SW_HIDE);
    }
    show_tab(view, visible != 0);
}
void opal_browser_occlude_popup(double x, double y, double w, double h, double pixel_w, double pixel_h) {
    if (!clip_host || !sdl_hwnd || pixel_w <= 0 || pixel_h <= 0) return;
    RECT client;
    GetClientRect(sdl_hwnd, &client);
    double sx = (client.right - client.left) / pixel_w, sy = (client.bottom - client.top) / pixel_h;
    int want = w > 0 && h > 0;
    RECT next = {0, 0, 0, 0};
    if (want) next = (RECT){(LONG)floor(x * sx + 0.5), (LONG)floor(y * sy + 0.5), (LONG)floor((x + w) * sx + 0.5), (LONG)floor((y + h) * sy + 0.5)};
    if (want == hole_set && EqualRect(&next, &hole) && (!want || (hole_host_w == host_w && hole_host_h == host_h))) return;
    hole = next;
    hole_set = want;
    update_region();
}
static void ensure_environment_alive(void) {
    if (!environment_broken && environment) return;
    /* The browser process exited: rebuild it and reopen each tab's page. */
    opal_win_browser_settings_changed(0);
}

/* -------------------------------------------------------- ABI: navigation */
void opal_browser_navigate(const char *url) { navigate_tab(view, url); }
void opal_browser_command(int command) {
    if (!view || !view->web) return;
    if (command == 0) ICoreWebView2_GoBack(view->web);
    else if (command == 1) ICoreWebView2_GoForward(view->web);
    else if (command == 2) ICoreWebView2_Reload(view->web);
}
void opal_browser_zoom(double zoom) {
    if (!view || !view->controller || view->zoom == zoom) return;
    view->zoom = zoom;
    ICoreWebView2Controller_put_ZoomFactor(view->controller, zoom);
}
double opal_browser_zoom_factor(void) {
    double zoom = 1;
    if (view && view->controller && SUCCEEDED(ICoreWebView2Controller_get_ZoomFactor(view->controller, &zoom))) view->zoom = zoom;
    return view ? zoom : 1;
}
typedef struct ScriptRequest {
    unsigned lifetime, serial;
    int kind; /* 0 find, 1 reader, 2 eval */
    void (*done)(const char *);
} ScriptRequest;
static HRESULT on_script(Handler *h, void *a, void *b) {
    ScriptRequest *r = h->data;
    HRESULT hr = (HRESULT)(LONG_PTR)a;
    char *text = NULL;
    if (r->kind == 2) {
        if (FAILED(hr)) {
            char message[64];
            snprintf(message, sizeof(message), "ERROR: script failed (0x%08lx)", (unsigned long)hr);
            r->done(message);
        } else {
            text = json_result_text(b);
            r->done(text ? text : "");
        }
        free(text);
        return S_OK;
    }
    if (r->lifetime != lifetime || !view || view->serial != r->serial) return S_OK;
    if (r->kind == 0) {
        find_result = SUCCEEDED(hr) && b && !wcscmp(b, L"true") ? 1 : 0;
        changed(16);
    } else {
        free(reader_text);
        reader_text = SUCCEEDED(hr) ? json_result_text(b) : NULL;
        if (!reader_text) reader_text = utf8(L"");
        changed(32);
    }
    return S_OK;
}
static void run_script(Tab *tab, const wchar_t *script, int kind, void (*done)(const char *)) {
    if (!tab || !tab->web || !script) { if (done) done("ERROR: no page"); return; }
    ScriptRequest *r = calloc(1, sizeof(ScriptRequest));
    Handler *h = r ? handler(&IID_ICoreWebView2ExecuteScriptCompletedHandler, on_script, 0, r, free) : NULL;
    if (!h) { free(r); return; }
    r->lifetime = lifetime;
    r->serial = tab->serial;
    r->kind = kind;
    r->done = done;
    if (FAILED(ICoreWebView2_ExecuteScript(tab->web, script, (void *)h)) && done) done("ERROR: script rejected");
    handler_release(h);
}
/* window.find answers synchronously with a definite result, which the
 * toolbar needs; ICoreWebView2Find reports counts only through later events. */
void opal_browser_find(const char *text, int backwards) {
    wchar_t *literal = js_string(text);
    if (!literal) return;
    size_t n = wcslen(literal) + 96;
    wchar_t *script = malloc(n * sizeof(wchar_t));
    if (script) _snwprintf(script, n, L"window.find(%ls, false, %ls, true, false, true, false)", literal, backwards ? L"true" : L"false");
    if (script) script[n - 1] = 0;
    run_script(view, script, 0, NULL);
    free(script);
    free(literal);
}
void opal_browser_read(void) { run_script(view, L"document.body ? document.body.innerText : ''", 1, NULL); }
void opal_win_browser_eval(const char *js, void (*done)(const char *text)) {
    wchar_t *script = wide(js);
    run_script(view, script, 2, done);
    free(script);
}
unsigned opal_browser_poll(char *url, size_t url_cap, char *title, size_t title_cap, char *error, size_t error_cap, int *loading, int *found) {
    unsigned flags = changes;
    changes = 0;
    if (view) {
        tab_url(view, url, url_cap);
        tab_title(view, title, title_cap);
    } else {
        copy_text("", url, url_cap);
        copy_text("", title, title_cap);
    }
    copy_text(last_error, error, error_cap);
    *loading = view ? view->loading : 0;
    *found = find_result;
    return flags;
}
size_t opal_browser_reader(char *out, size_t cap) { return copy_text(reader_text, out, cap); }
int opal_browser_has_focus(void) { return view && page_focused; }

/* --------------------------------------------- privacy-driven rebuilds */
void opal_win_browser_settings_changed(int reload) {
    const wchar_t *args = opal_win_privacy_arguments();
    int rebuild = environment_broken || (environment && environment_args && wcscmp(environment_args, args ? args : L""));
    if (rebuild) {
        /* Proxy routes are browser-process arguments in WebView2. Recreate
         * the browser and reopen every tab at its current page. */
        if (!view) {
            release_environment();
            environment_broken = 0;
        } else {
            unsigned ids[MAX_TABS];
            wchar_t *urls[MAX_TABS];
            int count = 0;
            unsigned active = active_tab_id;
            double bx = view->bx, by = view->by, bw = view->bw, bh = view->bh;
            int visible = view->visible;
            for (int i = 0; i < MAX_TABS; ++i) {
                if (!tabs[i].used) continue;
                ids[count] = tabs[i].id;
                urls[count] = tabs[i].waiting_url ? wdup(tabs[i].waiting_url) : tab_source(&tabs[i]);
                ++count;
            }
            for (int i = 0; i < MAX_TABS; ++i) dispose_tab(&tabs[i]);
            view = NULL;
            release_environment();
            environment_broken = 0;
            pump_until(&browser_exited, 8000);
            if (ensure_environment()) {
                for (int i = 0; i < count; ++i) {
                    Tab *tab = create_tab(ids[i]);
                    if (tab && urls[i] && urls[i][0] && _wcsicmp(urls[i], L"about:blank")) ICoreWebView2_Navigate(tab->web, urls[i]);
                    if (tab && ids[i] == active) view = tab;
                }
                if (!view) for (int i = 0; i < MAX_TABS && !view; ++i) if (tabs[i].used) view = &tabs[i];
                if (view) {
                    active_tab_id = view->id;
                    place_tab(view, bx, by, bw, bh);
                    show_tab(view, visible && host_visible);
                }
            } else {
                strcpy(last_error, "Could not restart the browser with the selected route.");
            }
            for (int i = 0; i < count; ++i) free(urls[i]);
            ++tabs_revision;
            changed(129);
        }
        return;
    }
    for (int i = 0; i < MAX_TABS; ++i) if (tabs[i].used) apply_privacy(&tabs[i]);
    if (opal_win_privacy_route_ready()) {
        for (int i = 0; i < MAX_TABS; ++i) {
            if (!tabs[i].used || !tabs[i].waiting_url) continue;
            wchar_t *url = tabs[i].waiting_url;
            tabs[i].waiting_url = NULL;
            ICoreWebView2_Navigate(tabs[i].web, url);
            free(url);
        }
    }
    if (reload && view && view->web && !tab_blank(view)) ICoreWebView2_Reload(view->web);
}

/* ------------------------------------------------------------ test hooks */
/* Isolated native tests exercise the same WebView2, not a mock browser. */
void opal_browser_test_html(const char *html) {
    if (!view || !view->web) return;
    free(view->html);
    view->html = _strdup(html ? html : "");
    ICoreWebView2_Navigate(view->web, L"https://opal.invalid/");
}
void opal_browser_test_pump(void) {
    SDL_PumpEvents();
    static volatile LONG never;
    pump_until(&never, 10);
}
void opal_browser_test_focus(void) {
    if (!view || !view->controller) return;
    ICoreWebView2Controller_MoveFocus(view->controller, COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
    /* Hidden fixture windows are never foreground, so Win32 may not report
     * the focus change; the page owns keyboard input from here. */
    page_focused = 1;
}
static HRESULT on_devtools(Handler *h, void *a, void *b) { (void)h; (void)a; (void)b; return S_OK; }
static void devtools_key(const char *type, const char *text, int repeat) {
    if (!view || !view->web) return;
    char params[256];
    wchar_t *literal = js_string(text);
    char *escaped = literal ? utf8(literal) : NULL;
    if (!strcmp(type, "keyUp")) snprintf(params, sizeof(params), "{\"type\":\"keyUp\",\"key\":%s}", escaped ? escaped : "\"\"");
    else snprintf(params, sizeof(params), "{\"type\":\"keyDown\",\"key\":%s,\"text\":%s,\"unmodifiedText\":%s,\"autoRepeat\":%s}", escaped ? escaped : "\"\"", escaped ? escaped : "\"\"", escaped ? escaped : "\"\"", repeat ? "true" : "false");
    wchar_t *w = wide(params);
    Handler *h = handler(&IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler, on_devtools, 0, NULL, NULL);
    if (w && h) ICoreWebView2_CallDevToolsProtocolMethod(view->web, L"Input.dispatchKeyEvent", w, (void *)h);
    if (h) handler_release(h);
    free(w);
    free(escaped);
    free(literal);
}
/* Key events go to the renderer through DevTools input, never through the
 * desktop input queue. Command keys take the same path as a real
 * AcceleratorKeyPressed event. */
void opal_browser_test_key(const char *text, unsigned short code, int command, int repeat) {
    (void)code;
    if (command) {
        char c = text && text[0] ? text[0] : 0;
        if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
        handle_shortcut((UINT)(unsigned char)c, 1, 0);
        return;
    }
    devtools_key("keyDown", text, repeat);
    devtools_key("keyUp", text, repeat);
}
int opal_browser_test_attached(void) {
    return view && clip_host && IsWindow(clip_host) && GetParent(clip_host) == sdl_hwnd && view->bw > 0 && view->bh > 0;
}
int opal_browser_test_visible(void) { return view && view->visible && host_visible; }
double opal_browser_test_page_width(void) { return view ? view->bw : 0; }
double opal_browser_test_clip_width(void) { return host_w; }
int opal_browser_test_popup_hole(void) { return clip_host && hole_set && host_region_set; }
int opal_browser_test_popup_passthrough(void) {
    if (!clip_host || !hole_set || !host_region_set) return 0;
    HRGN region = CreateRectRgn(0, 0, 0, 0);
    int type = GetWindowRgn(clip_host, region);
    int cx = (hole.left + hole.right) / 2 - (int)host_x, cy = (hole.top + hole.bottom) / 2 - (int)host_y;
    int inside_host = cx >= 0 && cy >= 0 && cx < (int)host_w && cy < (int)host_h;
    int passes = type != ERROR && inside_host && !PtInRegion(region, cx, cy);
    DeleteObject(region);
    return passes;
}
static int snapshot_result;
static HRESULT on_snapshot(Handler *h, void *a, void *b) {
    (void)b;
    IStream *stream = h->data;
    if (stream) IStream_Release(stream);
    snapshot_result = SUCCEEDED((HRESULT)(LONG_PTR)a) ? 1 : -1;
    return S_OK;
}
void opal_browser_test_snapshot(const char *path) {
    snapshot_result = 0;
    wchar_t *file = wide(path);
    IStream *stream = NULL;
    if (!view || !file || FAILED(SHCreateStreamOnFileEx(file, STGM_CREATE | STGM_WRITE, FILE_ATTRIBUTE_NORMAL, TRUE, NULL, &stream))) {
        free(file);
        snapshot_result = -1;
        return;
    }
    free(file);
    Handler *h = handler(&IID_ICoreWebView2CapturePreviewCompletedHandler, on_snapshot, 0, stream, NULL);
    if (!h || FAILED(ICoreWebView2_CapturePreview(view->web, COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG, stream, (void *)h))) {
        if (h) { h->data = NULL; handler_release(h); }
        IStream_Release(stream);
        snapshot_result = -1;
        return;
    }
    handler_release(h);
}
int opal_browser_test_snapshot_result(void) { return snapshot_result; }
