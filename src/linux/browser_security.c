// WebKitGTK privacy layer: HTTPS-only and route gating, Safari-format content
// blocking (WebKitUserContentFilterStore compiles the same JSON as WKWebView),
// measurement and tracking-cookie cleanup, proxy/Tor/verified-pool routes.
// Implements the opal_extensions_* / opal_security_* ABI of src/macos/
// browser_extensions.m and browser_security.m. WebKitGTK has no web-extension
// API, so extensions report unsupported. UI thread only, except the pool
// probe threads, which touch only their own GIO objects and the locked table.
#define _GNU_SOURCE
#include "webkitgtk.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern void *opal_browser_active_view(void);
extern int opal_browser_tab_count(void);
extern void *opal_browser_tab_view(int index);
typedef void (*opal_script_done)(char *text, const char *error, void *data);
extern void opal_wk_evaluate(void *web, const char *script, opal_script_done done, void *data);
extern char *opal_wk_value_text(void *value);

typedef struct { char kind[8], host[256], user[256], pass[256]; int port; } Profile;
typedef struct {
    int canvas, https_only, block_ads, block_trackers, clean_cookies, block_webrtc, active_profile, profile_count;
    char proxy_mode[16];
    Profile profiles[16];
    char *exceptions_json, *profiles_json;
} Policy;

static char marker;
static char *settings_json, *canvas_source, *security_source;
static Policy policy;
static int policy_parsed;
static void *jsc;
static void (*wake)(void);
static void *context, *content, *page;
static int incognito;
static unsigned generation;
static unsigned long long counters[2][4]; // reported bytes, observed ads/trackers, removed cookies
static unsigned long long settings_applications, settings_revision, applied_revision;
static void *applied_content, *handler_content, *cookie_manager;
static void *filter_store, *shields[4], *guard;
static int compiling[4], guard_compiling;
static char *import_error;
typedef struct { void *view; char *uri; } Waiting;
static Waiting waiting_privacy[32], waiting_proxy[32];
static const char *ad_domains[] = {"doubleclick.net", "googlesyndication.com", "googleadservices.com", "adnxs.com", "adsrvr.org"};
static const char *tracker_domains[] = {"google-analytics.com", "googletagmanager.com", "scorecardresearch.com", "hotjar.com", "clarity.ms"};

static void signal_ui(void) { if (wake) wake(); }
static unsigned long on(void *instance, const char *name, void *handler, void *data) {
    return wk.g_signal_connect_data(instance, name, (GCallback)handler, data ? data : &marker, NULL, 0);
}
static int has_prefix(const char *s, const char *prefix) { return s && !strncmp(s, prefix, strlen(prefix)); }
static unsigned mask(void) { return (policy.block_ads ? 1u : 0) | (policy.block_trackers ? 2u : 0); }
static int proxy_selected(void) { return policy.proxy_mode[0] && strcmp(policy.proxy_mode, "system"); }

// Growable text used to build scripts, rules and policy JSON.
typedef struct { char *data; size_t len, cap; } Text;
static void put(Text *t, const char *s, size_t n) {
    if (t->len + n + 1 > t->cap) {
        size_t cap = (t->cap ? t->cap * 2 : 256) + n;
        char *grown = realloc(t->data, cap);
        if (!grown) return;
        t->data = grown; t->cap = cap;
    }
    memcpy(t->data + t->len, s, n);
    t->len += n;
    t->data[t->len] = 0;
}
static void puts_(Text *t, const char *s) { put(t, s, strlen(s)); }
static char *replace(const char *source, const char *token, const char *with) {
    Text t = {0};
    const char *at;
    while ((at = strstr(source, token))) { put(&t, source, (size_t)(at - source)); puts_(&t, with); source = at + strlen(token); }
    puts_(&t, source);
    return t.data ? t.data : strdup("");
}

// Settings arrive as JSON from browser_privacy.zig. They are parsed with
// JavaScriptCore only once WebKitGTK is loaded, so Opal never loads the
// browser libraries before the browser (or a route probe) is used.
static void *json_get(void *object, const char *name) { return object ? wk.jsc_value_object_get_property(object, name) : NULL; }
static int json_bool(void *object, const char *name) {
    void *v = json_get(object, name);
    int r = v && (wk.jsc_value_is_boolean(v) ? wk.jsc_value_to_boolean(v) : wk.jsc_value_is_number(v) ? wk.jsc_value_to_double(v) != 0 : 0);
    if (v) wk.g_object_unref(v);
    return r;
}
static int json_int(void *object, const char *name) {
    void *v = json_get(object, name);
    int r = v && wk.jsc_value_is_number(v) ? wk.jsc_value_to_int32(v) : 0;
    if (v) wk.g_object_unref(v);
    return r;
}
static void json_string(void *object, const char *name, char *out, size_t cap) {
    void *v = json_get(object, name);
    char *s = v && wk.jsc_value_is_string(v) ? wk.jsc_value_to_string(v) : NULL;
    opal_wk_copy(s, out, cap);
    wk.g_free(s);
    if (v) wk.g_object_unref(v);
}
static char *json_text(void *object, const char *name, const char *fallback) {
    void *v = json_get(object, name);
    char *s = v && wk.jsc_value_is_array(v) ? wk.jsc_value_to_json(v, 0) : NULL;
    char *r = strdup(s ? s : fallback);
    wk.g_free(s);
    if (v) wk.g_object_unref(v);
    return r;
}
static void pool_reset(void);
static int ensure_policy(int allow_load) {
    if (policy_parsed) return 1;
    if (!settings_json || (!allow_load && !wk.jsc_context_new) || !opal_wk_load()) return 0;
    if (!jsc) jsc = wk.jsc_context_new();
    void *root = wk.jsc_value_new_from_json(jsc, settings_json);
    if (!root || !wk.jsc_value_is_object(root)) { if (root) wk.g_object_unref(root); return 0; }
    char *old_profiles = policy.profiles_json;
    free(policy.exceptions_json);
    memset(&policy, 0, sizeof policy);
    policy.canvas = json_bool(root, "canvas");
    policy.https_only = json_bool(root, "https_only");
    policy.block_ads = json_bool(root, "block_ads");
    policy.block_trackers = json_bool(root, "block_trackers");
    policy.clean_cookies = json_bool(root, "clean_tracking_cookies");
    policy.block_webrtc = json_bool(root, "block_webrtc");
    policy.active_profile = json_int(root, "active_profile");
    json_string(root, "proxy_mode", policy.proxy_mode, sizeof policy.proxy_mode);
    policy.exceptions_json = json_text(root, "canvas_exceptions", "[]");
    policy.profiles_json = json_text(root, "profiles", "[]");
    void *profiles = json_get(root, "profiles");
    if (profiles && wk.jsc_value_is_array(profiles)) {
        int n = json_int(profiles, "length");
        for (int i = 0; i < n && policy.profile_count < 16; ++i) {
            void *item = wk.jsc_value_object_get_property_at_index(profiles, (unsigned)i);
            if (item && wk.jsc_value_is_object(item)) {
                Profile *p = &policy.profiles[policy.profile_count++];
                json_string(item, "kind", p->kind, sizeof p->kind);
                json_string(item, "host", p->host, sizeof p->host);
                json_string(item, "username", p->user, sizeof p->user);
                json_string(item, "password", p->pass, sizeof p->pass);
                p->port = json_int(item, "port");
            }
            if (item) wk.g_object_unref(item);
        }
    }
    if (profiles) wk.g_object_unref(profiles);
    wk.g_object_unref(root);
    // Changed endpoints invalidate every verified lease.
    if (old_profiles && strcmp(old_profiles, policy.profiles_json)) pool_reset();
    free(old_profiles);
    policy_parsed = 1;
    return 1;
}

// ---- Verified proxy pool ----------------------------------------------------
// A pool contains only endpoints that completed a real HTTPS request through
// their proxy. No direct fallback; successful leases last six hours.
static pthread_mutex_t pool_lock = PTHREAD_MUTEX_INITIALIZER;
static Profile pool_profiles[16];
static int pool_count_total, pool_health[16], pool_selected = -1;
static double pool_expiry[16];
static unsigned pool_epoch;
static double now_s(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
static int verified_index_locked(void) {
    double now = now_s();
    if (pool_selected >= 0 && pool_selected < pool_count_total && pool_health[pool_selected] == 2 && pool_expiry[pool_selected] > now) return pool_selected;
    for (int i = 0; i < pool_count_total; ++i) if (pool_health[i] == 2 && pool_expiry[i] > now) return i;
    return -1;
}
static int verified_index(void) { pthread_mutex_lock(&pool_lock); int r = verified_index_locked(); pthread_mutex_unlock(&pool_lock); return r; }
static void pool_reset(void) {
    pthread_mutex_lock(&pool_lock);
    ++pool_epoch; pool_count_total = 0; pool_selected = -1;
    pthread_mutex_unlock(&pool_lock);
    signal_ui();
}
static void proxy_uri(const Profile *p, char *out, size_t cap) {
    const char *scheme = !strcmp(p->kind, "socks5") ? "socks5" : !strcmp(p->kind, "https") ? "https" : "http";
    int bracket = strchr(p->host, ':') && p->host[0] != '[';
    Text credentials = {0};
    if (p->user[0]) {
        // Userinfo is percent-encoded; everything else is unreserved.
        const char *parts[2] = {p->user, p->pass};
        for (int k = 0; k < 2; ++k) {
            for (const unsigned char *c = (const unsigned char *)parts[k]; *c; ++c) {
                char enc[4];
                if ((*c >= 'a' && *c <= 'z') || (*c >= 'A' && *c <= 'Z') || (*c >= '0' && *c <= '9') || strchr("-._~", *c)) { enc[0] = (char)*c; put(&credentials, enc, 1); }
                else { snprintf(enc, sizeof enc, "%%%02X", *c); put(&credentials, enc, 3); }
            }
            put(&credentials, k ? "@" : ":", 1);
        }
    }
    snprintf(out, cap, "%s://%s%s%s%s:%d", scheme, credentials.data ? credentials.data : "", bracket ? "[" : "", p->host, bracket ? "]" : "", p->port);
    free(credentials.data);
}
typedef struct { unsigned epoch; int index; Profile profile; } Probe;
static void *probe_route(void *data) {
    Probe *probe = data;
    char uri[1024];
    proxy_uri(&probe->profile, uri, sizeof uri);
    int ok = 0;
    void *client = wk.g_socket_client_new();
    void *resolver = wk.g_simple_proxy_resolver_new(uri, NULL);
    wk.g_socket_client_set_proxy_resolver(client, resolver);
    wk.g_socket_client_set_timeout(client, 8);
    wk.g_socket_client_set_tls(client, 1);
    GError *error = NULL;
    void *connection = wk.g_socket_client_connect_to_host(client, "example.com", 443, NULL, &error);
    if (connection) {
        static const char request[] = "GET / HTTP/1.1\r\nHost: example.com\r\nUser-Agent: Opal\r\nConnection: close\r\n\r\n";
        size_t written = 0;
        char reply[64] = {0};
        if (wk.g_output_stream_write_all(wk.g_io_stream_get_output_stream(connection), request, sizeof request - 1, &written, NULL, &error)) {
            long n = wk.g_input_stream_read(wk.g_io_stream_get_input_stream(connection), reply, sizeof reply - 1, NULL, &error);
            int status = n > 12 && has_prefix(reply, "HTTP/1.") ? atoi(reply + 9) : 0;
            ok = status >= 200 && status < 400;
        }
        wk.g_object_unref(connection);
    }
    if (error) wk.g_error_free(error);
    wk.g_object_unref(resolver);
    wk.g_object_unref(client);
    pthread_mutex_lock(&pool_lock);
    if (probe->epoch == pool_epoch && probe->index < pool_count_total) {
        pool_health[probe->index] = ok ? 2 : -1;
        pool_expiry[probe->index] = ok ? now_s() + 21600 : 0;
    }
    void (*notify)(void) = wake;
    pthread_mutex_unlock(&pool_lock);
    if (notify) notify();
    free(probe);
    return NULL;
}
void opal_security_pool_scan(void) {
    if (!ensure_policy(1)) return;
    pthread_mutex_lock(&pool_lock);
    unsigned epoch = ++pool_epoch;
    pool_count_total = policy.profile_count;
    pool_selected = -1;
    for (int i = 0; i < pool_count_total; ++i) { pool_profiles[i] = policy.profiles[i]; pool_health[i] = 1; pool_expiry[i] = 0; }
    pthread_mutex_unlock(&pool_lock);
    for (int i = 0; i < pool_count_total; ++i) {
        Probe *probe = malloc(sizeof *probe);
        if (!probe) continue;
        *probe = (Probe){epoch, i, pool_profiles[i]};
        pthread_t thread;
        if (pthread_create(&thread, NULL, probe_route, probe) == 0) pthread_detach(thread);
        else { free(probe); pthread_mutex_lock(&pool_lock); pool_health[i] = -1; pthread_mutex_unlock(&pool_lock); }
    }
    signal_ui();
}
int opal_security_pool_health(int index) {
    pthread_mutex_lock(&pool_lock);
    int r = index >= 0 && index < pool_count_total ? pool_health[index] : 0;
    pthread_mutex_unlock(&pool_lock);
    return r;
}
int opal_security_pool_selected(void) { return verified_index(); }
void opal_security_test_pool_lease(int index, double seconds) {
    pthread_mutex_lock(&pool_lock);
    if (index >= 0 && index < pool_count_total) { pool_health[index] = 2; pool_expiry[index] = now_s() + seconds; }
    pthread_mutex_unlock(&pool_lock);
}
int opal_security_pool_count(void) {
    pthread_mutex_lock(&pool_lock);
    int n = 0;
    double now = now_s();
    for (int i = 0; i < pool_count_total; ++i) if (pool_health[i] == 2 && pool_expiry[i] > now) ++n;
    pthread_mutex_unlock(&pool_lock);
    return n;
}
void opal_security_pool_rotate(void) {
    pthread_mutex_lock(&pool_lock);
    int current = verified_index_locked();
    double now = now_s();
    for (int i = 1; i <= pool_count_total; ++i) {
        int next = ((current > 0 ? current : 0) + i) % pool_count_total;
        if (pool_health[next] == 2 && pool_expiry[next] > now) { pool_selected = next; break; }
    }
    pthread_mutex_unlock(&pool_lock);
    signal_ui();
}
void opal_privacy_route_failed(void) {
    if (strcmp(policy.proxy_mode, "pool")) return;
    pthread_mutex_lock(&pool_lock);
    if (pool_selected >= 0) { pool_health[pool_selected] = -1; pool_expiry[pool_selected] = 0; pool_selected = -1; }
    pthread_mutex_unlock(&pool_lock);
    signal_ui();
}

// ---- Tor ----------------------------------------------------------------------
static int tor_pid, tor_state, tor_progress, tor_port, tor_requested, tor_out = -1;
static unsigned tor_epoch, tor_watch;
static char tor_message[160] = "Tor is off";
static char tor_pending[4096];
static void reap_tor(void) {
    if (!tor_pid) return;
    int status = 0;
    if (waitpid(tor_pid, &status, WNOHANG) == tor_pid) {
        tor_pid = 0;
        tor_state = -1;
        snprintf(tor_message, sizeof tor_message, "Tor stopped. Traffic stays blocked until you reconnect or change routes.");
        signal_ui();
    }
}
int opal_security_tor_status(void) { reap_tor(); return tor_state; } // 0 off, 1 starting, 2 ready, -1 failed
int opal_security_tor_pid(void) { reap_tor(); return tor_pid; }
int opal_security_tor_progress(void) { return tor_progress; }
int opal_security_tor_port(void) { reap_tor(); return tor_state == 2 && tor_pid ? tor_port : 9; }
size_t opal_security_tor_message(char *out, size_t cap) { return opal_wk_copy(tor_message, out, cap); }
int opal_security_test_tor_listener(void) {
    reap_tor();
    if (!tor_pid || tor_port <= 0) return 0;
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return 0;
    struct timeval timeout = {.tv_usec = 50000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)tor_port), .sin_addr = {htonl(INADDR_LOOPBACK)}};
    unsigned char hello[] = {5, 1, 0}, reply[2] = {0};
    int ok = connect(fd, (struct sockaddr *)&address, sizeof address) == 0 && send(fd, hello, sizeof hello, MSG_NOSIGNAL) == sizeof hello && recv(fd, reply, sizeof reply, 0) == 2 && reply[0] == 5 && reply[1] == 0;
    close(fd);
    return ok;
}
static void close_tor_output(void) {
    if (tor_watch) { wk.g_source_remove(tor_watch); tor_watch = 0; }
    if (tor_out >= 0) { close(tor_out); tor_out = -1; }
}
static gboolean tor_output(int fd, int condition, void *data) {
    (void)condition;
    if ((unsigned)(uintptr_t)data != tor_epoch) return 0;
    char chunk[1024];
    long n = read(fd, chunk, sizeof chunk - 1);
    if (n <= 0) {
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) return 1;
        tor_watch = 0;
        close(tor_out); tor_out = -1;
        reap_tor();
        return 0;
    }
    chunk[n] = 0;
    size_t used = strlen(tor_pending);
    if (used + (size_t)n >= sizeof tor_pending) { memmove(tor_pending, tor_pending + used - 256, 256); tor_pending[256] = 0; used = 256; }
    memcpy(tor_pending + used, chunk, (size_t)n + 1);
    for (const char *at = tor_pending; (at = strstr(at, "Bootstrapped ")); at += 13) {
        int value = atoi(at + 13);
        const char *digits = at + 13;
        while (*digits >= '0' && *digits <= '9') ++digits;
        if (*digits != '%') continue;
        if (value > 100) value = 100;
        if (value > tor_progress) tor_progress = value;
        if (tor_progress == 100) { tor_state = 2; snprintf(tor_message, sizeof tor_message, "Connected to Tor"); }
    }
    signal_ui();
    return 1;
}
static void stop_tor(int wait) {
    ++tor_epoch;
    close_tor_output();
    int pid = tor_pid;
    tor_pid = 0; tor_state = 0; tor_progress = 0; tor_port = 0;
    snprintf(tor_message, sizeof tor_message, "Tor is off");
    if (pid <= 0) return;
    kill(pid, SIGTERM);
    // Reap without blocking the UI for more than two seconds; then force it.
    for (int i = 0; i < (wait ? 200 : 20); ++i) { if (waitpid(pid, NULL, WNOHANG) == pid) return; usleep(10000); }
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
}
void opal_security_tor_retry(void) { stop_tor(0); tor_requested = 0; signal_ui(); }
static const char *find_tor(void) {
    static char found[1024];
    const char *fixed[] = {"/usr/bin/tor", "/usr/local/bin/tor", "/usr/sbin/tor", "/snap/bin/tor", "/app/bin/tor"};
    for (size_t i = 0; i < sizeof fixed / sizeof *fixed; ++i) if (access(fixed[i], X_OK) == 0) return fixed[i];
    const char *path = getenv("PATH");
    while (path && *path) {
        const char *end = strchr(path, ':');
        size_t len = end ? (size_t)(end - path) : strlen(path);
        if (len && len + 5 < sizeof found) {
            memcpy(found, path, len);
            memcpy(found + len, "/tor", 5);
            if (access(found, X_OK) == 0) return found;
        }
        path = end ? end + 1 : NULL;
    }
    return NULL;
}
static int make_directory(const char *directory) {
    char path[2048];
    if (opal_wk_copy(directory, path, sizeof path) == sizeof path - 1) return 0;
    for (char *p = path + 1; *p; ++p) if (*p == '/') { *p = 0; mkdir(path, 0700); *p = '/'; }
    return (mkdir(path, 0700) == 0 || errno == EEXIST) && chmod(path, 0700) == 0;
}
static void start_tor(const char *directory) {
    tor_requested = 1;
    tor_state = -1;
    snprintf(tor_message, sizeof tor_message, "Install Tor to enable this route (for example: sudo apt install tor).");
    const char *executable = find_tor();
    if (!executable || !opal_wk_load()) { signal_ui(); return; }
    if (!make_directory(directory)) { snprintf(tor_message, sizeof tor_message, "Cannot create Tor data directory."); signal_ui(); return; }
    char config[2200];
    snprintf(config, sizeof config, "%s/browser.torrc", directory);
    int cfd = open(config, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (cfd < 0 || write(cfd, "# Managed browser route\n", 24) != 24) { if (cfd >= 0) close(cfd); snprintf(tor_message, sizeof tor_message, "Cannot write Tor configuration."); signal_ui(); return; }
    close(cfd);
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = 0, .sin_addr = {htonl(INADDR_LOOPBACK)}};
    socklen_t length = sizeof address;
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof address) || getsockname(fd, (struct sockaddr *)&address, &length)) {
        if (fd >= 0) close(fd);
        snprintf(tor_message, sizeof tor_message, "Cannot reserve a local Tor port.");
        signal_ui();
        return;
    }
    tor_port = ntohs(address.sin_port);
    close(fd);
    char socks[64];
    snprintf(socks, sizeof socks, "127.0.0.1:%d", tor_port);
    char *argv[] = {(char *)executable, "--defaults-torrc", config, "-f", config, "--RunAsDaemon", "0", "--ClientOnly", "1", "--ControlPort", "0", "--SocksPort", socks, "--DataDirectory", (char *)directory, "--AvoidDiskWrites", "1", "--Log", "notice stdout", NULL};
    GError *error = NULL;
    int pid = 0, out = -1;
    // G_SPAWN_DO_NOT_REAP_CHILD (2) | G_SPAWN_STDERR_TO_DEV_NULL (8): Opal
    // reaps the daemon itself, so GLib installs no SIGCHLD handler.
    if (!wk.g_spawn_async_with_pipes(NULL, argv, NULL, 2 | 8, NULL, NULL, &pid, NULL, &out, NULL, &error)) {
        if (error) wk.g_error_free(error);
        snprintf(tor_message, sizeof tor_message, "Tor could not start. Check its installation and retry.");
        signal_ui();
        return;
    }
    fcntl(out, F_SETFL, fcntl(out, F_GETFL) | O_NONBLOCK);
    fcntl(out, F_SETFD, FD_CLOEXEC);
    tor_pid = pid;
    tor_out = out;
    tor_pending[0] = 0;
    tor_state = 1;
    tor_progress = 0;
    snprintf(tor_message, sizeof tor_message, "Connecting to Tor...");
    tor_watch = wk.g_unix_fd_add(out, 1 /* G_IO_IN */ | 8 /* G_IO_ERR */ | 16 /* G_IO_HUP */, tor_output, (void *)(uintptr_t)++tor_epoch);
    signal_ui();
}
void opal_security_tick(const char *directory, int use_tor) {
    reap_tor();
    if (use_tor && !tor_requested) start_tor(directory);
    else if (!use_tor && tor_requested) { stop_tor(0); tor_requested = 0; signal_ui(); }
    if (policy_parsed && !strcmp(policy.proxy_mode, "pool")) {
        pthread_mutex_lock(&pool_lock);
        int stale = pool_selected >= 0 && verified_index_locked() != pool_selected;
        if (stale) pool_selected = -1;
        pthread_mutex_unlock(&pool_lock);
        if (stale) signal_ui();
    }
}
static int route_ready(void) {
    if (!strcmp(policy.proxy_mode, "tor")) { reap_tor(); return tor_state == 2 && tor_pid; }
    if (!strcmp(policy.proxy_mode, "pool")) return verified_index() >= 0;
    return 1;
}
void opal_security_shutdown(void) {
    wake = NULL;
    opal_wk_set_waker(1, NULL);
    stop_tor(1);
    tor_requested = 0;
    pool_reset();
}

// ---- Content rules, scripts and measurements ------------------------------------
static void apply_filters(void) {
    if (!content) return;
    wk.webkit_user_content_manager_remove_all_filters(content);
    if (shields[mask()]) wk.webkit_user_content_manager_add_filter(content, shields[mask()]);
    if (proxy_selected() && guard) wk.webkit_user_content_manager_add_filter(content, guard);
}
static void *store(void) {
    if (!filter_store) {
        char path[2048];
        snprintf(path, sizeof path, "%s/opal/webkit-content-filters", wk.g_get_user_cache_dir());
        filter_store = wk.webkit_user_content_filter_store_new(path);
    }
    return filter_store;
}
static void load_waiting(Waiting *list) {
    for (int i = 0; i < 32; ++i) if (list[i].view) {
        void *web = list[i].view;
        char *uri = list[i].uri;
        list[i] = (Waiting){0};
        for (int t = 0; t < opal_browser_tab_count(); ++t) if (opal_browser_tab_view(t) == web) wk.webkit_web_view_load_uri(web, uri);
        free(uri);
    }
}
static void wait_on(Waiting *list, void *web, const char *uri) {
    if (!web || !uri) return;
    int slot = -1;
    for (int i = 0; i < 32; ++i) if (list[i].view == web || (slot < 0 && !list[i].view)) { slot = i; if (list[i].view == web) break; }
    if (slot < 0) return;
    free(list[slot].uri);
    list[slot] = (Waiting){web, strdup(uri)};
}
static void shield_saved(void *source, void *result, void *data) {
    unsigned selected = (unsigned)(uintptr_t)data;
    GError *error = NULL;
    void *filter = wk.webkit_user_content_filter_store_save_finish(source, result, &error);
    if (error) wk.g_error_free(error);
    compiling[selected] = 0;
    if (!filter) return;
    if (shields[selected]) wk.webkit_user_content_filter_unref(shields[selected]);
    shields[selected] = filter;
    if (selected == mask()) apply_filters();
    signal_ui();
}
static void prepare_shield(unsigned selected) {
    if (!selected || shields[selected] || compiling[selected] || !store()) return;
    compiling[selected] = 1;
    Text rules = {0};
    puts_(&rules, "[");
    int first = 1;
    for (int list = 0; list < 2; ++list) {
        if (!(selected & (1u << list))) continue;
        const char **domains = list ? tracker_domains : ad_domains;
        for (size_t i = 0; i < 5; ++i) {
            char rule[256];
            Text escaped = {0};
            for (const char *c = domains[i]; *c; ++c) { if (*c == '.') puts_(&escaped, "\\\\."); else put(&escaped, c, 1); }
            snprintf(rule, sizeof rule, "%s{\"trigger\":{\"url-filter\":\"^https?://([^/]+\\\\.)?%s[:/]\"},\"action\":{\"type\":\"block\"}}", first ? "" : ",", escaped.data);
            free(escaped.data);
            puts_(&rules, rule);
            first = 0;
        }
    }
    puts_(&rules, "]");
    char identifier[64];
    snprintf(identifier, sizeof identifier, "opal-browser-shield-v1-%u", selected);
    void *bytes = wk.g_bytes_new(rules.data, rules.len);
    wk.webkit_user_content_filter_store_save(store(), identifier, bytes, NULL, shield_saved, (void *)(uintptr_t)selected);
    wk.g_bytes_unref(bytes);
    free(rules.data);
}
static void guard_saved(void *source, void *result, void *data) {
    (void)data;
    GError *error = NULL;
    void *filter = wk.webkit_user_content_filter_store_save_finish(source, result, &error);
    guard_compiling = 0;
    if (!filter) {
        free(import_error);
        import_error = strdup("Could not prepare proxy protection. Select System proxy and try again.");
        if (error) { fprintf(stderr, "opal: proxy guard rules: %s\n", error->message); wk.g_error_free(error); }
        signal_ui();
        return;
    }
    guard = filter;
    apply_filters();
    load_waiting(waiting_proxy);
}
static void prepare_guard(void) {
    if (guard || guard_compiling || !store()) return;
    guard_compiling = 1;
    // WebKit content-blocker regexes do not support disjunction. Each
    // local-address pattern therefore has its own independently compiled rule.
    const char *patterns[] = {"localhost", "[^/]+\\\\.localhost", "[^/]+\\\\.local", "127\\\\.[0-9.]+", "0\\\\.0\\\\.0\\\\.0", "10\\\\.[0-9.]+", "192\\\\.168\\\\.[0-9.]+", "172\\\\.1[6-9]\\\\.[0-9.]+", "172\\\\.2[0-9]\\\\.[0-9.]+", "172\\\\.3[01]\\\\.[0-9.]+", "169\\\\.254\\\\.[0-9.]+", "\\\\[[0-9a-f:.]+\\\\]"};
    Text rules = {0};
    puts_(&rules, "[");
    for (size_t i = 0; i < sizeof patterns / sizeof *patterns; ++i) {
        char rule[256];
        snprintf(rule, sizeof rule, "%s{\"trigger\":{\"url-filter\":\"^https?://([^/@]*@)?%s\\\\.?[:/]\"},\"action\":{\"type\":\"block\"}}", i ? "," : "", patterns[i]);
        puts_(&rules, rule);
    }
    puts_(&rules, "]");
    void *bytes = wk.g_bytes_new(rules.data, rules.len);
    wk.webkit_user_content_filter_store_save(store(), "opal-browser-proxy-local-guard-v2", bytes, NULL, guard_saved, NULL);
    wk.g_bytes_unref(bytes);
    free(rules.data);
}
static int tracking_cookie(const char *name) {
    static const char *names[] = {"_ga", "_gid", "_gat", "_fbp", "_fbc", "_gcl_au", "__utma", "__utmb", "__utmc", "__utmt", "__utmz"};
    for (size_t i = 0; i < sizeof names / sizeof *names; ++i) if (!strcmp(name, names[i])) return 1;
    return has_prefix(name, "_ga_") || has_prefix(name, "_gat_");
}
static char *deleting[64];
typedef struct { unsigned generation; int private_index; char *key; } CookieDelete;
static void cookie_deleted(void *source, void *result, void *data) {
    CookieDelete *d = data;
    GError *error = NULL;
    gboolean ok = wk.webkit_cookie_manager_delete_cookie_finish(source, result, &error);
    if (error) wk.g_error_free(error);
    for (int i = 0; i < 64; ++i) if (deleting[i] && !strcmp(deleting[i], d->key)) { free(deleting[i]); deleting[i] = NULL; }
    if (ok) ++counters[d->private_index][3];
    free(d->key);
    free(d);
    signal_ui();
}
static void cookies_listed(void *source, void *result, void *data) {
    unsigned token = (unsigned)(uintptr_t)data;
    GError *error = NULL;
    GList *cookies = wk.webkit_cookie_manager_get_cookies_finish(source, result, &error);
    if (error) wk.g_error_free(error);
    for (GList *item = cookies; item; item = item->next) {
        void *cookie = item->data;
        const char *name = wk.soup_cookie_get_name(cookie);
        if (token == generation && policy.clean_cookies && name && tracking_cookie(name)) {
            char key[768];
            snprintf(key, sizeof key, "%s\n%s\n%s", wk.soup_cookie_get_domain(cookie), wk.soup_cookie_get_path(cookie), name);
            int busy = 0, slot = -1;
            for (int i = 0; i < 64; ++i) { if (deleting[i] && !strcmp(deleting[i], key)) busy = 1; if (!deleting[i] && slot < 0) slot = i; }
            if (!busy && slot >= 0) {
                CookieDelete *d = malloc(sizeof *d);
                if (d) {
                    deleting[slot] = strdup(key);
                    *d = (CookieDelete){generation, incognito, strdup(key)};
                    wk.webkit_cookie_manager_delete_cookie(source, cookie, NULL, cookie_deleted, d);
                }
            }
        }
        wk.soup_cookie_free(cookie);
    }
    wk.g_list_free(cookies);
}
// WebKitGTK lists cookies per URI, so each open web page's jar is swept.
static void sweep_cookies(void) {
    if (!policy.clean_cookies || !cookie_manager) return;
    for (int i = 0; i < opal_browser_tab_count(); ++i) {
        const char *uri = wk.webkit_web_view_get_uri(opal_browser_tab_view(i));
        if (has_prefix(uri, "http://") || has_prefix(uri, "https://")) wk.webkit_cookie_manager_get_cookies(cookie_manager, uri, NULL, cookies_listed, (void *)(uintptr_t)generation);
    }
}
static void on_cookies_changed(void *manager, void *data) { (void)manager; (void)data; sweep_cookies(); }
static void on_measurement(void *manager, void *js_result, void *data) {
    (void)manager; (void)data;
    void *value = wk.webkit_javascript_result_get_js_value(js_result);
    if (!value || !wk.jsc_value_is_object(value)) return;
    const char *keys[] = {"bytes", "ads", "trackers"};
    int rules_ready = mask() == 0 || shields[mask()] != NULL;
    for (int i = 0; i < 3; ++i) {
        void *n = wk.jsc_value_object_get_property(value, keys[i]);
        double d = n && wk.jsc_value_is_number(n) ? wk.jsc_value_to_double(n) : -1;
        if (n) wk.g_object_unref(n);
        if (d < 0 || d > 1099511627776.) continue;
        if (i && !rules_ready) continue;
        counters[incognito != 0][i] += (unsigned long long)d;
    }
    // Each page measurement also sweeps that page's cookie jar, which covers
    // cookies written by document.cookie.
    sweep_cookies();
    signal_ui();
}
int opal_security_rules_ready(void) { return mask() == 0 || shields[mask()] != NULL; }
void opal_security_stats(int private, unsigned long long *bytes, unsigned long long *ads, unsigned long long *trackers, unsigned long long *cookies) {
    unsigned long long *s = counters[private != 0];
    *bytes = s[0]; *ads = s[1]; *trackers = s[2]; *cookies = s[3];
}
void opal_security_reset_stats(int private) { memset(counters[private != 0], 0, sizeof counters[0]); signal_ui(); }

static void apply_proxy(void) {
    if (!context || !policy_parsed) return;
    void *settings = NULL;
    int mode = 0; // WEBKIT_NETWORK_PROXY_MODE_DEFAULT
    if (proxy_selected()) {
        Profile profile = {0}, closed = {.kind = "socks5", .host = "127.0.0.1", .port = 9};
        int have = 0;
        if (!strcmp(policy.proxy_mode, "tor")) { profile = (Profile){.kind = "socks5", .host = "127.0.0.1", .port = opal_security_tor_port()}; have = 1; }
        else if (!strcmp(policy.proxy_mode, "pool")) {
            pthread_mutex_lock(&pool_lock);
            pool_selected = verified_index_locked();
            if (pool_selected >= 0) { profile = pool_profiles[pool_selected]; have = 1; }
            pthread_mutex_unlock(&pool_lock);
        } else if (policy.active_profile >= 0 && policy.active_profile < policy.profile_count) { profile = policy.profiles[policy.active_profile]; have = 1; }
        // An unready Tor route or empty/expired pool points at a closed local
        // port with no ignore list, never at the system route.
        char uri[1024];
        proxy_uri(have ? &profile : &closed, uri, sizeof uri);
        static const char *const no_ignores[] = {NULL};
        settings = wk.webkit_network_proxy_settings_new(uri, no_ignores);
        mode = 2; // WEBKIT_NETWORK_PROXY_MODE_CUSTOM
    }
    if (wk.webkit_website_data_manager_set_network_proxy_settings) wk.webkit_website_data_manager_set_network_proxy_settings(wk.webkit_web_context_get_website_data_manager(context), mode, settings);
    else if (wk.webkit_web_context_set_network_proxy_settings) wk.webkit_web_context_set_network_proxy_settings(context, mode, settings);
    if (settings) wk.webkit_network_proxy_settings_free(settings);
}
static void add_script(const char *source, const char *world) {
    void *script = world ? wk.webkit_user_script_new_for_world(source, 0 /* all frames */, 0 /* document start */, world, NULL, NULL) : wk.webkit_user_script_new(source, 0, 0, NULL, NULL);
    wk.webkit_user_content_manager_add_script(content, script);
    wk.webkit_user_script_unref(script);
}
static void apply_settings(int network) {
    if (!content || !ensure_policy(1)) return;
    if (network) apply_proxy();
    if (applied_content == content && applied_revision == settings_revision) return;
    applied_content = content;
    applied_revision = settings_revision;
    ++settings_applications;
    prepare_shield(mask());
    if (proxy_selected()) prepare_guard();
    apply_filters();
    wk.webkit_user_content_manager_remove_all_scripts(content);
    if (policy.canvas && canvas_source) {
        char *script = replace(canvas_source, "__OPAL_EXCEPTIONS__", policy.exceptions_json ? policy.exceptions_json : "[]");
        add_script(script, NULL);
        free(script);
    }
    if (security_source) {
        if (handler_content != content) {
            // The measurement bridge exists only in Opal's isolated world.
            wk.webkit_user_content_manager_register_script_message_handler_in_world(content, "opalPrivacy", "opal");
            on(content, "script-message-received::opalPrivacy", on_measurement, NULL);
            handler_content = content;
        }
        // Only the public protection switches/domains enter the page's world.
        Text json = {0};
        puts_(&json, policy.block_ads ? "{\"block_ads\":true" : "{\"block_ads\":false");
        puts_(&json, policy.block_trackers ? ",\"block_trackers\":true,\"ad_domains\":[" : ",\"block_trackers\":false,\"ad_domains\":[");
        for (int list = 0; list < 2; ++list) {
            for (size_t i = 0; i < 5; ++i) { if (i) puts_(&json, ","); puts_(&json, "\""); puts_(&json, list ? tracker_domains[i] : ad_domains[i]); puts_(&json, "\""); }
            puts_(&json, list ? "]}" : "],\"tracker_domains\":[");
        }
        char *script = replace(security_source, "__OPAL_POLICY__", json.data);
        add_script(script, "opal");
        free(script);
        free(json.data);
    }
    if (policy.block_webrtc || !strcmp(policy.proxy_mode, "tor")) add_script("for(const k of ['RTCPeerConnection','webkitRTCPeerConnection']){try{Object.defineProperty(window,k,{value:undefined,writable:false,configurable:false})}catch(e){}}", NULL);
    sweep_cookies();
}

// ---- Shared ABI with browser_extensions.m ---------------------------------------
unsigned long long opal_extensions_test_settings_applications(void) { return settings_applications; }
int opal_extensions_supported(void) { return 0; } // WebKitGTK has no web-extension API
unsigned opal_extensions_generation(void) { return generation; }
int opal_extensions_ready(void) { return page != NULL; }
int opal_browser_proxy_supported(void) {
    return opal_wk_load() && (wk.webkit_website_data_manager_set_network_proxy_settings || wk.webkit_web_context_set_network_proxy_settings);
}
void opal_extensions_security_configure(const char *script) {
    if (security_source && script && !strcmp(security_source, script)) return;
    free(security_source);
    security_source = script ? strdup(script) : NULL;
    ++settings_revision;
}
void opal_extensions_configure(const char *json, const char *script, int reload) {
    if (!json) return;
    free(settings_json);
    settings_json = strdup(json);
    free(canvas_source);
    canvas_source = script && *script ? strdup(script) : NULL;
    policy_parsed = 0;
    ++settings_revision;
    if (!page && !context) return; // parsed lazily once the browser or a probe needs it
    if (!ensure_policy(1)) return;
    if (proxy_selected()) prepare_guard();
    if (page && proxy_selected() && !guard) {
        const char *uri = wk.webkit_web_view_get_uri(page);
        if (has_prefix(uri, "http")) wait_on(waiting_proxy, page, uri);
        wk.webkit_web_view_stop_loading(page);
        wk.webkit_web_view_load_html(page, "<title>Preparing proxy protection</title>", NULL);
    }
    apply_settings(1);
    if (reload && page && wk.webkit_web_view_get_uri(page)) { wk.webkit_web_view_stop_loading(page); wk.webkit_web_view_reload(page); }
    if (route_ready()) load_waiting(waiting_privacy);
}
void opal_privacy_prepare(void *web_context, void *manager, int is_private, void (*notify)(void)) {
    ++generation;
    incognito = is_private != 0;
    wake = notify;
    opal_wk_set_waker(1, notify);
    context = web_context;
    content = manager;
    cookie_manager = wk.webkit_website_data_manager_get_cookie_manager(wk.webkit_web_context_get_website_data_manager(context));
    on(cookie_manager, "changed", on_cookies_changed, NULL);
    if (ensure_policy(1)) apply_proxy();
}
void opal_privacy_bind(void *web) { page = web; apply_settings(0); }
void opal_privacy_forget(void *web) {
    Waiting *lists[2] = {waiting_privacy, waiting_proxy};
    for (int l = 0; l < 2; ++l) for (int i = 0; i < 32; ++i) if (lists[l][i].view == web) { free(lists[l][i].uri); lists[l][i] = (Waiting){0}; }
    if (page == web) page = NULL;
}
void opal_privacy_close(void) {
    ++generation;
    if (cookie_manager) wk.g_signal_handlers_disconnect_matched(cookie_manager, 16, 0, 0, NULL, NULL, &marker);
    if (content) wk.g_signal_handlers_disconnect_matched(content, 16, 0, 0, NULL, NULL, &marker);
    Waiting *lists[2] = {waiting_privacy, waiting_proxy};
    for (int l = 0; l < 2; ++l) for (int i = 0; i < 32; ++i) { free(lists[l][i].uri); lists[l][i] = (Waiting){0}; }
    page = context = content = cookie_manager = applied_content = handler_content = NULL;
}
static int loopback_uri(const char *uri) {
    // Literal loopback only: never resolve a public hostname or exempt LANs.
    const char *host = strstr(uri, "://");
    if (!host) return 0;
    host += 3;
    const char *end = host + strcspn(host, "/?#");
    if (memchr(host, '@', (size_t)(end - host))) return 0;
    char name[256];
    size_t n = (size_t)(end - host);
    if (n >= sizeof name) return 0;
    memcpy(name, host, n);
    name[n] = 0;
    if (name[0] == '[') { char *close = strchr(name, ']'); if (!close) return 0; *close = 0; return !strcmp(name + 1, "::1"); }
    char *colon = strrchr(name, ':');
    if (colon) *colon = 0;
    while (*name && name[strlen(name) - 1] == '.') name[strlen(name) - 1] = 0;
    for (char *c = name; *c; ++c) if (*c >= 'A' && *c <= 'Z') *c = (char)(*c + 32);
    if (!strcmp(name, "localhost")) return 1;
    struct in_addr address;
    return inet_pton(AF_INET, name, &address) == 1 && (ntohl(address.s_addr) >> 24) == 127;
}
static int security_allowed(const char *uri) {
    if (policy.https_only && has_prefix(uri, "http://") && !loopback_uri(uri)) return 0;
    return route_ready();
}
int opal_browser_test_security_navigation_allowed(const char *text) { return text && ensure_policy(1) && security_allowed(text); }
static int local_target(const char *uri) {
    const char *host = strstr(uri, "://");
    if (!host) return 0;
    host += 3;
    const char *end = host + strcspn(host, "/?#");
    const char *at = memchr(host, '@', (size_t)(end - host));
    if (at) host = at + 1;
    char name[256];
    size_t n = (size_t)(end - host);
    if (n >= sizeof name) return 1;
    memcpy(name, host, n);
    name[n] = 0;
    if (name[0] == '[') return 1; // literal IPv6
    char *colon = strrchr(name, ':');
    if (colon) *colon = 0;
    while (*name && name[strlen(name) - 1] == '.') name[strlen(name) - 1] = 0;
    for (char *c = name; *c; ++c) if (*c >= 'A' && *c <= 'Z') *c = (char)(*c + 32);
    size_t len = strlen(name);
    if (!strcmp(name, "localhost") || (len > 10 && !strcmp(name + len - 10, ".localhost")) || (len > 6 && !strcmp(name + len - 6, ".local"))) return 1;
    unsigned a, b, c, d;
    char tail;
    if (sscanf(name, "%u.%u.%u.%u%c", &a, &b, &c, &d, &tail) != 4) return 0;
    return a == 127 || a == 10 || (a == 0 && b == 0 && c == 0 && d == 0) || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31) || (a == 169 && b == 254);
}
// 1 allow; 0 cancel quietly and retry when ready; -1 local page under a proxy;
// -2 blocked by HTTPS-only or an unready privacy route.
int opal_privacy_navigation_allowed(void *web, const char *uri, int replayable) {
    if (!ensure_policy(1)) return 1;
    if (!security_allowed(uri)) {
        // Only a plain GET is replayed once the route is ready.
        if (!route_ready() && replayable) wait_on(waiting_privacy, web, uri);
        return -2;
    }
    if (!proxy_selected()) return 1;
    if (local_target(uri)) return -1;
    if (!guard) { wait_on(waiting_proxy, web, uri); prepare_guard(); return 0; }
    return 1;
}
int opal_browser_proxy_guard_ready(void) { return guard != NULL; }

// Extension management: not available with WebKitGTK; the UI explains why.
void opal_extension_load(int slot, const char *path) { (void)slot; (void)path; }
void opal_extension_unload(int slot) { (void)slot; }
int opal_extension_status(int slot, char *name, size_t name_cap, char *message, size_t cap) {
    (void)slot;
    opal_wk_copy("", name, name_cap);
    opal_wk_copy("Extensions are not available with WebKitGTK.", message, cap);
    return 0;
}
void opal_extension_action(int slot, int options) { (void)slot; (void)options; }
void opal_extension_action_at(int slot, double x, double y, double w, double h) { (void)slot; (void)x; (void)y; (void)w; (void)h; }
unsigned long long opal_extension_icon_revision(void) { return 1; }
size_t opal_extension_icon_copy(int slot, unsigned char *out, size_t cap) { (void)slot; (void)out; (void)cap; return 0; }
void opal_extension_pick(void) {}
size_t opal_extension_take_import(char *path, size_t cap, char *name, size_t name_cap) { (void)path; (void)cap; (void)name; (void)name_cap; return 0; }
size_t opal_extension_take_error(char *out, size_t cap) {
    size_t n = import_error ? opal_wk_copy(import_error, out, cap) : 0;
    free(import_error);
    import_error = NULL;
    return n;
}
void opal_extension_test_hide_popup(int hide) { (void)hide; }
int opal_extension_test_popup_size(double *width, double *height) { (void)width; (void)height; return 0; }
int opal_extensions_test_tab_count(void) { return opal_browser_tab_count(); }

// Test-only DOM probes use the production page and never enable a remote bridge.
static char *probe_result;
static unsigned probe_serial;
static void probe_done(char *text, const char *error, void *data) {
    if ((unsigned)(uintptr_t)data != probe_serial) return;
    free(probe_result);
    if (error) {
        size_t n = strlen(error) + 8;
        probe_result = malloc(n);
        if (probe_result) snprintf(probe_result, n, "ERROR: %s", error);
    } else probe_result = strdup(text ? text : "");
}
void opal_extensions_test_eval(const char *js) {
    free(probe_result);
    probe_result = NULL;
    void *web = opal_browser_active_view();
    if (web && js) opal_wk_evaluate(web, js, probe_done, (void *)(uintptr_t)++probe_serial);
}
int opal_extensions_test_result(char *out, size_t cap) {
    if (!probe_result) return 0;
    opal_wk_copy(probe_result, out, cap);
    return 1;
}
