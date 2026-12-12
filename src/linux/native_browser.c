// WebKitGTK renders and receives input in an X11 child of the SDL window.
// The GTK popup window is reparented into SDL's X11 window; XShape cuts the
// sidebar cover and Opal popups out of it. No frame stream, no screenshots.
// C ABI and change-flag bits match src/macos/native_browser.m exactly.
#define _GNU_SOURCE
#include "webkitgtk.h"
#include <SDL2/SDL.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// Layout of SDL_SysWMinfo for the X11 subsystem. SDL_syswm.h is not included
// so the build does not depend on X11 development headers.
typedef struct {
    SDL_version version;
    int subsystem;
    union {
        struct { void *display; unsigned long window; } x11;
        Uint8 dummy[64];
    } info;
} OpalSysWMinfo;
extern SDL_bool SDL_GetWindowWMInfo(SDL_Window *window, OpalSysWMinfo *info);
enum { OPAL_SYSWM_X11 = 2 };

// Privacy layer (src/linux/browser_security.c).
extern void opal_privacy_prepare(void *context, void *content, int incognito, void (*wake)(void));
extern void opal_privacy_bind(void *view);
extern void opal_privacy_forget(void *view);
extern void opal_privacy_close(void);
extern int opal_privacy_navigation_allowed(void *view, const char *uri, int replayable);
extern void opal_privacy_route_failed(void);

#define MAX_TABS 32
typedef struct {
    unsigned id;
    void *view, *find;
    int theme_set, theme_dark;
    unsigned theme_rgb;
} Tab;

static void (*wake_ui)(void);
static unsigned changes;
static int find_result = -1;
static char *reader_text;
static char last_error[256];
static int private_mode;
static SDL_Window *native_window;
static unsigned long sdl_xid;
static pthread_t ui_thread;
static unsigned long long metadata_reads, presentation_writes, tabs_revision;
static unsigned lifetime;
static Tab tabs[MAX_TABS];
static int tab_count;
static Tab *view;
static unsigned active_tab_id = 1;
static char *new_tab_url;
static void *context, *content, *host, *stack;
static void *xdisplay, *gdk_display;
static unsigned long host_xid;
static int host_shown, host_focused;
static int frame_x, frame_y, frame_w, frame_h, frame_set;
static double cover_right;
static int cover_px;
static cairo_rectangle_int_t hole;
static int shape_w = -1, shape_h = -1, shape_cover = -1;
static cairo_rectangle_int_t shape_hole;
static void *downloads[16];
static SDL_EventFilter previous_event_filter;
static void *previous_event_userdata;
static int keyboard_filter_installed;

unsigned long long opal_browser_tabs_revision(void) { return tabs_revision; }
unsigned long long opal_browser_test_metadata_reads(void) { return metadata_reads; }
unsigned long long opal_browser_test_presentation_writes(void) { return presentation_writes; }
static void changed(unsigned flags) { changes |= flags; if (wake_ui) wake_ui(); }
static Tab *tab_for_id(unsigned id) { for (int i = 0; i < tab_count; ++i) if (tabs[i].id == id) return &tabs[i]; return NULL; }
// Every handler Opal installs carries this marker, so disposal removes exactly
// Opal's handlers and never WebKit's own.
static char marker;
static unsigned long on(void *instance, const char *signal, void *handler) {
    return wk.g_signal_connect_data(instance, signal, (GCallback)handler, &marker, NULL, 0);
}
static void off(void *instance) { if (instance) wk.g_signal_handlers_disconnect_matched(instance, 16 /* G_SIGNAL_MATCH_DATA */, 0, 0, NULL, NULL, &marker); }
static int has_prefix(const char *s, const char *prefix) { return s && !strncmp(s, prefix, strlen(prefix)); }

// X11 focus. Keyboard input belongs to whichever X window has input focus:
// the page after a click inside it, Opal after a click anywhere else.
static void focus_window(unsigned long xid) {
    if (!xdisplay || !xid) return;
    wk.gdk_x11_display_error_trap_push(gdk_display);
    wk.XSetInputFocus(xdisplay, xid, 2 /* RevertToParent */, 0 /* CurrentTime */);
    wk.XFlush(xdisplay);
    wk.gdk_x11_display_error_trap_pop_ignored(gdk_display);
}
static void focus_opal(void) { if (host_focused) { host_focused = 0; focus_window(sdl_xid); } }
int opal_browser_has_focus(void) { return view && host_shown && host_focused; }
int opal_browser_is_start_page(void) {
    const char *uri = view ? wk.webkit_web_view_get_uri(view->view) : NULL;
    return !uri || !*uri || !strcmp(uri, "about:blank");
}

static int browser_event_filter(void *unused, SDL_Event *event) {
    (void)unused;
    int keyboard = event->type == SDL_KEYDOWN || event->type == SDL_KEYUP || event->type == SDL_TEXTINPUT || event->type == SDL_TEXTEDITING;
    if (pthread_equal(pthread_self(), ui_thread) && native_window && view) {
        // X delivers keys to the focused page window; anything SDL still sees
        // must not also edit an Opal field (single text-input owner).
        if (keyboard && (!event->key.windowID || event->key.windowID == SDL_GetWindowID(native_window)) && opal_browser_has_focus()) {
            if (SDL_IsTextInputActive()) { SDL_StopTextInput(); if (wake_ui) wake_ui(); }
            return 0;
        }
        // SDL only receives clicks outside the page; they return focus to Opal.
        if (event->type == SDL_MOUSEBUTTONDOWN && event->button.windowID == SDL_GetWindowID(native_window)) focus_opal();
    }
    return previous_event_filter ? previous_event_filter(previous_event_userdata, event) : 1;
}
static void install_event_filter(void) {
    if (keyboard_filter_installed) return;
    if (!SDL_GetEventFilter(&previous_event_filter, &previous_event_userdata) ||
        previous_event_filter == browser_event_filter) {
        previous_event_filter = NULL;
        previous_event_userdata = NULL;
    }
    SDL_SetEventFilter(browser_event_filter, NULL);
    keyboard_filter_installed = 1;
}
static void remove_event_filter(void) {
    if (!keyboard_filter_installed) return;
    SDL_EventFilter current = NULL;
    void *userdata = NULL;
    SDL_GetEventFilter(&current, &userdata);
    if (current == browser_event_filter) SDL_SetEventFilter(previous_event_filter, previous_event_userdata);
    keyboard_filter_installed = 0;
}

// GTK signal handlers.
static gboolean on_focus_in(void *widget, void *event, void *data) {
    (void)widget; (void)event; (void)data;
    host_focused = 1;
    // The page now owns text input; SDL's IME/text field editor must yield.
    if (SDL_IsTextInputActive()) SDL_StopTextInput();
    if (wake_ui) wake_ui();
    return 0;
}
static gboolean on_focus_out(void *widget, void *event, void *data) {
    (void)widget; (void)event; (void)data;
    host_focused = 0;
    if (wake_ui) wake_ui();
    return 0;
}
static gboolean on_button_press(void *widget, void *event, void *data) {
    (void)event; (void)data;
    if (!host_focused) focus_window(host_xid);
    wk.gtk_widget_grab_focus(widget);
    return 0;
}
static gboolean on_key_press(void *widget, void *event, void *data) {
    (void)data;
    unsigned state = 0, keyval = 0;
    wk.gdk_event_get_state(event, &state);
    wk.gdk_event_get_keyval(event, &keyval);
    keyval = wk.gdk_keyval_to_lower(keyval);
    const unsigned control = 1u << 2, shift = 1u << 0, alt = 1u << 3;
    if ((state & control) && (keyval == 0xff09 || keyval == 0xfe20)) { changed((state & shift) || keyval == 0xfe20 ? 2048 : 1024); return 1; }
    if ((state & control) && !(state & alt)) {
        if (keyval == 't') { changed(256); return 1; }
        if (keyval == 'w') { changed(512); return 1; }
        unsigned flag = keyval == 'l' ? 2 : keyval == 'f' ? 4 : keyval == 'k' ? 8 : 0;
        if (flag) { focus_opal(); changed(flag); return 1; }
        if (keyval == 'r') { wk.webkit_web_view_reload(widget); return 1; }
        if (keyval == 0x5b) { wk.webkit_web_view_go_back(widget); return 1; }
        if (keyval == 0x5d) { wk.webkit_web_view_go_forward(widget); return 1; }
    }
    // Alt+Left/Right is the Linux browser convention for history.
    if ((state & alt) && !(state & control) && (keyval == 0xff51 || keyval == 0xff53)) {
        if (keyval == 0xff51) wk.webkit_web_view_go_back(widget); else wk.webkit_web_view_go_forward(widget);
        return 1;
    }
    return 0;
}
static void on_metadata(void *web, void *pspec, void *data) {
    (void)pspec; (void)data;
    ++tabs_revision;
    changed(view && web == view->view ? 129 : 128);
}
static void on_load_changed(void *web, int event, void *data) {
    (void)data;
    if (event == 0 /* STARTED */) {
        if (view && web == view->view) last_error[0] = 0;
        changed(view && web == view->view ? 129 : 128);
    } else if (event == 3 /* FINISHED */) changed(1);
}
static gboolean on_load_failed(void *web, int event, const char *uri, GError *error, void *data) {
    (void)event; (void)uri; (void)data;
    if (!view || web != view->view || !error) return 0;
    if (error->domain == wk.webkit_network_error_quark() && error->code == 302 /* CANCELLED */) return 0;
    if (error->domain == wk.webkit_policy_error_quark()) return 0; // ignored navigations and downloads
    if (error->domain == wk.g_io_error_quark() || (error->domain == wk.webkit_network_error_quark() && error->code == 300 /* TRANSPORT */)) opal_privacy_route_failed();
    opal_wk_copy(error->message ? error->message : "The page could not be loaded.", last_error, sizeof last_error);
    changed(1);
    return 0;
}
static void *on_create(void *web, void *action, void *data) {
    (void)web; (void)data;
    const char *uri = wk.webkit_uri_request_get_uri(wk.webkit_navigation_action_get_request(action));
    free(new_tab_url);
    new_tab_url = strdup(uri ? uri : "");
    changed(64);
    return NULL;
}
static gboolean on_decide_policy(void *web, void *decision, int type, void *data) {
    (void)data;
    if (type == 2 /* RESPONSE */) {
        if (!wk.webkit_response_policy_decision_is_mime_type_supported(decision)) { wk.webkit_policy_decision_download(decision); return 1; }
        return 0;
    }
    if (type != 0 /* NAVIGATION_ACTION */) return 0;
    void *request = wk.webkit_navigation_action_get_request(wk.webkit_navigation_policy_decision_get_navigation_action(decision));
    const char *uri = wk.webkit_uri_request_get_uri(request);
    int web_scheme = has_prefix(uri, "http://") || has_prefix(uri, "https://");
    int safe = web_scheme || has_prefix(uri, "blob:") || (uri && (!strcmp(uri, "about:blank") || !strcmp(uri, "about:srcdoc")));
    if (!safe) { wk.webkit_policy_decision_ignore(decision); return 1; }
    if (web_scheme) {
        const char *method = wk.webkit_uri_request_get_http_method(request);
        int policy = opal_privacy_navigation_allowed(web, uri, !method || !strcmp(method, "GET"));
        if (policy <= 0) {
            if (policy == -2) snprintf(last_error, sizeof last_error, "Page blocked by the selected privacy route or HTTPS-only setting.");
            else if (policy < 0) snprintf(last_error, sizeof last_error, "Local and literal IPv6 pages require System proxy mode.");
            if (policy < 0) changed(1);
            wk.webkit_policy_decision_ignore(decision);
            return 1;
        }
    }
    wk.webkit_policy_decision_use(decision);
    return 1;
}
static void on_process_terminated(void *web, int reason, void *data) {
    (void)web; (void)reason; (void)data;
    snprintf(last_error, sizeof last_error, "Page stopped responding. Reload to try again.");
    changed(1);
}
// Each tab owns its find controller and its handlers go with the tab, so only
// the active tab's answer is published.
static void on_found(void *find, unsigned count, void *data) {
    (void)count; (void)data;
    if (view && view->find == find) { find_result = 1; changed(16); }
}
static void on_not_found(void *find, void *data) {
    (void)data;
    if (view && view->find == find) { find_result = 0; changed(16); }
}

// Downloads ask where to save with the desktop's native file chooser.
static void forget_download(void *download) {
    for (int i = 0; i < 16; ++i) if (downloads[i] == download) { downloads[i] = NULL; off(download); wk.g_object_unref(download); }
}
static void on_download_finished(void *download, void *data) { (void)data; forget_download(download); }
static void on_download_failed(void *download, GError *error, void *data) {
    (void)data;
    if (!(error && error->domain == wk.webkit_download_error_quark() && error->code == 400 /* CANCELLED_BY_USER */)) {
        snprintf(last_error, sizeof last_error, "Download failed. Try again.");
        changed(1);
    }
    forget_download(download);
}
typedef struct { void *download, *chooser; unsigned generation; } SaveRequest;
static void on_save_response(void *chooser, int response, void *data) {
    SaveRequest *save = data;
    char *uri = response == -3 /* ACCEPT */ ? wk.gtk_file_chooser_get_uri(chooser) : NULL;
    if (save->generation == lifetime && uri) wk.webkit_download_set_destination(save->download, uri);
    else wk.webkit_download_cancel(save->download);
    wk.g_free(uri);
    wk.g_object_unref(save->download);
    wk.g_object_unref(chooser);
    free(save);
}
static gboolean on_decide_destination(void *download, const char *suggested, void *data) {
    (void)data;
    void *chooser = wk.gtk_file_chooser_native_new("Save download", NULL, 1 /* SAVE */, "_Save", "_Cancel");
    const char *slash = suggested ? strrchr(suggested, '/') : NULL;
    wk.gtk_file_chooser_set_current_name(chooser, slash ? slash + 1 : suggested && *suggested ? suggested : "download");
    wk.gtk_file_chooser_set_do_overwrite_confirmation(chooser, 1);
    SaveRequest *save = calloc(1, sizeof *save);
    if (!save) { wk.g_object_unref(chooser); return 0; }
    save->download = wk.g_object_ref(download);
    save->chooser = chooser;
    save->generation = lifetime;
    // WebKitGTK 2.40+ accepts the destination after this handler returns, so
    // the chooser does not block Opal's frames. Older releases need it now.
    unsigned major = wk.webkit_get_major_version(), minor = wk.webkit_get_minor_version();
    if (major > 2 || (major == 2 && minor >= 40)) {
        wk.g_signal_connect_data(chooser, "response", (GCallback)on_save_response, save, NULL, 0);
        wk.gtk_native_dialog_show(chooser);
    } else on_save_response(chooser, wk.gtk_native_dialog_run(chooser), save);
    return 1;
}
static void on_download_started(void *web_context, void *download, void *data) {
    (void)web_context; (void)data;
    for (int i = 0; i < 16; ++i) if (!downloads[i]) {
        downloads[i] = wk.g_object_ref(download);
        on(download, "decide-destination", on_decide_destination);
        on(download, "finished", on_download_finished);
        on(download, "failed", on_download_failed);
        return;
    }
    wk.webkit_download_cancel(download);
}

static void dispose_tab(Tab *tab) {
    off(tab->find);
    off(tab->view);
    wk.webkit_web_view_stop_loading(tab->view);
    opal_privacy_forget(tab->view);
    wk.gtk_widget_destroy(tab->view);
    wk.g_object_unref(tab->view);
}
static Tab *create_tab(unsigned identity) {
    if (tab_count >= MAX_TABS) return NULL;
    void *web = wk.g_object_new(wk.webkit_web_view_get_type(), "web-context", context, "user-content-manager", content, NULL);
    if (!web) return NULL;
    wk.g_object_ref(web); // owned here; the stack holds the other reference
    Tab *tab = &tabs[tab_count++];
    *tab = (Tab){.id = identity, .view = web, .find = wk.webkit_web_view_get_find_controller(web)};
    wk.webkit_settings_set_user_agent_with_application_details(wk.webkit_web_view_get_settings(web), "Opal", NULL);
    on(web, "notify::uri", on_metadata);
    on(web, "notify::title", on_metadata);
    on(web, "notify::is-loading", on_metadata);
    on(web, "load-changed", on_load_changed);
    on(web, "load-failed", on_load_failed);
    on(web, "create", on_create);
    on(web, "decide-policy", on_decide_policy);
    on(web, "web-process-terminated", on_process_terminated);
    on(web, "key-press-event", on_key_press);
    on(web, "button-press-event", on_button_press);
    on(tab->find, "found-text", on_found);
    on(tab->find, "failed-to-find-text", on_not_found);
    wk.gtk_container_add(stack, web);
    wk.gtk_widget_show(web);
    ++tabs_revision;
    wk.webkit_web_view_load_html(web, "<html><head><title>New tab</title><meta name='color-scheme' content='dark light'></head><body></body></html>", NULL);
    return tab;
}
static void show_tab(Tab *tab) {
    wk.gtk_stack_set_visible_child(stack, tab->view);
    if (host_focused) wk.gtk_widget_grab_focus(tab->view);
}
int opal_browser_tab_select(unsigned identity) {
    if (!view || identity == 0) return 0;
    if (active_tab_id == identity) return 1;
    Tab *next = tab_for_id(identity);
    if (!next) {
        if (tab_count >= MAX_TABS) return 0;
        next = create_tab(identity); // appends; existing Tab pointers stay valid
        if (!next) return 0;
    }
    if (host_focused) focus_opal();
    view = next;
    active_tab_id = identity;
    show_tab(view);
    last_error[0] = 0;
    free(reader_text); reader_text = NULL;
    find_result = -1;
    opal_privacy_bind(view->view);
    changed(129);
    return 1;
}
void opal_browser_tab_close(unsigned identity) {
    Tab *tab = tab_for_id(identity);
    if (!tab) return;
    if (tab == view) {
        if (tab_count == 1) return;
        for (int i = 0; i < tab_count; ++i) if (tabs[i].id != identity) { opal_browser_tab_select(tabs[i].id); break; }
        tab = tab_for_id(identity);
    }
    unsigned active = view->id;
    dispose_tab(tab);
    *tab = tabs[--tab_count];
    view = tab_for_id(active);
    ++tabs_revision;
    changed(128);
}
void opal_browser_tab_navigate(unsigned identity, const char *url) {
    Tab *tab = tab_for_id(identity);
    if (tab && url && *url) wk.webkit_web_view_load_uri(tab->view, url);
}
int opal_browser_tab_info(unsigned identity, char *url, size_t url_cap, char *title, size_t title_cap, int *loading) {
    ++metadata_reads;
    Tab *tab = tab_for_id(identity);
    if (!tab) return 0;
    const char *uri = wk.webkit_web_view_get_uri(tab->view), *name = wk.webkit_web_view_get_title(tab->view);
    opal_wk_copy(uri && *uri ? uri : "about:blank", url, url_cap);
    opal_wk_copy(name && *name ? name : "New tab", title, title_cap);
    *loading = wk.webkit_web_view_is_loading(tab->view);
    return 1;
}
int opal_browser_tab_requested(char *url, size_t cap) {
    if (!new_tab_url) return 0;
    opal_wk_copy(new_tab_url, url, cap);
    free(new_tab_url); new_tab_url = NULL;
    return 1;
}
void opal_browser_close(void) {
    ++lifetime;
    remove_event_filter();
    wake_ui = NULL;
    opal_wk_set_waker(0, NULL);
    if (!view) { native_window = NULL; return; }
    if (host_focused) focus_opal();
    opal_privacy_close();
    for (int i = 0; i < 16; ++i) if (downloads[i]) {
        void *download = downloads[i];
        downloads[i] = NULL;
        off(download);
        wk.webkit_download_cancel(download);
        wk.g_object_unref(download);
    }
    // If SDL already destroyed its window, the X server destroyed the page
    // window with it; GDK's X error handler would otherwise exit the process.
    wk.gdk_x11_display_error_trap_push(gdk_display);
    for (int i = 0; i < tab_count; ++i) dispose_tab(&tabs[i]);
    tab_count = 0;
    off(context);
    wk.gtk_widget_destroy(host);
    // GTK finishes unmapping before the SDL window may be destroyed.
    opal_wk_pump();
    if (xdisplay) wk.XSync(xdisplay, 0);
    wk.gdk_x11_display_error_trap_pop_ignored(gdk_display);
    host = stack = NULL; host_xid = 0; host_shown = host_focused = 0;
    if (private_mode) wk.g_object_unref(context);
    wk.g_object_unref(content);
    context = content = NULL;
    frame_set = 0; cover_right = 0; cover_px = 0; hole = (cairo_rectangle_int_t){0};
    shape_w = shape_h = shape_cover = -1;
    active_tab_id = 1;
    free(new_tab_url); new_tab_url = NULL;
    ++tabs_revision;
    view = NULL;
    free(reader_text); reader_text = NULL;
    changes = 0; last_error[0] = 0; find_result = -1;
    native_window = NULL; sdl_xid = 0;
}
int opal_browser_attach(void *sdl_window, int incognito, void (*wake)(void)) {
    OpalSysWMinfo info;
    memset(&info, 0, sizeof info);
    SDL_VERSION(&info.version);
    if (!sdl_window || !SDL_GetWindowWMInfo(sdl_window, &info)) return 0;
    if (info.subsystem != OPAL_SYSWM_X11) {
        // A native Wayland surface cannot host another client's window.
        static int reported;
        if (!reported++) fprintf(stderr, "opal: built-in browser needs SDL's X11 backend; start Opal with SDL_VIDEODRIVER=x11\n");
        return 0;
    }
    if (!opal_wk_gtk_ready()) return 0;
    // A new private mode or a recreated SDL window needs a fresh browser.
    if (view && (private_mode != (incognito != 0) || sdl_xid != info.info.x11.window)) opal_browser_close();
    wake_ui = wake;
    opal_wk_set_waker(0, wake);
    native_window = sdl_window;
    sdl_xid = info.info.x11.window;
    ui_thread = pthread_self();
    install_event_filter();
    if (!view) {
        private_mode = incognito != 0;
        context = private_mode ? wk.webkit_web_context_new_ephemeral() : wk.webkit_web_context_get_default();
        content = wk.webkit_user_content_manager_new();
        on(context, "download-started", on_download_started);
        opal_privacy_prepare(context, content, private_mode, wake);
        host = wk.gtk_window_new(1 /* GTK_WINDOW_POPUP: override-redirect, no WM */);
        stack = wk.gtk_stack_new();
        wk.gtk_container_add(host, stack);
        wk.gtk_widget_show(stack);
        on(host, "focus-in-event", on_focus_in);
        on(host, "focus-out-event", on_focus_out);
        wk.gtk_window_resize(host, 1, 1);
        wk.gtk_widget_realize(host);
        void *gdk_window = wk.gtk_widget_get_window(host);
        gdk_display = wk.gdk_display_get_default();
        xdisplay = wk.gdk_x11_display_get_xdisplay(gdk_display);
        host_xid = wk.gdk_x11_window_get_xid(gdk_window);
        // SDL and GTK use separate X clients. Wait for the SDL parent to
        // exist on the server before reparenting the still-hidden GTK popup.
        wk.XSync(info.info.x11.display, 0);
        wk.gdk_x11_display_error_trap_push(gdk_display);
        wk.XReparentWindow(xdisplay, host_xid, sdl_xid, 0, 0);
        wk.XSync(xdisplay, 0);
        wk.gdk_x11_display_error_trap_pop_ignored(gdk_display);
        tab_count = 0;
        active_tab_id = 1;
        view = create_tab(active_tab_id);
        if (!view) { opal_browser_close(); return 0; }
        show_tab(view);
        opal_privacy_bind(view->view);
    }
    return 1;
}

static void apply_shape(void) {
    if (!host || frame_w <= 0 || frame_h <= 0) return;
    int cover = cover_px < 0 ? 0 : cover_px > frame_w ? frame_w : cover_px;
    if (shape_w == frame_w && shape_h == frame_h && shape_cover == cover && !memcmp(&shape_hole, &hole, sizeof hole)) return;
    ++presentation_writes;
    shape_w = frame_w; shape_h = frame_h; shape_cover = cover; shape_hole = hole;
    int scale = wk.gtk_widget_get_scale_factor(host);
    if (scale < 1) scale = 1;
    // Regions are in GTK units; X pixels are divided by the GDK scale.
    cairo_rectangle_int_t all = {cover / scale, 0, (frame_w - cover) / scale, frame_h / scale};
    void *region = wk.cairo_region_create_rectangle(&all);
    if (hole.width > 0 && hole.height > 0) {
        cairo_rectangle_int_t cut = {(hole.x - frame_x) / scale, (hole.y - frame_y) / scale, (hole.width + scale - 1) / scale, (hole.height + scale - 1) / scale};
        wk.cairo_region_subtract_rectangle(region, &cut);
    }
    // Bounding shape hides the page there; input shape passes clicks to SDL.
    wk.gtk_widget_shape_combine_region(host, region);
    wk.gtk_widget_input_shape_combine_region(host, region);
    wk.cairo_region_destroy(region);
    // GTK can defer the native shape until the next allocation. Apply the
    // bounding and hit-test regions together on the X11 child this frame.
    if (xdisplay && wk.XShapeCombineRectangles && frame_w <= 32767 && frame_h <= 32767) {
        XRectangle page = {(short)cover, 0, (unsigned short)(frame_w - cover), (unsigned short)frame_h};
        int left = hole.x - frame_x, top = hole.y - frame_y;
        int right = left + hole.width, bottom = top + hole.height;
        if (left < cover) left = cover;
        if (top < 0) top = 0;
        if (right > frame_w) right = frame_w;
        if (bottom > frame_h) bottom = frame_h;
        enum { Bounding = 0, Input = 2, Set = 0, Subtract = 3, UnsortedRects = 0 };
        for (int kind = Bounding; kind <= Input; kind += 2) {
            wk.XShapeCombineRectangles(xdisplay, host_xid, kind, 0, 0, &page, cover < frame_w, Set, UnsortedRects);
            if (right > left && bottom > top) {
                XRectangle cut = {(short)left, (short)top, (unsigned short)(right-left), (unsigned short)(bottom-top)};
                wk.XShapeCombineRectangles(xdisplay, host_xid, kind, 0, 0, &cut, 1, Subtract, UnsortedRects);
            }
        }
    }
    if (xdisplay) wk.XFlush(xdisplay);
}
void opal_browser_occlude_left(double right) { cover_right = right; }
void opal_browser_present(double x, double y, double width, double height, double pixel_w, double pixel_h, int visible, unsigned rgb, int dark) {
    opal_wk_pump();
    if (!view || !host) return;
    if (pixel_w > 0 && pixel_h > 0) {
        int win_w = 0, win_h = 0;
        SDL_GetWindowSize(native_window, &win_w, &win_h);
        double sx = win_w > 0 ? win_w / pixel_w : 1, sy = win_h > 0 ? win_h / pixel_h : 1;
        int fx = (int)(x * sx + 0.5), fy = (int)(y * sy + 0.5), fw = (int)(width * sx + 0.5), fh = (int)(height * sy + 0.5);
        if (fw < 1) fw = 1;
        if (fh < 1) fh = 1;
        if (!frame_set || fx != frame_x || fy != frame_y || fw != frame_w || fh != frame_h) {
            ++presentation_writes;
            int scale = wk.gtk_widget_get_scale_factor(host);
            if (scale < 1) scale = 1;
            // Crop beneath hover navigation without changing the page's viewport:
            // the window keeps the full page rect and XShape removes the cover.
            wk.gtk_window_move(host, fx / scale, fy / scale);
            wk.gtk_window_resize(host, fw / scale > 0 ? fw / scale : 1, fh / scale > 0 ? fh / scale : 1);
            if (fx != frame_x || fy != frame_y) shape_w = -1;
            frame_x = fx; frame_y = fy; frame_w = fw; frame_h = fh; frame_set = 1;
        }
        double covered = cover_right - x;
        cover_px = covered <= 0 ? 0 : (int)((covered < width ? covered : width) * sx + 0.5);
        apply_shape();
    }
    if (!view->theme_set || view->theme_dark != (dark != 0) || view->theme_rgb != rgb) {
        ++presentation_writes;
        GdkRGBA color = {((rgb >> 16) & 255) / 255., ((rgb >> 8) & 255) / 255., (rgb & 255) / 255., 1};
        wk.webkit_web_view_set_background_color(view->view, &color);
        // WebKitGTK derives prefers-color-scheme from GTK's dark preference.
        wk.g_object_set(wk.gtk_settings_get_default(), "gtk-application-prefer-dark-theme", dark != 0, NULL);
        view->theme_set = 1; view->theme_dark = dark != 0; view->theme_rgb = rgb;
    }
    int show = visible != 0;
    if (show != host_shown) {
        if (!show && host_focused) focus_opal();
        if (show) wk.gtk_widget_show(host); else wk.gtk_widget_hide(host);
        host_shown = show;
        if (xdisplay) wk.XFlush(xdisplay);
    }
}
double opal_browser_test_page_width(void) { return frame_w; }
double opal_browser_test_clip_width(void) { return frame_w - (shape_cover > 0 ? shape_cover : 0); }
void opal_browser_occlude_popup(double x, double y, double w, double h, double pixel_w, double pixel_h) {
    if (!host || !frame_set || pixel_w <= 0 || pixel_h <= 0) return;
    int win_w = 0, win_h = 0;
    SDL_GetWindowSize(native_window, &win_w, &win_h);
    double sx = win_w > 0 ? win_w / pixel_w : 1, sy = win_h > 0 ? win_h / pixel_h : 1;
    hole = w > 0 && h > 0 ? (cairo_rectangle_int_t){(int)(x * sx), (int)(y * sy), (int)(w * sx + 0.5), (int)(h * sy + 0.5)} : (cairo_rectangle_int_t){0};
    apply_shape();
}
static int shape_contains(int kind, int px, int py) {
    if (!wk.XShapeGetRectangles || !xdisplay) return -1;
    int count = 0, ordering = 0;
    wk.XSync(xdisplay, 0);
    XRectangle *rects = wk.XShapeGetRectangles(xdisplay, host_xid, kind, &count, &ordering);
    int inside = 0;
    for (int i = 0; i < count; ++i) if (px >= rects[i].x && py >= rects[i].y && px < rects[i].x + rects[i].width && py < rects[i].y + rects[i].height) inside = 1;
    if (rects) wk.XFree(rects);
    return inside;
}
// The hole is real only when the X server's bounding shape excludes it.
int opal_browser_test_popup_hole(void) {
    if (!host || hole.width <= 0 || hole.height <= 0) return 0;
    return shape_contains(0 /* ShapeBounding */, hole.x + hole.width / 2 - frame_x, hole.y + hole.height / 2 - frame_y) == 0;
}
int opal_browser_test_popup_passthrough(void) {
    if (!host || hole.width <= 0 || hole.height <= 0) return 0;
    return shape_contains(2 /* ShapeInput */, hole.x + hole.width / 2 - frame_x, hole.y + hole.height / 2 - frame_y) == 0;
}
void opal_browser_navigate(const char *url) { if (view && url && *url) wk.webkit_web_view_load_uri(view->view, url); }
void opal_browser_command(int command) {
    if (!view) return;
    if (command == 0) wk.webkit_web_view_go_back(view->view);
    else if (command == 1) wk.webkit_web_view_go_forward(view->view);
    else if (command == 2) wk.webkit_web_view_reload(view->view);
}
void opal_browser_zoom(double zoom) { if (view && wk.webkit_web_view_get_zoom_level(view->view) != zoom) wk.webkit_web_view_set_zoom_level(view->view, zoom); }
double opal_browser_zoom_factor(void) { return view ? wk.webkit_web_view_get_zoom_level(view->view) : 1; }
void opal_browser_find(const char *text, int backwards) {
    if (!view || !text) return;
    // Case-insensitive, wrapping, like WKFindConfiguration's defaults.
    unsigned options = 1u << 0 | 1u << 4 | (backwards ? 1u << 3 : 0);
    if (!*text) { find_result = 0; changed(16); return; }
    wk.webkit_find_controller_search(view->find, text, options, 1);
}

// Script evaluation shared with the test probe in browser_security.c.
typedef void (*opal_script_done)(char *text, const char *error, void *data);
typedef struct { opal_script_done done; void *data; } ScriptRequest;
char *opal_wk_value_text(void *value) {
    if (!value || wk.jsc_value_is_undefined(value) || wk.jsc_value_is_null(value)) return strdup("");
    if (wk.jsc_value_is_boolean(value)) return strdup(wk.jsc_value_to_boolean(value) ? "1" : "0");
    if (wk.jsc_value_is_number(value)) {
        char number[64];
        double d = wk.jsc_value_to_double(value);
        snprintf(number, sizeof number, "%.17g", d);
        if (d == (double)(long long)d && d > -1e15 && d < 1e15) snprintf(number, sizeof number, "%lld", (long long)d);
        return strdup(number);
    }
    char *text = wk.jsc_value_to_string(value);
    char *copy = strdup(text ? text : "");
    wk.g_free(text);
    return copy;
}
static void script_finished(void *source, void *result, void *data) {
    ScriptRequest *request = data;
    GError *error = NULL;
    char *text = NULL;
    if (wk.webkit_web_view_evaluate_javascript_finish) {
        void *value = wk.webkit_web_view_evaluate_javascript_finish(source, result, &error);
        if (value) { text = opal_wk_value_text(value); wk.g_object_unref(value); }
    } else {
        void *js = wk.webkit_web_view_run_javascript_finish(source, result, &error);
        if (js) { text = opal_wk_value_text(wk.webkit_javascript_result_get_js_value(js)); wk.webkit_javascript_result_unref(js); }
    }
    request->done(text, error ? (error->message ? error->message : "Script failed") : (text ? NULL : "Script failed"), request->data);
    free(text);
    if (error) wk.g_error_free(error);
    free(request);
}
void opal_wk_evaluate(void *web, const char *script, opal_script_done done, void *data) {
    ScriptRequest *request = malloc(sizeof *request);
    if (!request) return;
    *request = (ScriptRequest){done, data};
    if (wk.webkit_web_view_evaluate_javascript) wk.webkit_web_view_evaluate_javascript(web, script, -1, NULL, NULL, NULL, script_finished, request);
    else wk.webkit_web_view_run_javascript(web, script, NULL, script_finished, request);
}
void *opal_browser_active_view(void) { return view ? view->view : NULL; }
int opal_browser_tab_count(void) { return tab_count; }
void *opal_browser_tab_view(int index) { return index >= 0 && index < tab_count ? tabs[index].view : NULL; }
static void reader_done(char *text, const char *error, void *data) {
    Tab *target = tab_for_id((unsigned)(uintptr_t)data & 0xffffffffu);
    if ((unsigned)((uintptr_t)data >> 32) != lifetime || !target || target != view) return;
    free(reader_text);
    reader_text = strdup(!error && text ? text : "");
    changed(32);
}
void opal_browser_read(void) {
    if (!view) return;
    uintptr_t token = ((uintptr_t)lifetime << 32) | view->id;
    opal_wk_evaluate(view->view, "document.body ? document.body.innerText : ''", reader_done, (void *)token);
}
unsigned opal_browser_poll(char *url, size_t url_cap, char *title, size_t title_cap, char *error, size_t error_cap, int *loading, int *found) {
    unsigned flags = changes;
    changes = 0;
    opal_wk_copy(view ? wk.webkit_web_view_get_uri(view->view) : NULL, url, url_cap);
    opal_wk_copy(view ? wk.webkit_web_view_get_title(view->view) : NULL, title, title_cap);
    opal_wk_copy(last_error, error, error_cap);
    *loading = view ? wk.webkit_web_view_is_loading(view->view) : 0;
    *found = find_result;
    return flags;
}
size_t opal_browser_reader(char *out, size_t cap) { return opal_wk_copy(reader_text, out, cap); }

// Isolated native tests exercise the same WebKitGTK view, not a mock browser.
void opal_browser_test_html(const char *html) { if (view) wk.webkit_web_view_load_html(view->view, html, "https://opal.invalid/"); }
void opal_browser_test_pump(void) {
    SDL_PumpEvents();
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    do {
        if (!opal_wk_load() || !wk.g_main_context_iteration(wk.g_main_context_default(), 0)) usleep(1000);
        clock_gettime(CLOCK_MONOTONIC, &now);
    } while ((now.tv_sec - start.tv_sec) * 1000000000LL + (now.tv_nsec - start.tv_nsec) < 10000000LL);
    opal_wk_pump();
}
void opal_browser_test_focus(void) {
    if (!view) return;
    SDL_ShowWindow(native_window);
    SDL_RaiseWindow(native_window);
    if (!host_shown) { wk.gtk_widget_show(host); host_shown = 1; }
    for (int i = 0; i < 200 && !host_focused; ++i) {
        SDL_PumpEvents();
        if (xdisplay) wk.XSync(xdisplay, 0);
        focus_window(host_xid);
        wk.gtk_widget_grab_focus(view->view);
        for (int j = 0; j < 20 && wk.g_main_context_iteration(wk.g_main_context_default(), 0); ++j) {}
        if (!host_focused) usleep(5000);
    }
}
void opal_browser_test_key(const char *text, unsigned short code, int command, int repeat) {
    (void)code; (void)repeat;
    if (!view || !host || !text) return;
    // GTK3 reads keyboard input through XInput2 and ignores core XSendEvent
    // keys, so the probe hands GTK a key event for Opal's own page window. It
    // follows the real path from there (shortcuts, input method, WebKit IPC)
    // and never reaches the desktop, unlike XTest injection.
    const char *name = !strcmp(text, "[") ? "bracketleft" : !strcmp(text, "]") ? "bracketright" : !strcmp(text, "\t") ? "Tab" : text;
    unsigned keyval = wk.gdk_keyval_from_name(name);
    if (!keyval || keyval == 0xffffff) return;
    void *keyboard = wk.gdk_seat_get_keyboard(wk.gdk_display_get_default_seat(gdk_display));
    for (int up = 0; up < 2; ++up) {
        GdkEventKey *event = wk.gdk_event_new(up ? 9 /* GDK_KEY_RELEASE */ : 8 /* GDK_KEY_PRESS */);
        event->window = wk.g_object_ref(wk.gtk_widget_get_window(host));
        event->time = SDL_GetTicks();
        event->state = command ? 1u << 2 /* GDK_CONTROL_MASK */ : 0;
        event->keyval = keyval;
        event->string = wk.g_strdup(command ? "" : text);
        event->length = (int)strlen(event->string);
        event->hardware_keycode = xdisplay ? wk.XKeysymToKeycode(xdisplay, keyval) : 0;
        if (keyboard) wk.gdk_event_set_device(event, keyboard);
        wk.gtk_main_do_event(event);
        wk.gdk_event_free(event);
        SDL_PumpEvents();
        for (int i = 0; i < 20 && wk.g_main_context_iteration(wk.g_main_context_default(), 0); ++i) {}
    }
}
int opal_browser_test_attached(void) {
    if (!view || !host || !xdisplay || frame_w <= 0 || frame_h <= 0) return 0;
    XID root = 0, parent = 0, *children = NULL;
    unsigned n = 0;
    wk.gdk_x11_display_error_trap_push(gdk_display);
    int ok = wk.XQueryTree(xdisplay, host_xid, &root, &parent, &children, &n);
    wk.gdk_x11_display_error_trap_pop_ignored(gdk_display);
    if (children) wk.XFree(children);
    return ok && parent == sdl_xid;
}
int opal_browser_test_visible(void) { return view && host_shown; }
static int snapshot_result;
static char snapshot_path[4096];
static void snapshot_done(void *source, void *result, void *data) {
    (void)data;
    GError *error = NULL;
    void *surface = wk.webkit_web_view_get_snapshot_finish(source, result, &error);
    snapshot_result = surface && wk.cairo_surface_write_to_png(surface, snapshot_path) == 0 ? 1 : -1;
    if (surface) wk.cairo_surface_destroy(surface);
    if (error) wk.g_error_free(error);
}
void opal_browser_test_snapshot(const char *path) {
    snapshot_result = 0;
    if (!view) { snapshot_result = -1; return; }
    opal_wk_copy(path, snapshot_path, sizeof snapshot_path);
    wk.webkit_web_view_get_snapshot(view->view, 0 /* VISIBLE */, 0, NULL, snapshot_done, NULL);
}
int opal_browser_test_snapshot_result(void) { return snapshot_result; }
