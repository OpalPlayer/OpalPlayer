"""Comic commands queued from other threads wake the UI loop that runs them.
See tests/features/harness.py for the shared @test decorator and helpers."""
from .harness import *  # noqa: F401,F403
import re


@test("Comic load, close and find requests from the API wake the UI loop", "Comics")
def test_comic_requests_wake_ui():
    # The web reader and the API queue these; the UI loop drains them. A
    # desktop window idles between frames, so a request that does not wake it
    # waited for the next unrelated frame (up to a minute after a chapter's
    # pages and the next chapter's preload were done).
    src = _src("src/services/comics.zig")
    missing = []
    for name in ("requestLoad", "requestClose", "requestFindElsewhere"):
        m = re.search(r"pub fn %s\([^)]*\) void \{(.*?)\n\}" % name, src, re.S)
        if not m:
            missing.append(name + " (not found)")
        elif "state.wakeUi()" not in m.group(1):
            missing.append(name)
    if missing:
        return "fail", "does not wake the UI: " + ", ".join(missing)
    return "pass", "requestLoad, requestClose and requestFindElsewhere wake the UI loop"


@test("An idle desktop window wakes to save the comic page reached", "Comics")
def test_comic_page_save_wakes_idle_window():
    # Pages are saved on a 1.5 s debounce. The desktop loop sleeps when idle,
    # so without a timer the last page turned (the one that marks a chapter
    # read) never reached disk until something else drew a frame.
    main = _src("src/main.zig")
    m = re.search(r"if \(@import\(\"services/comics.zig\"\).resumeWritePending\(\)\) \{(.*?)\n        \}", main, re.S)
    if not m or "dvui.timer(" not in m.group(1):
        return "fail", "main.zig does not arm a timer while comics.resumeWritePending() holds"
    comics = _src("src/services/comics.zig")
    if "const finishing = comic_library.isFinished(page, cm.page_count);" not in comics or "!finishing" not in comics:
        return "fail", "tickResume no longer writes the last page at once"
    return "pass", "the last page saves at once; an idle window wakes for a debounced page"
