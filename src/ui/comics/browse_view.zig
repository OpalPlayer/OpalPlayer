//! Comics browse page: source chips, the cover grid, and the reader frame around it.
const browse_filters = @import("../browse_filters.zig");
const std = @import("std");
const components = @import("../components.zig");
const dvui = @import("dvui");
const state = @import("../../core/state.zig");
const theme = @import("../theme.zig");
const media_card = @import("../media_card.zig");
const icons = @import("icons");
const alloc = @import("../../core/alloc.zig").allocator;
const safeUtf8 = @import("../../core/text.zig").safeUtf8;
const comic_handoff = @import("../../services/comic_handoff_pure.zig");
const reader_view = @import("reader_view.zig");
const reading_shelf = @import("reading_shelf.zig");
const mihon = @import("../../services/mihon.zig");
const core = @import("../../services/comics.zig");

// ══════════════════════════════════════════════════════════
// UI Rendering
// ══════════════════════════════════════════════════════════

var last_input_hash: u64 = 0;

pub fn renderContent() void {
    core.drainPageTexFrees(); // free textures queued by the plugin manga-reload worker (UI thread)
    // Mihon extension browser takes over the whole tab when open (its own repo
    // picker + install list); the button below opens it.
    if (mihon.isOpen()) {
        mihon.renderPanel();
        return;
    }
    // A comic is open → the reader fills the whole tab (images + tools live in
    // renderPaneContent). Reading happens here in Browse, not the player route.
    if (core.readerOpen()) {
        // Restore the persisted page once the issue's pages exist, then keep the
        // last-read page persisted (debounced) for as long as the reader is up.
        // The owner loop does the same each tick; this covers the frame itself.
        core.tickReadingPosition();
        var reader = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer reader.deinit();
        reader_view.renderPaneContent(0);
        return;
    }

    const visible_count = core.searchCount();

    // Cache seeding is owned by the search worker; the first frame stays fast.

    // First open shows a default popular feed so the tab isn't blank (the
    // search box stays free for anything else).
    if (!core.loaded_default and visible_count == 0 and !core.searching() and state.app.comic.search_buf[0] == 0 and state.app.comic.title_len == 0) {
        core.loaded_default = true;
        core.searchComics(core.DEFAULT_FEED_QUERY);
    } else if (visible_count > 0 and !core.searching() and state.app.comic.title_len == 0 and
        @import("../../services/browse_cache.zig").isStale(core.last_fetch_s))
    {
        // SWR: refresh the current listing in the background once it's stale.
        var q: [256]u8 = undefined;
        @memcpy(q[0..core.sr_query_len], core.sr_query_buf[0..core.sr_query_len]);
        core.searchComics(q[0..core.sr_query_len]);
    }

    // Full-page root so loading/empty branches fill width/height.
    var page = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer page.deinit();

    // Source selection and card controls share one compact browse row.
    {
        var bar = browse_filters.begin(@src());
        defer bar.deinit();

        if (@import("../browse_layout_pure.zig").showLocalSearch(state.app.page_shell_enabled)) {

            // Canonical compact toolbar input — fixed width instead of the old
            // full-width bar; pasted URLs still load directly.
            const enter_pressed = components.toolbarSearch(@src(), &state.app.comic.search_buf, "Search comics… (or URL)", 260);

            var input = std.mem.sliceTo(&state.app.comic.search_buf, 0);
            // Clear button (×) — visible only when there's text.
            if (input.len > 0) {
                if (dvui.buttonIcon(@src(), "comic-search-clear", icons.tvg.lucide.x, .{}, .{}, .{
                    .id_extra = 9100,
                    .color_fill = .{ .color = theme.colors.bg_elevated },
                    .color_text = .{ .color = theme.colors.text_secondary },
                    .corners = theme.dims.rad_sm,
                    .padding = .{ .x = 5, .y = 3, .w = 5, .h = 3 },
                    .margin = .{ .x = 3, .y = 0, .w = 0, .h = 0 },
                    .gravity_y = 0.5,
                })) {
                    state.app.comic.search_buf[0] = 0;
                    core.last_fired_len = 0;
                    input = input[0..0];
                }
            }

            const is_url = std.mem.startsWith(u8, input, "http");
            const clicked = components.toolbarGo(@src(), "Search");

            // Explicit submit (Enter / Search) — URLs load directly, text searches.
            if (clicked or enter_pressed) {
                if (input.len > 0) {
                    if (is_url) core.loadComic(input) else core.searchComics(input);
                }
            } else {
                // Live / incremental debounced search: buffer differs from the
                // last fired query, ≥2 chars, not a URL, 400ms since last edit.
                const now_ms = @import("../../core/io_global.zig").milliTimestamp();
                const changed = !(input.len == core.last_fired_len and std.mem.eql(u8, input, core.last_fired_query[0..core.last_fired_len]));
                // A pending query differs from the submitted one for every
                // frame of the debounce window. Restart only on a real edit.
                const hash = std.hash.Wyhash.hash(0, input);
                if (hash != last_input_hash) {
                    last_input_hash = hash;
                    core.last_edit_ms = now_ms;
                }
                if (changed and input.len >= 2 and !is_url and !core.sr_searching_v.load(.acquire)) {
                    const remaining = 400 - (now_ms - core.last_edit_ms);
                    if (remaining <= 0) core.searchComics(input) else components.pollRefresh(@intCast(@min(400, remaining) * 1000));
                }
            }

            _ = dvui.label(@src(), "  •  ", .{}, .{
                .color_text = .{ .color = theme.colors.border_subtle },
                .gravity_y = 0.5,
            });
        }

        const sources = core.sourceFilters();
        if (bar.menu(@src(), .{ .items = &sources, .selected = @backingInt(core.active_source.load(.acquire)) })) |id| {
            const source: core.Source = @fromBackingInt(@intCast(id));
            if (source != core.active_source.load(.acquire)) {
                var query: [256]u8 = undefined;
                @memcpy(query[0..core.sr_query_len], core.sr_query_buf[0..core.sr_query_len]);
                core.queueComicSearch(query[0..core.sr_query_len], source);
            }
        }

        if (browse_filters.item(@src(), .{ .id = 73501, .label = "Add sources", .icon = icons.tvg.lucide.plus, .presentation = .icon_label })) @import("../../services/plugins.zig").openSources(.comics);

        // Extensions — opens the Mihon extension browser (fetch a repo's
        // index.min.json, install/remove onto the Suwayomi server).
        if (browse_filters.item(@src(), .{ .id = 73500, .label = "Extensions", .icon = icons.tvg.lucide.puzzle })) mihon.open();

        browse_filters.divider(@src(), 9000);

        if (browse_filters.item(@src(), .{ .id = 9001, .label = "Smaller cards", .icon = icons.tvg.lucide.minus })) {
            core.card_w = std.math.clamp(core.card_w - 20, 110, 300);
        }
        if (browse_filters.item(@src(), .{ .id = 9002, .label = "Larger cards", .icon = icons.tvg.lucide.plus })) {
            core.card_w = std.math.clamp(core.card_w + 20, 110, 300);
        }
    }

    if (!media_card.phone() and (core.active_source.load(.acquire) == .xkcd or core.active_source.load(.acquire) == .smbc or core.active_source.load(.acquire) == .poorlydrawnlines)) {
        _ = dvui.label(@src(), "{s}", .{if (core.active_source.load(.acquire) == .xkcd) "Title archive or exact number; up to 6 matches. Refine the query for more." else if (core.active_source.load(.acquire) == .poorlydrawnlines) "Publisher search; up to 6 full comics. Refine the query for more." else "Recent publisher RSS; up to 6 matching main panels."}, .{
            .color_text = .{ .color = theme.colors.text_secondary },
            .font = dvui.themeGet().font_body.withSize(11),
            .margin = .{ .x = 8, .y = 4, .w = 8, .h = 4 },
        });
    }

    // ── Cover-grid discovery ──
    if (core.browser_lookup) |lookup| if (lookup.generation == core.search_gen.load(.acquire)) {
        var hint = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        var lead_buf: [96]u8 = undefined;
        // A "find elsewhere" search carries the chapter it is for.
        const lead = if (core.found_chapter) |n|
            (if (core.searching())
                std.fmt.bufPrint(&lead_buf, "Finding Ch. {d} in your sources: ", .{n / 1000}) catch ""
            else
                std.fmt.bufPrint(&lead_buf, "Choose a source to read Ch. {d}: ", .{n / 1000}) catch "")
        else if (core.searching()) "Finding in your sources: " else "Choose a source to browse issues: ";
        _ = dvui.label(@src(), "{s}{s}", .{ lead, lookup.target.title.text() }, .{ .expand = .horizontal, .max_size_content = dvui.Options.MaxSize.width(@max(40, hint.data().contentRect().w - 130)), .color_text = .{ .color = theme.colors.text_secondary }, .padding = dvui.Rect.all(8) });
        if (lookup.target.issue != null and components.actionButton(@src(), "Browse series", .secondary, 97801)) core.browser_lookup.?.target.issue = null;
        hint.deinit();
    };
    // With no cards yet (loading, offline, nothing found) the shelf still shows.
    if (visible_count == 0 and reading_shelf.wanted()) reading_shelf.render(core.card_w);
    if (visible_count == 0 and core.searching()) {
        const width = @import("../../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale);
        const grid = media_card.gridColumns(.poster, width, core.card_w, 1, 24);
        media_card.skeletonGrid(@src(), 97000, grid.count, @min(core.card_w, grid.card_w), .poster, core.CARD_FOOTER, 2);
        return;
    }
    if (visible_count == 0) {
        if (core.readAllComicsUnavailable()) {
            if (components.emptyStateCta(icons.tvg.lucide.@"book-open", "ReadAllComics is unavailable", "Opal could not load the configured site. You can try the same search across your other sources.", "Search all sources")) {
                core.queueComicSearch(core.sr_query_buf[0..core.sr_query_len], .all);
            }
            return;
        }
        _ = dvui.label(@src(), "No comics found. Try another title.", .{}, .{
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_x = 0.5,
            .margin = dvui.Rect.all(24),
        });
        return;
    }

    // Render-thread reclaim of the previous search's cover art (textures+pixels)
    // before drawing the current grid — keeps the render thread the sole owner.
    core.reclaimStaleCovers();

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = .{ .color = theme.colors.bg_surface } });
    defer scroll.deinit();

    // The Reading shelf scrolls with the grid, above it; the grid's rows
    // start below it, so the visible-row window is measured from there.
    var shelf_h: f32 = 0;
    if (reading_shelf.wanted()) {
        var shelf_box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        reading_shelf.render(core.card_w);
        shelf_h = shelf_box.data().rect.h;
        shelf_box.deinit();
    }

    // Responsive columns from the live page width (one-frame lag on first paint).
    const rect_w = scroll.data().rect.w;
    const avail_w: f32 = @max(240, (if (rect_w > 1) rect_w else 900) - 8);
    const grid = media_card.gridColumns(.poster, avail_w, core.card_w, 1, 24);
    const cols = grid.count;
    const cw = grid.card_w;

    // ── Virtualization (same shape as tmdb.zig/anime.zig/jellyfin_ui.zig) ──
    // Cards are uniform (media_card.begin pins min==max height), so rows have
    // a fixed pitch from media_card.rowPitch: 2:3 cover + measured footer +
    // margins. Rows outside the viewport (±2 overscan) collapse into two
    // spacer boxes, so the grid lays out a handful of rows per frame instead
    // of all ~120 card widget trees.
    const row_h: f32 = media_card.rowPitch(cw, .poster, core.CARD_FOOTER);
    const total_rows = (visible_count + cols - 1) / cols;
    const win = @import("../../services/tmdb_pure.zig").visibleRows(total_rows, row_h, @max(0, scroll.si.viewport.y - shelf_h), scroll.si.viewport.h, 2);

    if (win.first > 0) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 49998,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(win.first)) },
        });
        sp.deinit();
    }

    var r: usize = win.first;
    while (r < win.last) : (r += 1) {
        const base = r * cols;
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = base + 50000, .expand = .horizontal });
        defer row.deinit();
        var col: usize = 0;
        while (col < cols and base + col < visible_count) : (col += 1) {
            renderCoverCard(core.displaySlot(base + col), cw);
        }
    }

    if (win.last < total_rows) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 49999,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(total_rows - win.last)) },
        });
        sp.deinit();
    }

    // ── Infinite scroll: a status row at the grid's tail. When it scrolls into
    // view (viewport bottom within one viewport-height of content end) we kick
    // the next-page appender. The row also doubles as a tap-to-load affordance.
    if (core.more_available and visible_count > 0 and visible_count < core.MAX_SEARCH_RESULTS) {
        const busy = core.loading_more.load(.acquire);
        const lbl = if (busy) "Loading more…" else "Load more";
        if (dvui.button(@src(), lbl, .{}, .{
            .id_extra = 60001,
            .expand = .horizontal,
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .color_text = .{ .color = theme.colors.accent },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 8, .y = 12, .w = 8, .h = 12 },
            .margin = .{ .x = 3, .y = 8, .w = 3, .h = 12 },
            .gravity_x = 0.5,
        })) {
            core.loadMoreResults();
        }

        // Auto-trigger when the user scrolls near the bottom (within 1.5 view-
        // ports of the content end), so it feels infinite without a click.
        const si = scroll.si;
        const max_scroll = si.scrollMax(.vertical);
        if (max_scroll > 0 and si.viewport.y >= max_scroll - si.viewport.h * 1.5) {
            core.loadMoreResults();
        }
    } else if (!core.more_available and visible_count > core.RESULTS_PER_PAGE) {
        _ = dvui.label(@src(), "— end of results —", .{}, .{
            .id_extra = 60002,
            .expand = .horizontal,
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_x = 0.5,
            .margin = .{ .x = 0, .y = 8, .w = 0, .h = 12 },
        });
    }
}

/// Surface comic plugins (bundled + user) as non-interactive badge chips so the
/// user can SEE which extra sources are installed. Plugins resolve issue URLs at
/// load time (tryPlugins), so they extend every source transparently — there's
/// no per-plugin search index to query, hence read-only badges.
fn renderPluginSourceBadges() void {
    var shown: usize = 0;
    showPluginBadgesInDir("plugins", &shown);
    var __cfg_buf_1: [512]u8 = undefined;
    const home = @import("../../core/paths.zig").configDir(&__cfg_buf_1);
    var dir_buf: [256]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/plugins/comics", .{home}) catch return;
    showPluginBadgesInDir(dir_path, &shown);
}

fn showPluginBadgesInDir(dir_path: []const u8, shown: *usize) void {
    var dir = @import("../../core/io_global.zig").cwdOpenDir(dir_path, .{ .iterate = true }) catch return;
    defer dir.close(@import("../../core/io_global.zig").io());
    var iter = dir.iterate();
    while (iter.next(@import("../../core/io_global.zig").io()) catch null) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;
        const stem: []const u8 = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| blk: {
            const ext = name[dot..];
            if (!std.mem.eql(u8, ext, ".lua") and !std.mem.eql(u8, ext, ".py") and !std.mem.eql(u8, ext, ".sh")) continue;
            break :blk name[0..dot];
        } else continue;
        if (shown.* >= 6 or stem.len == 0) return; // bound the chip row
        var lbl_buf: [80]u8 = undefined;
        const lbl = std.fmt.bufPrint(&lbl_buf, "{s}", .{safeUtf8(stem)}) catch continue;
        _ = dvui.label(@src(), "{s}", .{lbl}, .{
            .id_extra = shown.* + 73000,
            .color_text = .{ .color = theme.colors.text_secondary },
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .background = true,
            .corners = theme.dims.rad_md,
            .padding = .{ .x = 8, .y = 3, .w = 8, .h = 3 },
            .margin = .{ .x = 2, .y = 0, .w = 2, .h = 0 },
            .gravity_y = 0.5,
        });
        shown.* += 1;
    }
}

/// A toolbar quick-link chip that loads a known issue directly.
// `path` is a source-relative slug (e.g. "/invincible-001/"); the host comes from
// the installed "readallcomics" plugin. No plugin → no popular chips.
fn renderChip(label: []const u8, id: usize, path: []const u8) void {
    const base = @import("../../core/source_config.zig").get("readallcomics", "base") orelse return;
    if (browse_filters.item(@src(), .{ .id = id + 70000, .label = label, .presentation = .label })) {
        var url_buf: [320]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "{s}{s}", .{ base, path }) catch return;
        core.loadComic(url);
    }
}

/// One discovery card through the shared media card: cover art (or a book
/// placeholder) + title, clickable to load the issue. Hover reveals the full
/// title over a dimmed scrim.
fn renderCoverCard(idx: usize, cw: f32) void {
    const identity = core.ownedSearchRow(idx) orelse return;
    core.search_rows_mutex.lock();
    const cover_failed = core.sr_cover_failed[idx];
    core.search_rows_mutex.unlock();
    var title_buf: [256]u8 = undefined;
    const title = @import("../../core/text.zig").safeUtf8Buf(identity.title[0..identity.title_len], &title_buf);

    // min == max height → uniform row pitch, which the grid's virtualization
    // spacer math depends on (row_h = media_card.rowPitch(cw, .poster, CARD_FOOTER)).
    var card = media_card.begin(@src(), .{ .id = idx, .width = cw, .aspect = .poster, .footer = core.CARD_FOOTER });
    defer card.end();

    // Transfer the worker-owned pixels under the mutex. GPU work is UI-only
    // and outside the publication lock.
    if (core.sr_cover_tex[idx] == null) {
        core.search_rows_mutex.lock();
        const pixels = core.sr_cover_pixels[idx];
        const width = core.sr_cover_w[idx];
        const height = core.sr_cover_h[idx];
        core.sr_cover_pixels[idx] = null;
        core.cover_pixel_hash[idx] = 0;
        core.search_rows_mutex.unlock();
        if (pixels) |px| {
            const np: usize = @as(usize, width) * @as(usize, height);
            const pma: []dvui.Color.PMA = @as([*]dvui.Color.PMA, @ptrCast(@alignCast(px.ptr)))[0..np];
            core.sr_cover_tex[idx] = dvui.textureCreate(pma, .{ .width = width, .height = height, .format = .rgba_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp }) catch null;
            alloc.free(px);
        }
    }

    // Lazy-trigger fetch; meanwhile show a skeleton. Skip a slot whose cover
    // already failed (404/undecodable) so it can't re-spawn a curl worker
    // every frame.
    if (core.sr_cover_tex[idx] == null and identity.cover_len > 0 and !cover_failed) core.fetchCover(idx);
    media_card.art(core.sr_cover_tex[idx], .{
        .loading = identity.cover_len > 0 and !cover_failed,
        .placeholder = icons.tvg.lucide.@"book-open",
    });
    // Placeholder cards still show the title inside the cover area.
    if (!media_card.phone() and core.sr_cover_tex[idx] == null and core.sr_cover_url_lens[idx] == 0) {
        _ = dvui.label(@src(), "{s}", .{title}, .{
            .id_extra = idx + 151,
            .expand = .horizontal,
            .gravity_y = 0.85,
            .color_text = .{ .color = theme.colors.text_secondary },
            .padding = dvui.Rect.all(6),
        });
    }

    // Hover scrim with the full (wrapping) title.
    if (!media_card.phone() and card.cover.hovered()) {
        var ov = dvui.box(@src(), .{ .dir = .vertical }, .{
            .id_extra = idx + 160,
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.playerGlass(224) },
            .corners = dvui.CornerRect.all(theme.radius.lg),
            .padding = dvui.Rect.all(8),
        });
        defer ov.deinit();
        _ = dvui.label(@src(), "{s}", .{title}, .{
            .id_extra = idx + 161,
            .expand = .horizontal,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.text_primary },
            .font = dvui.themeGet().font_heading,
        });
    }

    const open_cover = card.endCover();
    // Title caption below the cover (single line, ellipsized; same target).
    const open_title = media_card.title(title, core.CARD_FOOTER.title_lines);
    if (open_cover or open_title) {
        // Stage the card's title so the reader header has a name immediately.
        // The readallcomics path overwrites it from the issue page's <title>;
        // the MangaDex path keeps it and appends the chapter number (its JSON
        // reader chain never sees an HTML <title> to parse).
        const t = identity.title[0..identity.title_len];
        const tl = @min(t.len, state.app.comic.title.len);
        @memcpy(state.app.comic.title[0..tl], t[0..tl]);
        state.app.comic.title_len = tl;

        // The card's cover follows the read onto Home's Continue rail.
        core.stageReaderCover(identity.cover[0..identity.cover_len]);

        const issue = if (core.browser_lookup) |lookup| (if (lookup.generation == core.search_gen.load(.acquire) and comic_handoff.matches(&lookup.target, t)) lookup.target.issue else null) else null;
        // A series read before opens where the reading stopped.
        var continue_buf: [512]u8 = undefined;
        const route = if (issue == null) core.cardRoute(identity.url[0..identity.url_len], &continue_buf) else identity.url[0..identity.url_len];
        core.loadComicIssue(route, issue);
    }
}
