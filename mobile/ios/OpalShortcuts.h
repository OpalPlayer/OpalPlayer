#ifndef OPAL_SHORTCUTS_H
#define OPAL_SHORTCUTS_H
#include <stdbool.h>
#include <stdint.h>

// Implemented by the host. Enqueue on the SDL owner thread even on cold launch.
// 1 Home, 2 Search, 3 Library, 4 Downloads, 5 Player, 6 Play, 7 Pause.
void opal_ios_shortcut(int32_t action);

// Exported from Swift in both project variants.
bool opal_ios_widget_url(const char *url);
void opal_ios_activity(const char *title, bool playing, double elapsed, double duration);
#endif
