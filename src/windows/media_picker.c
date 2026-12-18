#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commdlg.h>
#include <ole2.h>

// Called on the picker worker. Return UTF-8 byte count, zero on cancel,
// or -1 on failure. Never hand the player a truncated path.
int opal_pick_media(HWND owner, char *out, int capacity) {
    WCHAR path[2049] = {0};
    OPENFILENAMEW dialog = {0};
    dialog.lStructSize = sizeof(dialog);
    dialog.hwndOwner = owner;
    dialog.lpstrTitle = L"Open Media File";
    dialog.lpstrFilter =
        L"Media files\0*.mp4;*.mkv;*.avi;*.webm;*.mov;*.flv;*.m3u;*.m3u8;*.ts;*.mp3;*.flac;*.wav;*.ogg;*.m4a;*.opus;*.torrent;*.cbz;*.cbr\0"
        L"All files\0*.*\0";
    dialog.lpstrFile = path;
    dialog.nMaxFile = ARRAYSIZE(path);
    dialog.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR |
                   OFN_EXPLORER | OFN_HIDEREADONLY | OFN_DONTADDTORECENT;

    HRESULT hr = OleInitialize(NULL);
    if (FAILED(hr)) return -1;
    int result = 0;
    if (GetOpenFileNameW(&dialog)) {
        result = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path,
                                    lstrlenW(path), out, capacity, NULL, NULL);
        if (!result) result = -1;
    } else if (CommDlgExtendedError()) {
        result = -1;
    }
    OleUninitialize();
    return result;
}
