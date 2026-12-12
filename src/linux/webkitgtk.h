// WebKitGTK, GTK3, GLib and Xlib entry points resolved at run time with dlopen.
// Opal starts on systems without WebKitGTK; the browser then reports unavailable.
// Only the small, long-stable subset used by src/linux/*.c is declared here.
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef int gboolean;
typedef unsigned long GType;
typedef uint32_t GQuark;
typedef void (*GCallback)(void);
typedef void (*GAsyncReadyCallback)(void *source, void *result, void *data);
typedef void (*GDestroyNotify)(void *);
typedef gboolean (*GSourceFunc)(void *);
typedef struct { GQuark domain; int code; char *message; } GError;
typedef struct GList { void *data; struct GList *next, *prev; } GList;
typedef struct { int fd; unsigned short events, revents; } GPollFD;
typedef struct { double red, green, blue, alpha; } GdkRGBA;
typedef struct { int x, y, width, height; } cairo_rectangle_int_t;
typedef unsigned long XID;
typedef struct { short x, y; unsigned short width, height; } XRectangle;
typedef struct {
    int type; void *window; signed char send_event; uint32_t time; unsigned state, keyval;
    int length; char *string; uint16_t hardware_keycode; uint8_t group; unsigned is_modifier : 1;
} GdkEventKey;

// X(return type, name, parameter list, required)
#define OPAL_WK_SYMBOLS(X) \
    X(void, g_free, (void *), 1) \
    X(void, g_error_free, (GError *), 1) \
    X(void *, g_main_context_default, (void), 1) \
    X(gboolean, g_main_context_iteration, (void *, gboolean), 1) \
    X(gboolean, g_main_context_acquire, (void *), 1) \
    X(void, g_main_context_release, (void *), 1) \
    X(gboolean, g_main_context_prepare, (void *, int *), 1) \
    X(int, g_main_context_query, (void *, int, int *, GPollFD *, int), 1) \
    X(unsigned long, g_signal_connect_data, (void *, const char *, GCallback, void *, void *, int), 1) \
    X(unsigned, g_signal_handlers_disconnect_matched, (void *, int, unsigned, GQuark, void *, void *, void *), 1) \
    X(void *, g_object_ref, (void *), 1) \
    X(void, g_object_unref, (void *), 1) \
    X(void, g_object_set, (void *, const char *, ...), 1) \
    X(void *, g_object_new, (GType, const char *, ...), 1) \
    X(void *, g_bytes_new, (const void *, size_t), 1) \
    X(void, g_bytes_unref, (void *), 1) \
    X(void, g_list_free, (GList *), 1) \
    X(const char *, g_get_user_cache_dir, (void), 1) \
    X(unsigned, g_timeout_add, (unsigned, GSourceFunc, void *), 1) \
    X(gboolean, g_source_remove, (unsigned), 1) \
    X(gboolean, g_spawn_async_with_pipes, (const char *, char **, char **, int, void *, void *, int *, int *, int *, int *, GError **), 1) \
    X(unsigned, g_child_watch_add, (int, void (*)(int, int, void *), void *), 1) \
    X(void, g_spawn_close_pid, (int), 1) \
    X(unsigned, g_unix_fd_add, (int, int, gboolean (*)(int, int, void *), void *), 1) \
    X(GQuark, g_io_error_quark, (void), 1) \
    X(void *, g_socket_client_new, (void), 1) \
    X(void, g_socket_client_set_timeout, (void *, unsigned), 1) \
    X(void, g_socket_client_set_tls, (void *, gboolean), 1) \
    X(void, g_socket_client_set_proxy_resolver, (void *, void *), 1) \
    X(void *, g_simple_proxy_resolver_new, (const char *, char **), 1) \
    X(void *, g_socket_client_connect_to_host, (void *, const char *, uint16_t, void *, GError **), 1) \
    X(void *, g_io_stream_get_input_stream, (void *), 1) \
    X(void *, g_io_stream_get_output_stream, (void *), 1) \
    X(gboolean, g_output_stream_write_all, (void *, const void *, size_t, size_t *, void *, GError **), 1) \
    X(long, g_input_stream_read, (void *, void *, size_t, void *, GError **), 1) \
    X(void, gdk_set_allowed_backends, (const char *), 1) \
    X(void, gtk_disable_setlocale, (void), 1) \
    X(gboolean, gtk_init_check, (int *, char ***), 1) \
    X(void *, gtk_window_new, (int), 1) \
    X(void, gtk_window_move, (void *, int, int), 1) \
    X(void, gtk_window_resize, (void *, int, int), 1) \
    X(void *, gtk_stack_new, (void), 1) \
    X(void, gtk_stack_set_visible_child, (void *, void *), 1) \
    X(void, gtk_container_add, (void *, void *), 1) \
    X(void, gtk_widget_realize, (void *), 1) \
    X(void, gtk_widget_show, (void *), 1) \
    X(void, gtk_widget_hide, (void *), 1) \
    X(void, gtk_widget_destroy, (void *), 1) \
    X(void, gtk_widget_grab_focus, (void *), 1) \
    X(int, gtk_widget_get_scale_factor, (void *), 1) \
    X(void *, gtk_widget_get_window, (void *), 1) \
    X(void, gtk_widget_shape_combine_region, (void *, void *), 1) \
    X(void, gtk_widget_input_shape_combine_region, (void *, void *), 1) \
    X(void *, gtk_settings_get_default, (void), 1) \
    X(void *, gtk_file_chooser_native_new, (const char *, void *, int, const char *, const char *), 1) \
    X(void, gtk_file_chooser_set_current_name, (void *, const char *), 1) \
    X(void, gtk_file_chooser_set_do_overwrite_confirmation, (void *, gboolean), 1) \
    X(char *, gtk_file_chooser_get_uri, (void *), 1) \
    X(void, gtk_native_dialog_show, (void *), 1) \
    X(int, gtk_native_dialog_run, (void *), 1) \
    X(void, gtk_native_dialog_destroy, (void *), 1) \
    X(char *, g_strdup, (const char *), 1) \
    X(void *, gdk_event_new, (int), 1) \
    X(void, gdk_event_free, (void *), 1) \
    X(void, gdk_event_set_device, (void *, void *), 1) \
    X(void, gtk_main_do_event, (void *), 1) \
    X(unsigned, gdk_keyval_from_name, (const char *), 1) \
    X(void *, gdk_display_get_default_seat, (void *), 1) \
    X(void *, gdk_seat_get_keyboard, (void *), 1) \
    X(gboolean, gdk_event_get_state, (const void *, unsigned *), 1) \
    X(gboolean, gdk_event_get_keyval, (const void *, unsigned *), 1) \
    X(unsigned, gdk_keyval_to_lower, (unsigned), 1) \
    X(void *, gdk_display_get_default, (void), 1) \
    X(void *, gdk_x11_display_get_xdisplay, (void *), 1) \
    X(XID, gdk_x11_window_get_xid, (void *), 1) \
    X(void, gdk_x11_display_error_trap_push, (void *), 1) \
    X(void, gdk_x11_display_error_trap_pop_ignored, (void *), 1) \
    X(void *, cairo_region_create, (void), 1) \
    X(void *, cairo_region_create_rectangle, (const cairo_rectangle_int_t *), 1) \
    X(int, cairo_region_subtract_rectangle, (void *, const cairo_rectangle_int_t *), 1) \
    X(void, cairo_region_destroy, (void *), 1) \
    X(int, cairo_surface_write_to_png, (void *, const char *), 1) \
    X(void, cairo_surface_destroy, (void *), 1) \
    X(int, XReparentWindow, (void *, XID, XID, int, int), 1) \
    X(int, XSetInputFocus, (void *, XID, int, unsigned long), 1) \
    X(int, XSync, (void *, int), 1) \
    X(int, XFlush, (void *), 1) \
    X(int, XFree, (void *), 1) \
    X(int, XQueryTree, (void *, XID, XID *, XID *, XID **, unsigned *), 1) \
    X(unsigned char, XKeysymToKeycode, (void *, unsigned long), 1) \
    X(XRectangle *, XShapeGetRectangles, (void *, XID, int, int *, int *), 0) \
    X(void, XShapeCombineRectangles, (void *, XID, int, int, int, XRectangle *, int, int, int), 0) \
    X(unsigned, webkit_get_major_version, (void), 1) \
    X(unsigned, webkit_get_minor_version, (void), 1) \
    X(GType, webkit_web_view_get_type, (void), 1) \
    X(void *, webkit_web_context_get_default, (void), 1) \
    X(void *, webkit_web_context_new_ephemeral, (void), 1) \
    X(void *, webkit_web_context_get_website_data_manager, (void *), 1) \
    X(void, webkit_web_context_set_network_proxy_settings, (void *, int, void *), 0) \
    X(void, webkit_website_data_manager_set_network_proxy_settings, (void *, int, void *), 0) \
    X(void *, webkit_network_proxy_settings_new, (const char *, const char *const *), 1) \
    X(void, webkit_network_proxy_settings_free, (void *), 1) \
    X(void *, webkit_website_data_manager_get_cookie_manager, (void *), 1) \
    X(void, webkit_cookie_manager_get_cookies, (void *, const char *, void *, GAsyncReadyCallback, void *), 1) \
    X(GList *, webkit_cookie_manager_get_cookies_finish, (void *, void *, GError **), 1) \
    X(void, webkit_cookie_manager_delete_cookie, (void *, void *, void *, GAsyncReadyCallback, void *), 1) \
    X(gboolean, webkit_cookie_manager_delete_cookie_finish, (void *, void *, GError **), 1) \
    X(const char *, soup_cookie_get_name, (void *), 1) \
    X(const char *, soup_cookie_get_domain, (void *), 1) \
    X(const char *, soup_cookie_get_path, (void *), 1) \
    X(void, soup_cookie_free, (void *), 1) \
    X(void *, webkit_user_content_manager_new, (void), 1) \
    X(void, webkit_user_content_manager_add_script, (void *, void *), 1) \
    X(void, webkit_user_content_manager_remove_all_scripts, (void *), 1) \
    X(gboolean, webkit_user_content_manager_register_script_message_handler_in_world, (void *, const char *, const char *), 1) \
    X(void, webkit_user_content_manager_add_filter, (void *, void *), 1) \
    X(void, webkit_user_content_manager_remove_all_filters, (void *), 1) \
    X(void *, webkit_user_script_new, (const char *, int, int, const char *const *, const char *const *), 1) \
    X(void *, webkit_user_script_new_for_world, (const char *, int, int, const char *, const char *const *, const char *const *), 1) \
    X(void, webkit_user_script_unref, (void *), 1) \
    X(void *, webkit_user_content_filter_store_new, (const char *), 1) \
    X(void, webkit_user_content_filter_store_save, (void *, const char *, void *, void *, GAsyncReadyCallback, void *), 1) \
    X(void *, webkit_user_content_filter_store_save_finish, (void *, void *, GError **), 1) \
    X(void, webkit_user_content_filter_unref, (void *), 1) \
    X(void *, webkit_javascript_result_get_js_value, (void *), 1) \
    X(void, webkit_javascript_result_unref, (void *), 1) \
    X(gboolean, jsc_value_is_string, (void *), 1) \
    X(gboolean, jsc_value_is_boolean, (void *), 1) \
    X(gboolean, jsc_value_is_number, (void *), 1) \
    X(gboolean, jsc_value_is_object, (void *), 1) \
    X(gboolean, jsc_value_is_undefined, (void *), 1) \
    X(gboolean, jsc_value_is_null, (void *), 1) \
    X(gboolean, jsc_value_is_array, (void *), 1) \
    X(char *, jsc_value_to_string, (void *), 1) \
    X(gboolean, jsc_value_to_boolean, (void *), 1) \
    X(double, jsc_value_to_double, (void *), 1) \
    X(int, jsc_value_to_int32, (void *), 1) \
    X(char *, jsc_value_to_json, (void *, unsigned), 1) \
    X(void *, jsc_value_object_get_property, (void *, const char *), 1) \
    X(void *, jsc_value_object_get_property_at_index, (void *, unsigned), 1) \
    X(void *, jsc_context_new, (void), 1) \
    X(void *, jsc_value_new_from_json, (void *, const char *), 1) \
    X(void, webkit_web_view_load_uri, (void *, const char *), 1) \
    X(void, webkit_web_view_load_html, (void *, const char *, const char *), 1) \
    X(void, webkit_web_view_go_back, (void *), 1) \
    X(void, webkit_web_view_go_forward, (void *), 1) \
    X(void, webkit_web_view_reload, (void *), 1) \
    X(void, webkit_web_view_stop_loading, (void *), 1) \
    X(const char *, webkit_web_view_get_uri, (void *), 1) \
    X(const char *, webkit_web_view_get_title, (void *), 1) \
    X(gboolean, webkit_web_view_is_loading, (void *), 1) \
    X(void, webkit_web_view_set_zoom_level, (void *, double), 1) \
    X(double, webkit_web_view_get_zoom_level, (void *), 1) \
    X(void, webkit_web_view_set_background_color, (void *, const GdkRGBA *), 1) \
    X(void *, webkit_web_view_get_settings, (void *), 1) \
    X(void *, webkit_web_view_get_find_controller, (void *), 1) \
    X(void, webkit_web_view_evaluate_javascript, (void *, const char *, long, const char *, const char *, void *, GAsyncReadyCallback, void *), 0) \
    X(void *, webkit_web_view_evaluate_javascript_finish, (void *, void *, GError **), 0) \
    X(void, webkit_web_view_run_javascript, (void *, const char *, void *, GAsyncReadyCallback, void *), 0) \
    X(void *, webkit_web_view_run_javascript_finish, (void *, void *, GError **), 0) \
    X(void, webkit_web_view_get_snapshot, (void *, int, int, void *, GAsyncReadyCallback, void *), 1) \
    X(void *, webkit_web_view_get_snapshot_finish, (void *, void *, GError **), 1) \
    X(void, webkit_settings_set_user_agent_with_application_details, (void *, const char *, const char *), 1) \
    X(void, webkit_find_controller_search, (void *, const char *, unsigned, unsigned), 1) \
    X(void *, webkit_navigation_policy_decision_get_navigation_action, (void *), 1) \
    X(void *, webkit_navigation_action_get_request, (void *), 1) \
    X(const char *, webkit_uri_request_get_uri, (void *), 1) \
    X(const char *, webkit_uri_request_get_http_method, (void *), 1) \
    X(void, webkit_policy_decision_use, (void *), 1) \
    X(void, webkit_policy_decision_ignore, (void *), 1) \
    X(void, webkit_policy_decision_download, (void *), 1) \
    X(gboolean, webkit_response_policy_decision_is_mime_type_supported, (void *), 1) \
    X(void, webkit_download_set_destination, (void *, const char *), 1) \
    X(void, webkit_download_cancel, (void *), 1) \
    X(GQuark, webkit_network_error_quark, (void), 1) \
    X(GQuark, webkit_policy_error_quark, (void), 1) \
    X(GQuark, webkit_download_error_quark, (void), 1)

#define OPAL_WK_FIELD(ret, name, args, required) ret (*name) args;
struct opal_wk { OPAL_WK_SYMBOLS(OPAL_WK_FIELD) };
#undef OPAL_WK_FIELD
extern struct opal_wk wk;

// Loads WebKitGTK once. Returns 1 when every required symbol resolved.
int opal_wk_load(void);
// Opens GTK on X11 once (main thread). Returns 1 when GTK is usable.
int opal_wk_gtk_ready(void);
// Why the browser cannot start, or "" when it can.
const char *opal_wk_unavailable_reason(void);
// Iterates pending GLib work and re-arms the idle watcher. Main thread only.
void opal_wk_pump(void);
// UI wakers used by the idle watcher when GLib has work (browser, privacy).
void opal_wk_set_waker(int slot, void (*wake)(void));
// Copies UTF-8 with truncation on a character boundary. Returns bytes written.
size_t opal_wk_copy(const char *text, char *out, size_t cap);
