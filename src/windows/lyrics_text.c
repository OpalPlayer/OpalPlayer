#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <stdlib.h>

/* DrawTextW uses Windows script shaping and font linking. Draw white on
 * black for a grayscale coverage mask, then tint it for DVUI's RGBA atlas. */
void *opal_lyrics_raster(const char *utf8, size_t length, float width,
                        float size, float scale, uint32_t rgb,
                        uint32_t *out_w, uint32_t *out_h) {
    WCHAR text[1024]; /* lyrics_pure.LINE_TEXT_CAP UTF-8 bytes */
    if (!length || length > 1024 || !(width >= 1 && size >= 1 && scale >= 1) ||
        width * scale > 8192 || size * scale > 256) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8,
                                (int)length, text, ARRAYSIZE(text));
    if (n <= 0) return NULL;
    const WCHAR *family = L"Segoe UI";
    for (int i = 0; i < n; ++i) {
        if (text[i] >= 0x0900 && text[i] < 0x0e00) {
            family = L"Nirmala UI";
            break;
        }
    }
    HDC dc = CreateCompatibleDC(NULL);
    if (!dc) return NULL;
    HFONT font = CreateFontW(-(int)(size * scale + .5f), 0, 0, 0, FW_NORMAL,
        FALSE, FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        ANTIALIASED_QUALITY, DEFAULT_PITCH, family);
    HBITMAP bitmap = NULL;
    uint8_t *result = NULL;
    if (!font || !SelectObject(dc, font)) goto done;
    int w = (int)(width * scale);
    RECT bounds = {0, 0, w, 0};
    UINT flags = DT_WORDBREAK | DT_NOPREFIX | DT_EDITCONTROL;
    int h = DrawTextW(dc, text, n, &bounds, flags | DT_CALCRECT);
    if (h <= 0 || h > 4096 || w * h > 4194304) goto done;
    BITMAPINFO info = {0};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = w;
    info.bmiHeader.biHeight = -h;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    void *bits = NULL;
    bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    if (!bitmap || !SelectObject(dc, bitmap)) goto done;
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(255, 255, 255));
    bounds.right = w;
    bounds.bottom = h;
    ZeroMemory(bits, w * h * 4);
    if (!DrawTextW(dc, text, n, &bounds, flags)) goto done;
    GdiFlush();
    result = malloc(w * h * 4);
    if (!result) goto done;
    for (int i = 0; i < w * h * 4; i += 4) {
        unsigned a = ((uint8_t *)bits)[i + 1];
        result[i] = ((rgb >> 16) & 255) * a / 255;
        result[i + 1] = ((rgb >> 8) & 255) * a / 255;
        result[i + 2] = (rgb & 255) * a / 255;
        result[i + 3] = a;
    }
    *out_w = w;
    *out_h = h;
done:
    DeleteDC(dc);
    if (bitmap) DeleteObject(bitmap);
    if (font) DeleteObject(font);
    return result;
}

void opal_lyrics_raster_free(void *pixels) { free(pixels); }
