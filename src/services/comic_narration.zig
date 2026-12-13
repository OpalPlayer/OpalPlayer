//! Comic page OCR and spoken narration of speech bubbles (optional ONNX OCR build).
const std = @import("std");
const state = @import("../core/state.zig");
const logs = @import("../core/logs.zig");
const workers = @import("../core/workers.zig");

// ══════════════════════════════════════════════════════════
// OCR + TTS Narration
// ══════════════════════════════════════════════════════════

// Native ONNX Runtime OCR via C wrapper. Gated by `-Docr=true`; empty
// namespace otherwise so the @cImport never runs and onnxruntime isn't required.
const ocr_build_options = @import("ocr_build_options");
const has_ocr = ocr_build_options.has_ocr;
const ocr_c = if (has_ocr) @import("opal-native-c") else struct {};

var ocr_initialized: bool = false;

fn ensureOcrInit() bool {
    if (!has_ocr) return false;
    if (ocr_initialized) return true;

    // Model paths: prefer PP-OCRv5 (much better accuracy), fall back to v4
    const det_path = "models/ppocr_det_v5.onnx";
    const rec_path = "models/ppocr_rec_v5.onnx";
    const dict_path = "models/en_dict_v5.txt";

    const ret = ocr_c.ocr_init(det_path, rec_path, dict_path);
    if (ret != 0) {
        logs.pushLog("error", "comics", "OCR init failed — check models/ directory", true);
        return false;
    }
    ocr_initialized = true;
    logs.pushLog("info", "comics", "OCR initialized (PP-OCRv5 ONNX)", false);
    return true;
}

/// Run OCR on a comic page using native ONNX Runtime.
/// Decodes JPEG→RGBA, passes pixels to C wrapper, caches result.
pub fn ocrPage(pg: usize) void {
    if (pg >= state.app.comic.page_count) return;
    if (state.app.comic.ocr_done[pg]) return;

    const raw = state.app.comic.page_pixels[pg] orelse return;

    if (!ensureOcrInit()) {
        state.app.comic.ocr_done[pg] = true;
        return;
    }

    // Decode JPEG to RGBA
    const decoded = @import("../core/image_decode.zig").comicPage(raw) orelse {
        state.app.comic.ocr_done[pg] = true;
        return;
    };
    defer decoded.deinit();

    // Run OCR via C wrapper (gated so the empty-struct stub built when
    // -Docr=false is never type-checked; Zig skips analysis of branches
    // under a comptime-known condition).
    if (has_ocr) {
        const result = ocr_c.ocr_recognize_rgba(
            @ptrCast(decoded.pixels),
            decoded.width,
            decoded.height,
        );

        if (result != null) {
            const text: [*:0]const u8 = result.?;
            const text_slice = std.mem.span(text);
            const trimmed = std.mem.trim(u8, text_slice, " \t\r\n");
            const len = @min(trimmed.len, 4095);
            @memcpy(state.app.comic.ocr_texts[pg][0..len], trimmed[0..len]);
            state.app.comic.ocr_lens[pg] = len;
            ocr_c.ocr_free_text(result);
        }
    }
    state.app.comic.ocr_done[pg] = true;
}

/// Toggle auto-narration mode
pub fn toggleNarration() void {
    if (state.app.comic.narrating) {
        // Stop narration
        state.app.comic.narrating = false;
        logs.pushLog("info", "comics", "Narration stopped", false);
    } else {
        // Start narration from current page
        state.app.comic.narrating = true;
        state.app.comic.narrate_page = state.app.comic.current_page;

        if (state.app.comic.narrate_thread) |t| t.join();
        state.app.comic.narrate_thread = @import("../core/workers.zig").spawnLegacy(narrationThread, .{}) catch {
            state.app.comic.narrating = false;
            logs.pushLog("error", "comics", "Failed to start narration thread", true);
            return;
        };
        logs.pushLog("info", "comics", "Narration started", false);
    }
}

/// Filter OCR text to extract only speech bubble dialogue.
/// Strips sound effects (BOOM, CRASH), page numbers, credits, watermarks.
fn filterDialogue(raw: []const u8, out: *[4096]u8) usize {
    var pos: usize = 0;

    // Process line by line
    var line_start: usize = 0;
    for (raw, 0..) |ch, i| {
        if (ch == '\n' or i == raw.len - 1) {
            const end = if (ch == '\n') i else i + 1;
            if (end > line_start) {
                const line = std.mem.trim(u8, raw[line_start..end], " \t\r\n");
                if (isDialogueLine(line)) {
                    // Append to output
                    const space_needed = line.len + 1; // +1 for space separator
                    if (pos + space_needed < 4096) {
                        if (pos > 0) {
                            out[pos] = ' ';
                            pos += 1;
                        }
                        @memcpy(out[pos .. pos + line.len], line);
                        pos += line.len;
                    }
                }
            }
            line_start = i + 1;
        }
    }

    return pos;
}

/// Determine if an OCR text line is likely speech bubble dialogue (not SFX/credits/noise).
fn isDialogueLine(line: []const u8) bool {
    if (line.len < 2) return false;

    // Skip bare numbers (page numbers)
    var all_digits = true;
    for (line) |c| {
        if (!std.ascii.isDigit(c) and c != ' ' and c != '-' and c != '.') {
            all_digits = false;
            break;
        }
    }
    if (all_digits) return false;

    // Skip website/credit markers
    const noise_markers = [_][]const u8{
        "http",      ".com",          ".net",             ".org",             "www.",
        "©",
        "copyright", "readallcomics", "readcomicsonline", "chapter",          "vol.",
        "volume",    "issue",         "next chapter",     "previous chapter", "bookmark",
        "comment",   "loading",
    };
    var lower_buf: [256]u8 = undefined;
    const lower_len = @min(line.len, 255);
    for (0..lower_len) |i| lower_buf[i] = std.ascii.toLower(line[i]);
    const lower = lower_buf[0..lower_len];

    for (noise_markers) |marker| {
        if (std.mem.indexOf(u8, lower, marker) != null) return false;
    }

    // Count properties
    var upper_count: usize = 0;
    var lower_count: usize = 0;
    var alpha_count: usize = 0;
    var word_count: usize = 1;
    var prev_space = false;

    for (line) |c| {
        if (std.ascii.isUpper(c)) {
            upper_count += 1;
            alpha_count += 1;
        } else if (std.ascii.isLower(c)) {
            lower_count += 1;
            alpha_count += 1;
        }

        if (c == ' ') {
            if (!prev_space) word_count += 1;
            prev_space = true;
        } else {
            prev_space = false;
        }
    }

    if (alpha_count == 0) return false;

    // Single-word ALL-CAPS with 2-8 chars = SFX (BOOM, CRASH, WHAM, THUD, etc.)
    if (word_count == 1 and upper_count == alpha_count and alpha_count >= 2 and alpha_count <= 10) {
        // Common SFX patterns — reject them
        const sfx_patterns = [_][]const u8{
            "BOOM",    "CRASH",  "WHAM",   "THUD",   "BANG",    "CRACK",
            "SPLASH",  "WHOOSH", "SLAM",   "SMASH",  "POW",     "ZAP",
            "THWACK",  "CLANG",  "SNAP",   "CLICK",  "THUMP",   "ROAR",
            "SCREECH", "SWOOSH", "RUMBLE", "CRUNCH", "SHATTER", "KABOOM",
            "BLAM",    "FWOOSH", "KRACK",  "SKREEE",
        };
        for (sfx_patterns) |sfx| {
            if (std.mem.eql(u8, line, sfx)) return false;
        }
        // Other all-caps single words under 5 chars are also likely SFX
        if (alpha_count <= 5) return false;
    }

    // Two-word ALL-CAPS with total < 12 chars: likely SFX too (HA HA, NO NO)
    if (word_count == 2 and upper_count == alpha_count and alpha_count < 12) {
        return false;
    }

    // Multi-word text with mixed case or longer sentences = dialogue
    // ALL-CAPS multi-word is OK if it's 3+ words (dialogue often in caps in comics)
    if (word_count >= 2 and alpha_count >= 4) return true;

    // Single word with lowercase = likely dialogue fragment
    if (lower_count > 0 and alpha_count >= 3) return true;

    return false;
}

/// Background narration: OCR current page → TTS → wait → advance → repeat
fn narrationThread() void {
    // NOTE: `narrating` is read without synchronization — the worst case is
    // one extra loop iteration before we notice cancellation.  Acceptable
    // because the thread performs no destructive writes once cancelled.
    const ai_voice = @import("ai_voice.zig");

    // Ensure TTS server is warmed up (with timeout so we don't block forever)
    ai_voice.ensureTtsServer();

    while (state.app.comic.narrating) {
        const pg = state.app.comic.narrate_page;
        if (pg >= state.app.comic.page_count) {
            // Reached end of comic
            state.app.comic.narrating = false;
            logs.pushLog("info", "comics", "Narration complete (end of issue)", false);
            break;
        }

        // Wait for page image to be downloaded
        var wait: usize = 0;
        while (state.app.comic.page_pixels[pg] == null and wait < 100 and state.app.comic.narrating) : (wait += 1) {
            @import("../core/io_global.zig").sleep(100 * std.time.ns_per_ms);
        }
        if (!state.app.comic.narrating) break;
        if (state.app.comic.page_pixels[pg] == null) {
            // Skip page if still not downloaded
            state.app.comic.narrate_page += 1;
            continue;
        }

        // Update visible page to match narration + trigger scroll
        state.app.comic.current_page = pg;
        state.app.comic.scroll_to_page = true; // Signal render loop to scroll

        // OCR the page
        ocrPage(pg);

        // Get the text and filter to dialogue only
        const text_len = state.app.comic.ocr_lens[pg];
        var had_dialogue = false;

        if (text_len > 0) {
            const text = state.app.comic.ocr_texts[pg][0..text_len];

            // Filter: extract only speech bubble dialogue, skip SFX/credits/noise
            var dialogue_buf: [4096]u8 = undefined;
            const dialogue_len = filterDialogue(text, &dialogue_buf);

            if (dialogue_len > 0) {
                had_dialogue = true;

                // Wait for any existing speech to finish
                while (ai_voice.is_speaking.load(.acquire) and state.app.comic.narrating) {
                    @import("../core/io_global.zig").sleep(50 * std.time.ns_per_ms);
                }
                if (!state.app.comic.narrating) break;

                // Speak the filtered dialogue
                ai_voice.speakResponse(dialogue_buf[0..dialogue_len]);

                // Wait for TTS to finish
                while (ai_voice.is_speaking.load(.acquire) and state.app.comic.narrating) {
                    @import("../core/io_global.zig").sleep(50 * std.time.ns_per_ms);
                }
                if (!state.app.comic.narrating) break;
            }
        }

        // Pause between pages:
        //   - Pages with dialogue: 1 second (TTS already provided viewing time)
        //   - Pages without dialogue: 3 seconds (give user time to read/view)
        const pause_iters: usize = if (had_dialogue) 10 else 30;
        var pause: usize = 0;
        while (pause < pause_iters and state.app.comic.narrating) : (pause += 1) {
            @import("../core/io_global.zig").sleep(100 * std.time.ns_per_ms);
        }

        // Advance to next page
        if (state.app.comic.narrating) {
            state.app.comic.narrate_page += 1;
        }
    }

    state.app.comic.narrating = false;
}

/// True while an ocrCurrentPage worker is running. Lets the re-trigger skip
/// without blocking the UI thread on Thread.join (OCR ML inference is ~seconds).
var ocr_busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Run OCR on current page in background (for "show text" button)
pub fn ocrCurrentPage() void {
    const pg = state.app.comic.current_page;
    if (pg >= state.app.comic.page_count) return;
    if (state.app.comic.ocr_done[pg]) {
        state.app.comic.show_ocr_overlay = !state.app.comic.show_ocr_overlay;
        return;
    }

    // Don't block the UI thread joining a still-running OCR — just skip the
    // re-trigger. (freeComicPages still joins ocr_thread for the UAF guard.)
    if (ocr_busy.load(.acquire)) return;
    // Not busy ⇒ any previous OCR thread has finished; join the handle (instant)
    // to reclaim it before overwriting.
    if (state.app.comic.ocr_thread) |t| t.join();
    state.app.comic.ocr_thread = null;
    ocr_busy.store(true, .release);
    state.app.comic.ocr_thread = @import("../core/workers.zig").spawnLegacy(struct {
        fn run(page: usize) void {
            defer ocr_busy.store(false, .release);
            ocrPage(page);
            state.app.comic.show_ocr_overlay = true;
        }
    }.run, .{pg}) catch blk: {
        ocr_busy.store(false, .release);
        break :blk null;
    };
}
