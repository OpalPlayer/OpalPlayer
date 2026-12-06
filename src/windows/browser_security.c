/* Browser protections for the WebView2 browser: HTTPS-only and route-aware
 * navigation, host blocking, measurements, tracking-cookie cleanup, proxy
 * routes (browser-process arguments), Tor and verified proxy pools.
 * Implements the browser_privacy.zig ABI that src/macos/browser_extensions.m
 * and browser_security.m provide on macOS.
 *
 * Shared state belongs to the UI thread. Tor's log reader and pool probes run
 * on their own threads and publish only through the locked fields below. */
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shlobj.h>
#include <winhttp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wchar.h>
#include "browser_windows.h"

static size_t copy_out(const char *s, char *out, size_t cap) {
    if (!cap) return 0;
    if (!s) s = "";
    size_t len = strlen(s), n = len < cap - 1 ? len : cap - 1;
    if (n < len) while (n && ((unsigned char)s[n] & 0xc0) == 0x80) --n;
    if (n) memcpy(out, s, n);
    out[n] = 0;
    return n;
}
static wchar_t *to_wide(const char *s) {
    int n = MultiByteToWideChar(CP_UTF8, 0, s ? s : "", -1, NULL, 0);
    wchar_t *w = malloc((size_t)(n > 0 ? n : 1) * sizeof(wchar_t));
    if (w && !MultiByteToWideChar(CP_UTF8, 0, s ? s : "", -1, w, n > 0 ? n : 1)) w[0] = 0;
    return w;
}

/* ------------------------------------------------------------ small JSON */
static const char *ws(const char *p) {
    while (p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) ++p;
    return p;
}
static const char *skip_string(const char *p) {
    if (*p != '"') return NULL;
    for (++p; *p; ++p) {
        if (*p == '\\' && p[1]) ++p;
        else if (*p == '"') return p + 1;
    }
    return NULL;
}
static const char *skip_value(const char *p) {
    p = ws(p);
    if (!p || !*p) return NULL;
    if (*p == '"') return skip_string(p);
    if (*p == '{' || *p == '[') {
        int depth = 0;
        for (; *p; ++p) {
            if (*p == '"') { p = skip_string(p); if (!p) return NULL; --p; continue; }
            if (*p == '{' || *p == '[') ++depth;
            else if (*p == '}' || *p == ']') { if (--depth == 0) return p + 1; }
        }
        return NULL;
    }
    while (*p && *p != ',' && *p != '}' && *p != ']' && *p != ' ' && *p != '\r' && *p != '\n' && *p != '\t') ++p;
    return p;
}
/* Value of `key` in the object starting at `object`, or NULL. */
static const char *json_get(const char *object, const char *key) {
    const char *p = ws(object);
    if (!p || *p != '{') return NULL;
    p = ws(p + 1);
    size_t key_len = strlen(key);
    while (p && *p == '"') {
        const char *name = p + 1, *end = skip_string(p);
        if (!end) return NULL;
        p = ws(end);
        if (*p != ':') return NULL;
        const char *value = ws(p + 1);
        if ((size_t)(end - 1 - name) == key_len && !memcmp(name, key, key_len)) return value;
        p = ws(skip_value(value));
        if (!p || *p != ',') return NULL;
        p = ws(p + 1);
    }
    return NULL;
}
static int json_bool(const char *object, const char *key) {
    const char *v = json_get(object, key);
    return v && !strncmp(v, "true", 4);
}
static double json_number(const char *object, const char *key, double fallback) {
    const char *v = json_get(object, key);
    if (!v || (*v != '-' && (*v < '0' || *v > '9'))) return fallback;
    return strtod(v, NULL);
}
/* Decodes a JSON string value to UTF-8. */
static size_t json_string(const char *object, const char *key, char *out, size_t cap) {
    const char *v = json_get(object, key);
    size_t n = 0;
    if (!cap) return 0;
    out[0] = 0;
    if (!v || *v != '"') return 0;
    for (++v; *v && *v != '"' && n + 4 < cap; ++v) {
        unsigned c = (unsigned char)*v;
        if (c == '\\' && v[1]) {
            ++v;
            switch (*v) {
            case 'n': c = '\n'; break;
            case 't': c = '\t'; break;
            case 'r': c = '\r'; break;
            case 'b': c = '\b'; break;
            case 'f': c = '\f'; break;
            case 'u': {
                char hex[5] = {0};
                for (int i = 0; i < 4 && v[1]; ++i) hex[i] = *++v;
                c = (unsigned)strtoul(hex, NULL, 16);
                if (c < 0x80) out[n++] = (char)c;
                else if (c < 0x800) { out[n++] = (char)(0xc0 | (c >> 6)); out[n++] = (char)(0x80 | (c & 63)); }
                else { out[n++] = (char)(0xe0 | (c >> 12)); out[n++] = (char)(0x80 | ((c >> 6) & 63)); out[n++] = (char)(0x80 | (c & 63)); }
                continue;
            }
            default: c = (unsigned char)*v; break;
            }
        }
        out[n++] = (char)c;
    }
    out[n] = 0;
    return n;
}
/* Copies the raw JSON text of a value (used for arrays passed to scripts). */
static char *json_raw(const char *object, const char *key, const char *fallback) {
    const char *v = json_get(object, key), *end = v ? skip_value(v) : NULL;
    if (!v || !end) return _strdup(fallback);
    char *raw = malloc((size_t)(end - v) + 1);
    if (!raw) return NULL;
    memcpy(raw, v, (size_t)(end - v));
    raw[end - v] = 0;
    return raw;
}

/* ----------------------------------------------------------------- policy */
typedef struct Profile {
    char kind[16], host[260], username[130], password[260];
    int port;
} Profile;
#define MAX_PROFILES 16
static struct {
    int https_only, block_ads, block_trackers, clean_cookies, canvas, block_webrtc;
    char mode[16];
    int active_profile;
    Profile profiles[MAX_PROFILES];
    int profile_count;
    char *profiles_raw;
} policy;
static int configured;
static unsigned revision = 1;
static char *measurement_source;
static wchar_t *scripts[3];
static size_t script_count;
static wchar_t arguments[1024];
static unsigned long long counters[2][4]; /* bytes, ads, trackers, removed cookies */
static const char *ad_domains[] = {"doubleclick.net", "googlesyndication.com", "googleadservices.com", "adnxs.com", "adsrvr.org"};
static const char *tracker_domains[] = {"google-analytics.com", "googletagmanager.com", "scorecardresearch.com", "hotjar.com", "clarity.ms"};

static int proxy_selected(void) { return configured && policy.mode[0] && strcmp(policy.mode, "system") != 0; }
unsigned opal_win_privacy_revision(void) { return revision; }
size_t opal_win_privacy_scripts(const wchar_t **out, size_t cap) {
    size_t n = script_count < cap ? script_count : cap;
    for (size_t i = 0; i < n; ++i) out[i] = scripts[i];
    return n;
}
int opal_win_privacy_filter_all(void) { return policy.block_ads || policy.block_trackers || proxy_selected(); }
int opal_win_privacy_clean_cookies(void) { return policy.clean_cookies; }
void opal_security_stats(int private_mode, unsigned long long *bytes, unsigned long long *ads, unsigned long long *trackers, unsigned long long *cookies) {
    unsigned long long *s = counters[private_mode != 0];
    *bytes = s[0]; *ads = s[1]; *trackers = s[2]; *cookies = s[3];
}
void opal_security_reset_stats(int private_mode) {
    memset(counters[private_mode != 0], 0, sizeof(counters[0]));
    opal_win_browser_wake();
}
/* Hosts are compared in lowercase ASCII; IDNs arrive punycoded. */
static size_t uri_host(const wchar_t *uri, char *out, size_t cap) {
    const wchar_t *p = uri ? wcsstr(uri, L"://") : NULL;
    size_t n = 0;
    if (!p || !cap) return 0;
    p += 3;
    const wchar_t *end = p;
    while (*end && *end != L'/' && *end != L'?' && *end != L'#') ++end;
    for (const wchar_t *q = p; q < end; ++q) if (*q == L'@') p = q + 1;
    if (*p == L'[') {
        for (; p < end && *p != L']' && n + 2 < cap; ++p) out[n++] = (char)towlower(*p);
        if (p < end) out[n++] = ']';
    } else {
        for (; p < end && *p != L':' && n + 1 < cap; ++p) out[n++] = *p < 128 ? (char)towlower(*p) : '?';
    }
    while (n && out[n - 1] == '.') --n;
    out[n] = 0;
    return n;
}
static int host_matches(const char *host, const char **names, size_t count) {
    size_t len = strlen(host);
    for (size_t i = 0; i < count; ++i) {
        size_t m = strlen(names[i]);
        if (len == m && !strcmp(host, names[i])) return 1;
        if (len > m && host[len - m - 1] == '.' && !strcmp(host + len - m, names[i])) return 1;
    }
    return 0;
}
static int ipv4(const char *host, unsigned char octets[4]) {
    unsigned a, b, c, d;
    char tail;
    if (sscanf(host, "%u.%u.%u.%u%c", &a, &b, &c, &d, &tail) != 4 || a > 255 || b > 255 || c > 255 || d > 255) return 0;
    octets[0] = (unsigned char)a; octets[1] = (unsigned char)b; octets[2] = (unsigned char)c; octets[3] = (unsigned char)d;
    return 1;
}
static int ends_with(const char *s, const char *suffix) {
    size_t a = strlen(s), b = strlen(suffix);
    return a >= b && !strcmp(s + a - b, suffix);
}
/* Mirrors the macOS proxy guard: with a proxy selected, local names and
 * literal IPv6 addresses never load (they would bypass or probe the route). */
static int local_host(const char *host) {
    unsigned char o[4];
    if (!strcmp(host, "localhost") || ends_with(host, ".localhost") || ends_with(host, ".local") || host[0] == '[') return 1;
    if (!ipv4(host, o)) return 0;
    return o[0] == 127 || o[0] == 10 || (o[0] == 0 && !o[1] && !o[2] && !o[3]) || (o[0] == 192 && o[1] == 168) || (o[0] == 172 && o[1] >= 16 && o[1] <= 31) || (o[0] == 169 && o[1] == 254);
}
static int loopback_host(const char *host) {
    unsigned char o[4];
    if (!strcmp(host, "localhost") || !strcmp(host, "[::1]")) return 1;
    return ipv4(host, o) && o[0] == 127;
}
int opal_win_privacy_request(const wchar_t *uri, int private_mode) {
    char host[300];
    if (!uri_host(uri, host, sizeof(host))) return 0;
    if (proxy_selected() && local_host(host)) return 1;
    int which = policy.block_ads && host_matches(host, ad_domains, sizeof(ad_domains) / sizeof(ad_domains[0])) ? 1 : policy.block_trackers && host_matches(host, tracker_domains, sizeof(tracker_domains) / sizeof(tracker_domains[0])) ? 2 : 0;
    if (!which) return 0;
    ++counters[private_mode != 0][which];
    opal_win_browser_wake();
    return 1;
}
int opal_win_privacy_route_ready(void);
int opal_win_privacy_navigation(const wchar_t *uri, char *error, size_t cap) {
    int http = uri && !_wcsnicmp(uri, L"http:", 5), https = uri && !_wcsnicmp(uri, L"https:", 6);
    if (!http && !https) return 1;
    char host[300];
    uri_host(uri, host, sizeof(host));
    if ((policy.https_only && http && !loopback_host(host)) || !opal_win_privacy_route_ready()) {
        copy_out("Page blocked by the selected privacy route or HTTPS-only setting.", error, cap);
        return 0;
    }
    if (proxy_selected() && local_host(host)) {
        copy_out("Local and literal IPv6 pages require System proxy mode.", error, cap);
        return -1;
    }
    return 1;
}
void opal_win_privacy_message(const wchar_t *json, int private_mode) {
    int n = WideCharToMultiByte(CP_UTF8, 0, json, -1, NULL, 0, NULL, NULL);
    if (n <= 0 || n > 4096) return;
    char text[4096];
    WideCharToMultiByte(CP_UTF8, 0, json, -1, text, n, NULL, NULL);
    double bytes = json_number(text, "bytes", -1);
    if (bytes > 0 && bytes <= 1099511627776.0) counters[private_mode != 0][0] += (unsigned long long)bytes;
    opal_win_browser_wake();
}
int opal_win_privacy_tracking_cookie(const wchar_t *name) {
    static const wchar_t *names[] = {L"_ga", L"_gid", L"_gat", L"_fbp", L"_fbc", L"_gcl_au", L"__utma", L"__utmb", L"__utmc", L"__utmt", L"__utmz"};
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); ++i) if (!wcscmp(name, names[i])) return 1;
    return !wcsncmp(name, L"_ga_", 4) || !wcsncmp(name, L"_gat_", 5);
}
void opal_win_privacy_cookie_removed(int private_mode) {
    ++counters[private_mode != 0][3];
    opal_win_browser_wake();
}

/* -------------------------------------------------------------- scripts */
static char *replace(const char *text, const char *needle, const char *with) {
    if (!text) return NULL;
    size_t tl = strlen(text), nl = strlen(needle), wl = strlen(with), count = 0;
    for (const char *p = strstr(text, needle); p; p = strstr(p + nl, needle)) ++count;
    char *out = malloc(tl + count * (wl > nl ? wl - nl : 0) + 1), *o = out;
    if (!out) return NULL;
    for (const char *p = text;;) {
        const char *hit = strstr(p, needle);
        if (!hit) { strcpy(o, p); break; }
        memcpy(o, p, (size_t)(hit - p)); o += hit - p;
        memcpy(o, with, wl); o += wl;
        p = hit + nl;
    }
    return out;
}
static void rebuild_scripts(const char *canvas_source, const char *exceptions) {
    for (size_t i = 0; i < script_count; ++i) free(scripts[i]);
    script_count = 0;
    if (policy.canvas && canvas_source && canvas_source[0]) {
        char *script = replace(canvas_source, "__OPAL_EXCEPTIONS__", exceptions ? exceptions : "[]");
        if (script) { scripts[script_count++] = to_wide(script); free(script); }
    }
    if (measurement_source) {
        /* Blocking and its counts happen natively in WebResourceRequested;
         * the page script reports transfer sizes only. */
        char *messaging = replace(measurement_source, "window.webkit.messageHandlers.opalPrivacy.postMessage(", "window.chrome.webview.postMessage(");
        char *script = messaging ? replace(messaging, "__OPAL_POLICY__", "{\"block_ads\":false,\"block_trackers\":false,\"ad_domains\":[],\"tracker_domains\":[]}") : NULL;
        if (script) scripts[script_count++] = to_wide(script);
        free(script);
        free(messaging);
    }
    if (policy.block_webrtc || !strcmp(policy.mode, "tor"))
        scripts[script_count++] = to_wide("for(const k of ['RTCPeerConnection','webkitRTCPeerConnection']){try{Object.defineProperty(window,k,{value:undefined,writable:false,configurable:false})}catch(e){}}");
}

/* ------------------------------------------------------------ pool state */
static CRITICAL_SECTION pool_lock;
static int pool_lock_ready;
static Profile pool_profiles[MAX_PROFILES];
static int pool_count;
static int pool_health[MAX_PROFILES];
static double pool_expiry[MAX_PROFILES];
static volatile LONG pool_epoch;
static int pool_selected = -1;
static void lock_pool(void) {
    if (!pool_lock_ready) { InitializeCriticalSection(&pool_lock); pool_lock_ready = 1; }
    EnterCriticalSection(&pool_lock);
}
static void unlock_pool(void) { LeaveCriticalSection(&pool_lock); }
static double now_seconds(void) { return (double)time(NULL); }
static int verified_index(void) {
    double now = now_seconds();
    int result = -1;
    lock_pool();
    if (pool_selected >= 0 && pool_selected < pool_count && pool_health[pool_selected] == 2 && pool_expiry[pool_selected] > now) result = pool_selected;
    for (int i = 0; result < 0 && i < pool_count; ++i) if (pool_health[i] == 2 && pool_expiry[i] > now) result = i;
    unlock_pool();
    return result;
}

/* ------------------------------------------------------------------- Tor */
static HANDLE tor_process, tor_job;
static volatile LONG tor_epoch, tor_progress, tor_ready;
static int tor_state, tor_port, tor_requested;
static char tor_message[160] = "Tor is off";
static int tor_running(void) { return tor_process && WaitForSingleObject(tor_process, 0) == WAIT_TIMEOUT; }
static void refresh_tor(void) {
    if (tor_state == 1 && tor_ready) { tor_state = 2; copy_out("Connected to Tor", tor_message, sizeof(tor_message)); }
    if ((tor_state == 1 || tor_state == 2) && !tor_running()) {
        tor_state = -1;
        copy_out("Tor stopped. Traffic stays blocked until you reconnect or change routes.", tor_message, sizeof(tor_message));
        opal_win_browser_wake();
    }
}
int opal_security_tor_status(void) { refresh_tor(); return tor_state; }
int opal_security_tor_pid(void) { return tor_running() ? (int)GetProcessId(tor_process) : 0; }
int opal_security_tor_progress(void) { return (int)tor_progress; }
int opal_security_tor_port(void) { refresh_tor(); return tor_state == 2 && tor_running() ? tor_port : 9; }
size_t opal_security_tor_message(char *out, size_t cap) {
    refresh_tor();
    if (tor_state == 1) {
        char text[64];
        snprintf(text, sizeof(text), "Connecting to Tor\xe2\x80\xa6");
        return copy_out(text, out, cap);
    }
    return copy_out(tor_message, out, cap);
}
static int ensure_winsock(void) {
    static int ready;
    if (!ready) { WSADATA data; ready = WSAStartup(MAKEWORD(2, 2), &data) == 0; }
    return ready;
}
static SOCKET connect_with_timeout(const char *host, int port, DWORD timeout_ms) {
    char service[16];
    struct addrinfo hints = {0}, *found = NULL;
    if (!ensure_winsock()) return INVALID_SOCKET;
    snprintf(service, sizeof(service), "%d", port);
    hints.ai_socktype = SOCK_STREAM;
    char bare[260];
    copy_out(host, bare, sizeof(bare));
    size_t len = strlen(bare);
    if (len > 1 && bare[0] == '[' && bare[len - 1] == ']') { memmove(bare, bare + 1, len - 2); bare[len - 2] = 0; }
    if (getaddrinfo(bare, service, &hints, &found) != 0) return INVALID_SOCKET;
    SOCKET s = INVALID_SOCKET;
    for (struct addrinfo *a = found; a && s == INVALID_SOCKET; a = a->ai_next) {
        s = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        u_long nonblocking = 1;
        ioctlsocket(s, FIONBIO, &nonblocking);
        connect(s, a->ai_addr, (int)a->ai_addrlen);
        fd_set writable, failed;
        FD_ZERO(&writable); FD_ZERO(&failed);
        FD_SET(s, &writable); FD_SET(s, &failed);
        struct timeval tv = {(long)(timeout_ms / 1000), (long)((timeout_ms % 1000) * 1000)};
        if (select(0, NULL, &writable, &failed, &tv) != 1 || !FD_ISSET(s, &writable)) { closesocket(s); s = INVALID_SOCKET; continue; }
        nonblocking = 0;
        ioctlsocket(s, FIONBIO, &nonblocking);
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&timeout_ms, sizeof(timeout_ms));
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, (const char *)&timeout_ms, sizeof(timeout_ms));
    }
    freeaddrinfo(found);
    return s;
}
int opal_security_test_tor_listener(void) {
    if (!tor_running() || tor_port <= 0) return 0;
    SOCKET s = connect_with_timeout("127.0.0.1", tor_port, 200);
    if (s == INVALID_SOCKET) return 0;
    unsigned char hello[] = {5, 1, 0}, reply[2] = {0};
    int ok = send(s, (const char *)hello, 3, 0) == 3 && recv(s, (char *)reply, 2, 0) == 2 && reply[0] == 5 && reply[1] == 0;
    closesocket(s);
    return ok;
}
typedef struct TorReader {
    HANDLE pipe;
    LONG epoch;
} TorReader;
static DWORD WINAPI read_tor(void *data) {
    TorReader *reader = data;
    char pending[4352];
    size_t used = 0;
    for (;;) {
        DWORD got = 0;
        if (used > 4096) { memmove(pending, pending + used - 256, 256); used = 256; }
        if (!ReadFile(reader->pipe, pending + used, (DWORD)(sizeof(pending) - 1 - used), &got, NULL) || !got) break;
        used += got;
        pending[used] = 0;
        if (reader->epoch != tor_epoch) continue;
        for (const char *p = strstr(pending, "Bootstrapped "); p; p = strstr(p + 1, "Bootstrapped ")) {
            int progress = atoi(p + 13);
            if (progress < 0 || progress > 100) continue;
            InterlockedExchange(&tor_progress, progress);
            if (progress == 100) InterlockedExchange(&tor_ready, 1);
        }
        opal_win_browser_wake();
    }
    CloseHandle(reader->pipe);
    free(reader);
    return 0;
}
static void stop_tor(void) {
    InterlockedIncrement(&tor_epoch);
    if (tor_process) {
        if (tor_running()) TerminateProcess(tor_process, 0);
        WaitForSingleObject(tor_process, 2000);
        CloseHandle(tor_process);
        tor_process = NULL;
    }
    tor_state = 0;
    InterlockedExchange(&tor_progress, 0);
    InterlockedExchange(&tor_ready, 0);
    tor_port = 0;
    copy_out("Tor is off", tor_message, sizeof(tor_message));
}
void opal_security_tor_retry(void) {
    stop_tor();
    tor_requested = 0;
    opal_win_browser_wake();
}
static int find_tor(wchar_t *out, size_t cap) {
    wchar_t exe[MAX_PATH];
    if (GetModuleFileNameW(NULL, exe, MAX_PATH)) {
        wchar_t *slash = wcsrchr(exe, L'\\');
        if (slash) {
            *slash = 0;
            const wchar_t *relative[] = {L"\\tor\\tor.exe", L"\\tor.exe"};
            for (int i = 0; i < 2; ++i) {
                _snwprintf(out, cap, L"%ls%ls", exe, relative[i]);
                out[cap - 1] = 0;
                if (GetFileAttributesW(out) != INVALID_FILE_ATTRIBUTES) return 1;
            }
        }
    }
    if (SearchPathW(NULL, L"tor.exe", NULL, (DWORD)cap, out, NULL)) return 1;
    wchar_t base[MAX_PATH];
    if (GetEnvironmentVariableW(L"USERPROFILE", base, MAX_PATH)) {
        _snwprintf(out, cap, L"%ls\\Desktop\\Tor Browser\\Browser\\TorBrowser\\Tor\\tor.exe", base);
        out[cap - 1] = 0;
        if (GetFileAttributesW(out) != INVALID_FILE_ATTRIBUTES) return 1;
    }
    return 0;
}
static void start_tor(const char *directory) {
    tor_requested = 1;
    tor_state = -1;
    copy_out("Install Tor to enable this route (tor.exe on PATH or next to Opal).", tor_message, sizeof(tor_message));
    wchar_t executable[MAX_PATH];
    if (!find_tor(executable, MAX_PATH)) { opal_win_browser_wake(); return; }
    wchar_t *dir = to_wide(directory);
    if (!dir) return;
    for (wchar_t *p = dir; *p; ++p) if (*p == L'/') *p = L'\\';
    int made = SHCreateDirectoryExW(NULL, dir, NULL);
    if (made != ERROR_SUCCESS && made != ERROR_ALREADY_EXISTS && made != ERROR_FILE_EXISTS) {
        copy_out("Cannot create Tor data directory.", tor_message, sizeof(tor_message));
        free(dir);
        return;
    }
    wchar_t config[MAX_PATH * 2];
    _snwprintf(config, MAX_PATH * 2, L"%ls\\browser.torrc", dir);
    config[MAX_PATH * 2 - 1] = 0;
    FILE *f = _wfopen(config, L"wb");
    if (!f || fputs("# Managed browser route\n", f) < 0) {
        if (f) fclose(f);
        copy_out("Cannot write Tor configuration.", tor_message, sizeof(tor_message));
        free(dir);
        return;
    }
    fclose(f);
    SOCKET probe = ensure_winsock() ? socket(AF_INET, SOCK_STREAM, 0) : INVALID_SOCKET;
    struct sockaddr_in address = {0};
    int length = sizeof(address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (probe == INVALID_SOCKET || bind(probe, (struct sockaddr *)&address, sizeof(address)) || getsockname(probe, (struct sockaddr *)&address, &length)) {
        if (probe != INVALID_SOCKET) closesocket(probe);
        copy_out("Cannot reserve a local Tor port.", tor_message, sizeof(tor_message));
        free(dir);
        return;
    }
    tor_port = ntohs(address.sin_port);
    closesocket(probe);
    wchar_t command[MAX_PATH * 8];
    _snwprintf(command, MAX_PATH * 8, L"\"%ls\" --defaults-torrc \"%ls\" -f \"%ls\" --RunAsDaemon 0 --ClientOnly 1 --ControlPort 0 --SocksPort 127.0.0.1:%d --DataDirectory \"%ls\" --AvoidDiskWrites 1 --Log \"notice stdout\"", executable, config, config, tor_port, dir);
    command[MAX_PATH * 8 - 1] = 0;
    free(dir);
    SECURITY_ATTRIBUTES inherit = {sizeof(inherit), NULL, TRUE};
    HANDLE read_end = NULL, write_end = NULL;
    if (!CreatePipe(&read_end, &write_end, &inherit, 0)) return;
    SetHandleInformation(read_end, HANDLE_FLAG_INHERIT, 0);
    STARTUPINFOW startup = {0};
    startup.cb = sizeof(startup);
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdOutput = write_end;
    startup.hStdError = write_end;
    startup.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
    PROCESS_INFORMATION process = {0};
    LONG epoch = InterlockedIncrement(&tor_epoch);
    tor_state = 1;
    InterlockedExchange(&tor_progress, 0);
    InterlockedExchange(&tor_ready, 0);
    if (!CreateProcessW(NULL, command, NULL, NULL, TRUE, CREATE_NO_WINDOW | CREATE_SUSPENDED, NULL, NULL, &startup, &process)) {
        CloseHandle(read_end);
        CloseHandle(write_end);
        tor_state = -1;
        copy_out("Tor could not start. Check its installation and retry.", tor_message, sizeof(tor_message));
        opal_win_browser_wake();
        return;
    }
    CloseHandle(write_end);
    /* Tor never outlives Opal. */
    if (!tor_job) {
        tor_job = CreateJobObjectW(NULL, NULL);
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (tor_job) SetInformationJobObject(tor_job, JobObjectExtendedLimitInformation, &limits, sizeof(limits));
    }
    if (tor_job) AssignProcessToJobObject(tor_job, process.hProcess);
    ResumeThread(process.hThread);
    CloseHandle(process.hThread);
    tor_process = process.hProcess;
    TorReader *reader = malloc(sizeof(TorReader));
    HANDLE thread = NULL;
    if (reader) {
        reader->pipe = read_end;
        reader->epoch = epoch;
        thread = CreateThread(NULL, 0, read_tor, reader, 0, NULL);
    }
    if (thread) CloseHandle(thread);
    else { free(reader); CloseHandle(read_end); }
    opal_win_browser_wake();
}
void opal_security_tick(const char *directory, int use_tor) {
    if (use_tor && !tor_requested) start_tor(directory);
    else if (!use_tor && tor_requested) { stop_tor(); tor_requested = 0; opal_win_browser_wake(); }
    refresh_tor();
    if (!strcmp(policy.mode, "pool") && pool_selected >= 0 && verified_index() != pool_selected) { pool_selected = -1; opal_win_browser_wake(); }
}
int opal_win_privacy_route_ready(void) {
    if (!strcmp(policy.mode, "tor")) { refresh_tor(); return tor_state == 2 && tor_running(); }
    if (!strcmp(policy.mode, "pool")) return verified_index() >= 0;
    return 1;
}

/* ------------------------------------------------------------ pool probes */
/* A pool contains only endpoints that completed a real request through their
 * configured proxy. No direct fallback; successful leases last six hours. */
typedef struct Probe {
    LONG epoch;
    int index;
    Profile profile;
} Probe;
static int probe_http(const Profile *p) {
    wchar_t proxy[300];
    _snwprintf(proxy, 300, L"%hs:%d", p->host, p->port);
    proxy[299] = 0;
    HINTERNET session = WinHttpOpen(L"Opal", WINHTTP_ACCESS_TYPE_NAMED_PROXY, proxy, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session) return 0;
    WinHttpSetTimeouts(session, 8000, 8000, 8000, 10000);
    int ok = 0;
    HINTERNET connection = WinHttpConnect(session, L"example.com", INTERNET_DEFAULT_HTTPS_PORT, 0);
    HINTERNET request = connection ? WinHttpOpenRequest(connection, L"GET", L"/", NULL, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE) : NULL;
    if (request) {
        if (p->username[0]) {
            wchar_t *user = to_wide(p->username), *pass = to_wide(p->password);
            if (user && pass) WinHttpSetCredentials(request, WINHTTP_AUTH_TARGET_PROXY, WINHTTP_AUTH_SCHEME_BASIC, user, pass, NULL);
            free(user);
            free(pass);
        }
        DWORD status = 0, size = sizeof(status);
        if (WinHttpSendRequest(request, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0) && WinHttpReceiveResponse(request, NULL) &&
            WinHttpQueryHeaders(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &status, &size, WINHTTP_NO_HEADER_INDEX))
            ok = status >= 200 && status < 400;
        WinHttpCloseHandle(request);
    }
    if (connection) WinHttpCloseHandle(connection);
    WinHttpCloseHandle(session);
    return ok;
}
/* SOCKS5 endpoints are verified by an authenticated CONNECT to example.com:443
 * through the proxy (WinHTTP has no SOCKS client). */
static int probe_socks(const Profile *p) {
    SOCKET s = connect_with_timeout(p->host, p->port, 8000);
    if (s == INVALID_SOCKET) return 0;
    int ok = 0;
    int auth = p->username[0] != 0;
    unsigned char hello[4] = {5, 1, auth ? 2 : 0}, reply[262];
    if (send(s, (const char *)hello, 3, 0) != 3 || recv(s, (char *)reply, 2, 0) != 2 || reply[0] != 5 || reply[1] != (auth ? 2 : 0)) goto done;
    if (auth) {
        unsigned char login[515];
        size_t u = strlen(p->username), w = strlen(p->password), n = 0;
        if (u > 255 || w > 255) goto done;
        login[n++] = 1; login[n++] = (unsigned char)u; memcpy(login + n, p->username, u); n += u;
        login[n++] = (unsigned char)w; memcpy(login + n, p->password, w); n += w;
        if (send(s, (const char *)login, (int)n, 0) != (int)n || recv(s, (char *)reply, 2, 0) != 2 || reply[1] != 0) goto done;
    }
    {
        static const char target[] = "example.com";
        unsigned char request[64] = {5, 1, 0, 3, (unsigned char)(sizeof(target) - 1)};
        size_t n = 5;
        memcpy(request + n, target, sizeof(target) - 1); n += sizeof(target) - 1;
        request[n++] = 443 >> 8; request[n++] = 443 & 255;
        ok = send(s, (const char *)request, (int)n, 0) == (int)n && recv(s, (char *)reply, 4, 0) == 4 && reply[0] == 5 && reply[1] == 0;
    }
done:
    closesocket(s);
    return ok;
}
static DWORD WINAPI run_probe(void *data) {
    Probe *probe = data;
    /* WinHTTP cannot speak TLS to an HTTPS proxy, so those stay unverified. */
    int ok = !strcmp(probe->profile.kind, "socks5") ? probe_socks(&probe->profile) : !strcmp(probe->profile.kind, "http") ? probe_http(&probe->profile) : 0;
    lock_pool();
    if (probe->epoch == pool_epoch && probe->index < pool_count) {
        pool_health[probe->index] = ok ? 2 : -1;
        pool_expiry[probe->index] = ok ? now_seconds() + 21600 : 0;
    }
    unlock_pool();
    SecureZeroMemory(&probe->profile, sizeof(probe->profile));
    free(probe);
    opal_win_browser_wake();
    return 0;
}
void opal_security_pool_scan(void) {
    lock_pool();
    LONG epoch = InterlockedIncrement(&pool_epoch);
    pool_count = policy.profile_count;
    memcpy(pool_profiles, policy.profiles, sizeof(pool_profiles));
    pool_selected = -1;
    for (int i = 0; i < pool_count; ++i) { pool_health[i] = 1; pool_expiry[i] = 0; }
    unlock_pool();
    for (int i = 0; i < pool_count; ++i) {
        Probe *probe = malloc(sizeof(Probe));
        if (!probe) continue;
        probe->epoch = epoch;
        probe->index = i;
        probe->profile = pool_profiles[i];
        HANDLE thread = CreateThread(NULL, 0, run_probe, probe, 0, NULL);
        if (thread) CloseHandle(thread);
        else { free(probe); lock_pool(); pool_health[i] = -1; unlock_pool(); }
    }
    opal_win_browser_wake();
}
int opal_security_pool_health(int index) {
    lock_pool();
    int health = index >= 0 && index < pool_count ? pool_health[index] : 0;
    unlock_pool();
    return health;
}
int opal_security_pool_selected(void) { return verified_index(); }
void opal_security_test_pool_lease(int index, double seconds) {
    lock_pool();
    if (index >= 0 && index < pool_count) { pool_health[index] = 2; pool_expiry[index] = now_seconds() + seconds; }
    unlock_pool();
}
int opal_security_pool_count(void) {
    double now = now_seconds();
    int n = 0;
    lock_pool();
    for (int i = 0; i < pool_count; ++i) if (pool_health[i] == 2 && pool_expiry[i] > now) ++n;
    unlock_pool();
    return n;
}
void opal_security_pool_rotate(void) {
    int current = verified_index();
    double now = now_seconds();
    lock_pool();
    for (int i = 1; i <= pool_count; ++i) {
        int next = ((current > 0 ? current : 0) + i) % pool_count;
        if (pool_health[next] == 2 && pool_expiry[next] > now) { pool_selected = next; break; }
    }
    unlock_pool();
    opal_win_browser_wake();
}
void opal_win_privacy_route_failed(void) {
    if (strcmp(policy.mode, "pool") || pool_selected < 0) return;
    lock_pool();
    if (pool_selected < pool_count) { pool_health[pool_selected] = -1; pool_expiry[pool_selected] = 0; }
    pool_selected = -1;
    unlock_pool();
    opal_win_browser_wake();
}
int opal_security_rules_ready(void) { return 1; }
void opal_security_shutdown(void) {
    stop_tor();
    tor_requested = 0;
    InterlockedIncrement(&pool_epoch);
}

/* --------------------------------------------------------- proxy routes */
static const wchar_t *compute_arguments(void) {
    arguments[0] = 0;
    if (!proxy_selected()) return arguments;
    Profile route;
    memset(&route, 0, sizeof(route));
    int have = 0;
    if (!strcmp(policy.mode, "tor")) {
        strcpy(route.kind, "socks5");
        strcpy(route.host, "127.0.0.1");
        route.port = opal_security_tor_port();
        have = 1;
    } else if (!strcmp(policy.mode, "pool")) {
        int index = verified_index();
        lock_pool();
        if (index >= 0 && index < pool_count) { route = pool_profiles[index]; have = 1; pool_selected = index; }
        unlock_pool();
    } else if (policy.active_profile >= 0 && policy.active_profile < policy.profile_count) {
        route = policy.profiles[policy.active_profile];
        have = 1;
    }
    /* An unready Tor route or empty pool points at a closed local port,
     * never at the system route. */
    if (!have) { strcpy(route.kind, "socks5"); strcpy(route.host, "127.0.0.1"); route.port = 9; }
    const char *scheme = !strcmp(route.kind, "https") ? "https" : !strcmp(route.kind, "http") ? "http" : "socks5";
    _snwprintf(arguments, sizeof(arguments) / sizeof(arguments[0]), L"--proxy-server=%hs://%hs:%d --proxy-bypass-list=<-loopback>", scheme, route.host, route.port);
    arguments[sizeof(arguments) / sizeof(arguments[0]) - 1] = 0;
    SecureZeroMemory(&route, sizeof(route));
    return arguments;
}
const wchar_t *opal_win_privacy_arguments(void) { return arguments; }
int opal_browser_proxy_supported(void) { return 1; }

/* ----------------------------------------------------- browser_privacy ABI */
static void parse_profiles(const char *json) {
    policy.profile_count = 0;
    const char *list = json_get(json, "profiles");
    if (!list || *list != '[') return;
    const char *p = ws(list + 1);
    while (p && *p == '{' && policy.profile_count < MAX_PROFILES) {
        Profile *row = &policy.profiles[policy.profile_count++];
        memset(row, 0, sizeof(*row));
        json_string(p, "kind", row->kind, sizeof(row->kind));
        json_string(p, "host", row->host, sizeof(row->host));
        json_string(p, "username", row->username, sizeof(row->username));
        json_string(p, "password", row->password, sizeof(row->password));
        row->port = (int)json_number(p, "port", 0);
        p = ws(skip_value(p));
        if (!p || *p != ',') break;
        p = ws(p + 1);
    }
}
void opal_extensions_security_configure(const char *script) {
    free(measurement_source);
    measurement_source = _strdup(script ? script : "");
}
void opal_extensions_configure(const char *json, const char *script, int reload) {
    if (!json || *ws(json) != '{') return;
    char *profiles_raw = json_raw(json, "profiles", "[]");
    if (configured && policy.profiles_raw && profiles_raw && strcmp(policy.profiles_raw, profiles_raw)) {
        lock_pool();
        InterlockedIncrement(&pool_epoch);
        pool_count = 0;
        pool_selected = -1;
        unlock_pool();
    }
    free(policy.profiles_raw);
    SecureZeroMemory(policy.profiles, sizeof(policy.profiles));
    policy.profiles_raw = profiles_raw;
    policy.https_only = json_bool(json, "https_only");
    policy.block_ads = json_bool(json, "block_ads");
    policy.block_trackers = json_bool(json, "block_trackers");
    policy.clean_cookies = json_bool(json, "clean_tracking_cookies");
    policy.canvas = json_bool(json, "canvas");
    policy.block_webrtc = json_bool(json, "block_webrtc");
    if (!json_string(json, "proxy_mode", policy.mode, sizeof(policy.mode))) strcpy(policy.mode, "system");
    policy.active_profile = (int)json_number(json, "active_profile", 0);
    parse_profiles(json);
    configured = 1;
    char *exceptions = json_raw(json, "canvas_exceptions", "[]");
    rebuild_scripts(script, exceptions);
    free(exceptions);
    compute_arguments();
    ++revision;
    opal_win_browser_settings_changed(reload);
}
int opal_extensions_ready(void) { return opal_win_browser_tab_count() > 0; }
unsigned opal_extensions_generation(void) { return 1; }
unsigned long long opal_extensions_test_settings_applications(void) { return opal_win_browser_settings_applications(); }
int opal_extensions_test_tab_count(void) { return opal_win_browser_tab_count(); }

/* WebView2 can load unpacked Chromium extensions, but it has no API to show
 * an extension's action popup or options page, and Opal's pinned blocker is
 * the Safari build of uBlock Origin Lite. Extensions are reported as
 * unavailable on Windows; the UI says so and never offers them. */
int opal_extensions_supported(void) { return 0; }
void opal_extension_load(int slot, const char *path) { (void)slot; (void)path; }
void opal_extension_unload(int slot) { (void)slot; }
int opal_extension_status(int slot, char *name, size_t name_cap, char *message, size_t cap) {
    (void)slot;
    copy_out("", name, name_cap);
    copy_out("Browser extensions are not available on Windows.", message, cap);
    return 0;
}
void opal_extension_action(int slot, int options) { (void)slot; (void)options; }
void opal_extension_action_at(int slot, double x, double y, double w, double h) { (void)slot; (void)x; (void)y; (void)w; (void)h; }
unsigned long long opal_extension_icon_revision(void) { return 1; }
size_t opal_extension_icon_copy(int slot, unsigned char *out, size_t cap) { (void)slot; (void)out; (void)cap; return 0; }
void opal_extension_pick(void) {}
size_t opal_extension_take_error(char *out, size_t cap) { (void)out; (void)cap; return 0; }
size_t opal_extension_take_import(char *path, size_t cap, char *name, size_t name_cap) { (void)path; (void)cap; (void)name; (void)name_cap; return 0; }

/* Test-only DOM probes use the production page and never enable a remote bridge. */
static char *probe_result;
static void probe_done(const char *text) {
    free(probe_result);
    probe_result = _strdup(text ? text : "");
}
void opal_extensions_test_eval(const char *js) {
    free(probe_result);
    probe_result = NULL;
    opal_win_browser_eval(js, probe_done);
}
int opal_extensions_test_result(char *out, size_t cap) {
    if (!probe_result) return 0;
    copy_out(probe_result, out, cap);
    return 1;
}
int opal_browser_test_security_navigation_allowed(const char *text) {
    wchar_t *uri = to_wide(text);
    char error[8];
    int allowed = uri && opal_win_privacy_navigation(uri, error, sizeof(error)) > 0;
    free(uri);
    return allowed;
}
