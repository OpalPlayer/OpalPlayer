/* Internal contract between the WebView2 browser (native_browser.c) and its
 * privacy layer (browser_security.c). UI thread only, like the macOS files. */
#ifndef OPAL_BROWSER_WINDOWS_H
#define OPAL_BROWSER_WINDOWS_H
#include <stddef.h>
#include <wchar.h>

/* browser_security.c */
unsigned opal_win_privacy_revision(void);
size_t opal_win_privacy_scripts(const wchar_t **out, size_t cap);
int opal_win_privacy_filter_all(void);
int opal_win_privacy_request(const wchar_t *uri, int private_mode);
int opal_win_privacy_navigation(const wchar_t *uri, char *error, size_t cap);
void opal_win_privacy_message(const wchar_t *json, int private_mode);
int opal_win_privacy_clean_cookies(void);
int opal_win_privacy_tracking_cookie(const wchar_t *name);
void opal_win_privacy_cookie_removed(int private_mode);
const wchar_t *opal_win_privacy_arguments(void);
int opal_win_privacy_route_ready(void);
void opal_win_privacy_route_failed(void);

/* native_browser.c */
void opal_win_browser_settings_changed(int reload);
void opal_win_browser_eval(const char *js, void (*done)(const char *text));
int opal_win_browser_tab_count(void);
unsigned long long opal_win_browser_settings_applications(void);
void opal_win_browser_wake(void);

#endif
