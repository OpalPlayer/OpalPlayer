"""Home — "This week" release calendar and compact Home layout.

The calendar is keyless (TVmaze's public schedule API; TMDB adds movie
releases when a key is set). Verify: the tested pure module is registered
(tested logic == shipped logic), the service fetches both TVmaze feeds through
the content cache and publishes under a mutex, tracked shows come from the
viewer's TV library, Home renders the section, and the Coming up status lives
inside its section.

See tests/features/harness.py for the shared @test decorator."""
from .harness import *  # noqa: F401,F403


@test("Home release calendar (This week)", "Home")
def test_home_release_calendar():
    pure = _src("src/services/release_calendar_pure.zig")
    svc = _src("src/services/release_calendar.zig")
    ui = _src("src/ui/home_calendar.zig")
    home = _src("src/ui/home.zig")
    build = _src("build.zig")
    main = _src("src/main.zig")
    checks = {
        "pure module registered": "src/services/release_calendar_pure.zig" in build,
        "service uses pure module": '@import("release_calendar_pure.zig")' in svc,
        "broadcast + streaming feeds": "api.tvmaze.com/schedule?country=" in svc and "api.tvmaze.com/schedule/web?date=" in svc,
        "both TVmaze shapes parsed": '"_embedded"' in pure and '"show"' in pure,
        "local-day placement": "pub fn localDayOf" in pure and "localOffsetAt" in svc,
        "tracked shows first": "if (a.tracked != b.tracked) return a.tracked;" in pure and "FROM tv_continue" in svc,
        "filler dropped unless tracked": "isFillerType" in pure and "MIN_WEIGHT" in pure,
        "same-day episodes collapsed": "prev.extra +|= 1" in pure,
        "cached fetches": "content_cache.getOwned" in svc and "content_cache.put" in svc,
        "published under mutex": "mutex.lock()" in svc and "pub fn snapshot(" in svc,
        "movies only with a TMDB key": "if (job.tmdb_key_len > 0)" in svc and "/3/discover/movie" in svc,
        "thumb slots recycled LRU": "if (t.fetching) continue;" in ui and "deinitPoster(&slot.pixels" in ui,
        "thumbs released on exit": 'home_calendar.zig").deinit()' in main,
        "service stays UI-free": "dvui" not in svc,
        "day chips + filters": "fn dayChips(" in ui and '"My shows"' in ui and '"Movies"' in ui,
        "Home renders it": '@import("home_calendar.zig").render()' in home,
        "rows open show or search": "openTvDetailByIdentity" in ui and "sendToSearch" in ui,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "release calendar incomplete: " + ", ".join(missing)
    return "pass", "This week: TVmaze broadcast+streaming (+TMDB movies) per local day, your shows first, compact rows"


@test("Home compact layout + Coming up status in-section", "Home")
def test_home_compact_and_coming_up_status():
    home = _src("src/ui/home.zig")
    start = home.find("pub fn renderComingUpRail(")
    body = home[start:home.find("\nfn renderPicksRail(", start)]
    hdr = body.find('railHeader("Coming up"')
    status = body.find('"unavailable right now"')
    checks = {
        "smaller shelf cards": "live_w / 13.0, 104.0, 150.0" in home,
        "tighter rail headers": ".y = if (media_card.phone()) 2 else theme.spacing.md, .w = theme.spacing.xs, .h = theme.spacing.xs" in home,
        "phone covers fit the safe area": "phonePosterWidth(col.data().contentRect().w" in home,
        "status drawn after the section header": hdr != -1 and status > hdr,
        "no stray failed-return": "return calendar.failed" not in body,
        "empty calendar draws nothing": "if (calendar.count == 0 and !calendar.failed) return false;" in body,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "compact Home incomplete: " + ", ".join(missing)
    return "pass", "Home shelves are denser; Coming up's degraded-state note and Retry sit in its header"


@test("Home publishes Coming up artwork on mobile and desktop", "Home")
def test_home_poster_completion():
    for host in ("src/main.zig", "src/ui/ios_frame.zig"):
        if "tickEarly();" not in _src(host):
            return "fail", f"{host} skips shared poster collection"
    tick = _src("src/app_services.zig").split("pub fn tickEarly() void {", 1)[1].split("\n}", 1)[0]
    if 'poster.zig").collectPending();' not in tick:
        return "fail", "Completed cover requests stay pending on mobile"
    return "pass", "Both frame loops collect pending covers before drawing Home"
