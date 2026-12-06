// Run-time WebKitGTK loader and the GLib pump shared by the Linux browser layers.
// GLib work is dispatched only on the UI thread; a watcher thread merely polls
// GLib's descriptors and wakes Opal so the next frame dispatches them.
#define _GNU_SOURCE
#include "webkitgtk.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

struct opal_wk wk;
static int load_state; // 0 untried, 1 ready, -1 failed
static int gtk_state;
static char reason[256];
static void *library;

size_t opal_wk_copy(const char *text, char *out, size_t cap) {
    if (!out || !cap) return 0;
    if (!text) text = "";
    size_t n = strlen(text);
    if (n > cap - 1) {
        n = cap - 1;
        while (n && ((unsigned char)text[n] & 0xc0) == 0x80) --n;
    }
    if (n) memcpy(out, text, n);
    out[n] = 0;
    return n;
}

const char *opal_wk_unavailable_reason(void) { return reason; }

int opal_wk_load(void) {
    if (load_state) return load_state > 0;
    load_state = -1;
    // 4.1 (libsoup 3) first; 4.0 is the same GTK3 API on older distributions.
    const char *names[] = {"libwebkit2gtk-4.1.so.0", "libwebkit2gtk-4.0.so.37"};
    for (size_t i = 0; i < sizeof names / sizeof *names && !library; ++i) library = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
    if (!library) {
        snprintf(reason, sizeof reason, "Install WebKitGTK (libwebkit2gtk-4.1) to use the built-in browser.");
        fprintf(stderr, "opal: browser unavailable: %s\n", dlerror());
        return 0;
    }
    void *xext = NULL;
#define OPAL_WK_RESOLVE(ret, name, args, required) \
    wk.name = (ret(*) args)dlsym(library, #name); \
    if (!wk.name && !strncmp(#name, "XShape", 6)) { if (!xext) xext = dlopen("libXext.so.6", RTLD_NOW | RTLD_LOCAL); if (xext) wk.name = (ret(*) args)dlsym(xext, #name); } \
    if (!wk.name && (required)) { snprintf(reason, sizeof reason, "This WebKitGTK is missing %s. Update WebKitGTK to use the built-in browser.", #name); fprintf(stderr, "opal: browser unavailable: %s\n", reason); return 0; }
    OPAL_WK_SYMBOLS(OPAL_WK_RESOLVE)
#undef OPAL_WK_RESOLVE
    if (!wk.webkit_web_view_evaluate_javascript && !wk.webkit_web_view_run_javascript) {
        snprintf(reason, sizeof reason, "This WebKitGTK cannot run page scripts. Update WebKitGTK to use the built-in browser.");
        return 0;
    }
    load_state = 1;
    reason[0] = 0;
    return 1;
}

int opal_wk_gtk_ready(void) {
    if (gtk_state) return gtk_state > 0;
    if (!opal_wk_load()) return 0;
    gtk_state = -1;
    // The page window is reparented into SDL's X11 window, so GTK must use
    // the same X server even in a Wayland session (XWayland).
    wk.gdk_set_allowed_backends("x11");
    // libmpv requires the C numeric locale; GTK must not call setlocale.
    wk.gtk_disable_setlocale();
    if (!wk.gtk_init_check(NULL, NULL)) {
        snprintf(reason, sizeof reason, "The built-in browser needs an X11 display (DISPLAY) for WebKitGTK.");
        return 0;
    }
    gtk_state = 1;
    return 1;
}

static pthread_mutex_t watch_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t watch_cond = PTHREAD_COND_INITIALIZER;
static GPollFD watch_fds[64];
static int watch_count, watch_timeout, watch_serial, watch_started, watch_armed;
static int watch_pipe[2] = {-1, -1};
static void (*wakers[2])(void);

void opal_wk_set_waker(int slot, void (*wake)(void)) {
    pthread_mutex_lock(&watch_lock);
    if (slot >= 0 && slot < 2) wakers[slot] = wake;
    pthread_mutex_unlock(&watch_lock);
}

static long long now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void *watch(void *unused) {
    (void)unused;
    struct pollfd fds[65];
    long long last_wake = 0;
    for (;;) {
        pthread_mutex_lock(&watch_lock);
        while (!watch_armed) pthread_cond_wait(&watch_cond, &watch_lock);
        int serial = watch_serial, n = watch_count, timeout = watch_timeout;
        for (int i = 0; i < n; ++i) fds[i] = (struct pollfd){.fd = watch_fds[i].fd, .events = (short)watch_fds[i].events};
        pthread_mutex_unlock(&watch_lock);
        fds[n] = (struct pollfd){.fd = watch_pipe[0], .events = POLLIN};
        int ready = poll(fds, (nfds_t)n + 1, timeout);
        int rearmed = ready > 0 && (fds[n].revents & POLLIN);
        if (rearmed) {
            char drain[64];
            while (read(watch_pipe[0], drain, sizeof drain) > 0) {}
        }
        pthread_mutex_lock(&watch_lock);
        int newer = watch_serial != serial;
        pthread_mutex_unlock(&watch_lock);
        // A newer descriptor set, or only the re-arm byte: poll again.
        if (newer || ready < 0 || (ready > 0 && ready == rearmed)) continue;
        // GLib has due work: one Opal frame dispatches it. Cap the rate so an
        // animating page cannot spin the UI faster than about 120 Hz.
        long long delay = 8 - (now_ms() - last_wake);
        if (delay > 0) usleep((useconds_t)delay * 1000);
        last_wake = now_ms();
        pthread_mutex_lock(&watch_lock);
        void (*a)(void) = wakers[0], (*b)(void) = wakers[1];
        if (watch_serial == serial) watch_armed = 0;
        pthread_mutex_unlock(&watch_lock);
        if (a) a();
        if (b && b != a) b();
    }
    return NULL;
}

void opal_wk_pump(void) {
    if (load_state <= 0) return;
    void *context = wk.g_main_context_default();
    for (int i = 0; i < 256 && wk.g_main_context_iteration(context, 0); ++i) {}
    if (!wk.g_main_context_acquire(context)) return;
    int priority = 0, timeout = -1;
    GPollFD fds[64];
    wk.g_main_context_prepare(context, &priority);
    int n = wk.g_main_context_query(context, priority, &timeout, fds, 64);
    wk.g_main_context_release(context);
    if (n > 64) n = 64;
    pthread_mutex_lock(&watch_lock);
    if (!watch_started) {
        pthread_t thread;
        if (pipe2(watch_pipe, O_NONBLOCK | O_CLOEXEC) == 0 && pthread_create(&thread, NULL, watch, NULL) == 0) {
            pthread_detach(thread);
            watch_started = 1;
        }
    }
    memcpy(watch_fds, fds, sizeof(GPollFD) * (size_t)n);
    watch_count = n;
    watch_timeout = timeout;
    ++watch_serial;
    watch_armed = 1;
    pthread_cond_signal(&watch_cond);
    pthread_mutex_unlock(&watch_lock);
    if (watch_started) { char byte = 1; (void)!write(watch_pipe[1], &byte, 1); }
}
