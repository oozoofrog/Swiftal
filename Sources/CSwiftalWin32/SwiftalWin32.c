#include "SwiftalWin32.h"
#include <windows.h>

SWSize swText(uint8_t *mask, SWSize size, SWFont font, const uint16_t *text, int count,
              int alignment, int limit, int truncate) {
    HDC dc = CreateCompatibleDC(NULL);
    if (!dc) return (SWSize){0};
    HFONT face = CreateFontW(-font.size, 0, 0, 0, font.weight, font.italic, 0, 0,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
        DEFAULT_PITCH, font.family);
    HGDIOBJ oldFont = SelectObject(dc, face);
    SetTextCharacterExtra(dc, font.tracking);
    TEXTMETRICW metrics = {0};
    GetTextMetricsW(dc, &metrics);
    RECT rect = {0, 0, size.width, size.height};
    UINT flags = DT_NOPREFIX | (limit == 1 ? DT_SINGLELINE : DT_WORDBREAK);
    if (!mask) {
        DrawTextW(dc, text, count, &rect, flags | DT_CALCRECT);
        size.width = min(size.width, rect.right);
        size.height = max(metrics.tmHeight, rect.bottom);
        if (limit > 0) size.height = min(size.height, (int64_t)limit * metrics.tmHeight);
    } else {
        BITMAPINFO info = {0};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = size.width;
        info.bmiHeader.biHeight = -size.height;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        void *pixels = NULL;
        HBITMAP bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &pixels, NULL, 0);
        if (bitmap) {
            HGDIOBJ oldBitmap = SelectObject(dc, bitmap);
            PatBlt(dc, 0, 0, size.width, size.height, BLACKNESS);
            SetBkMode(dc, TRANSPARENT);
            SetTextColor(dc, RGB(255, 255, 255));
            flags |= alignment == 1 ? DT_CENTER : alignment == 2 ? DT_RIGHT : DT_LEFT;
            if (truncate) flags |= DT_END_ELLIPSIS;
            DrawTextW(dc, text, count, &rect, flags);
            GdiFlush();
            for (int i = 0; i < size.width * size.height; ++i) {
                mask[4*i] = mask[4*i+1] = mask[4*i+2] = 255;
                mask[4*i+3] = ((uint8_t *)pixels)[4*i+1];
            }
            SelectObject(dc, oldBitmap);
            DeleteObject(bitmap);
        }
    }
    SelectObject(dc, oldFont);
    DeleteObject(face);
    DeleteDC(dc);
    return size;
}

#include "SwiftalD3D.h"
#include <windowsx.h>

typedef struct {
    void *context;
    void *renderer;
    SWCallback callback;
    int running, hz;
} SWWindow;

enum { SW_ANIMATE = WM_APP+1 };

static LRESULT CALLBACK windowProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    SWWindow *window = (SWWindow *)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if (!window) return DefWindowProcW(hwnd, msg, wp, lp);
    int x = GET_X_LPARAM(lp), y = GET_Y_LPARAM(lp);
    SWEvent event;
    int value = 0;
    switch (msg) {
    case WM_CLOSE:
        window->running = 0;
        return 0;
    case WM_ERASEBKGND:
        return 1;
    case SW_ANIMATE:
    case WM_TIMER:
    case WM_PAINT: {
        RECT rect;
        GetClientRect(hwnd, &rect);
        if (msg == WM_PAINT) ValidateRect(hwnd, NULL);
        if (rect.right && rect.bottom && !IsIconic(hwnd)) {
            int hz = window->callback(window->context, window->renderer, msg == WM_PAINT ? SW_PAINT : SW_TICK,
                                      rect.right, rect.bottom, 0);
            if (hz < 0) window->running = 0;
            window->hz = min(240, max(0, hz));
        } else window->hz = 0;
        return 0;
    }
    case WM_LBUTTONDOWN:
        SetCapture(hwnd);
        event = SW_DOWN;
        break;
    case WM_LBUTTONUP:
        window->callback(window->context, window->renderer, SW_UP, x, y, 0);
        if (GetCapture() == hwnd) ReleaseCapture();
        return 0;
    case WM_CAPTURECHANGED: event = SW_CANCEL; break;
    case WM_RBUTTONUP: event = SW_RIGHT; break;
    case WM_MOUSEMOVE: {
        TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, hwnd, 0};
        TrackMouseEvent(&track);
        event = GetCapture() == hwnd ? SW_DRAG : SW_HOVER;
        break;
    }
    case WM_MOUSELEAVE: event = SW_LEAVE; break;
    case WM_MOUSEWHEEL: {
        POINT point = {x, y};
        ScreenToClient(hwnd, &point);
        x = point.x;
        y = point.y;
        value = GET_WHEEL_DELTA_WPARAM(wp);
        event = SW_WHEEL;
        break;
    }
    case WM_KEYDOWN:
        event = SW_KEY;
        value = wp == VK_TAB && GetKeyState(VK_SHIFT) < 0 ? -VK_TAB : (int)wp;
        break;
    default: return DefWindowProcW(hwnd, msg, wp, lp);
    }
    window->callback(window->context, window->renderer, event, x, y, value);
    return 0;
}

int swRunWindow(const uint16_t *title, int width, int height, int singleFrame,
                void *context, SWCallback callback) {
    WNDCLASSW wc = {0};
    wc.lpfnWndProc = windowProc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hCursor = LoadCursorW(NULL, MAKEINTRESOURCEW(32512));
    wc.lpszClassName = L"SwiftalD3D11Window";
    if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return 0;
    RECT bounds = {0, 0, width, height};
    AdjustWindowRect(&bounds, WS_OVERLAPPEDWINDOW, FALSE);
    HWND hwnd = CreateWindowW(wc.lpszClassName, title, WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT, CW_USEDEFAULT, bounds.right - bounds.left, bounds.bottom - bounds.top,
        NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) return 0;
    SWWindow window = {context, swCreateRenderer(hwnd), callback, 1, 0};
    int success = window.renderer != NULL;
    if (success && singleFrame) {
        success = callback(context, window.renderer, SW_PAINT, width, height, 0);
    } else if (success) {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)&window);
        SetTimer(hwnd, 1, 16, NULL);
        ShowWindow(hwnd, SW_SHOW);
        // Ordinary windows retain the idle timer. Animation can request a
        // precise cadence without changing the system-wide timer resolution.
        // Absolute QPC deadlines avoid accumulating the time spent drawing.
        LARGE_INTEGER frequency, now;
        QueryPerformanceFrequency(&frequency);
        HANDLE timer = CreateWaitableTimerExW(NULL, NULL, 0x00000002 /* high resolution */,
                                              TIMER_MODIFY_STATE | SYNCHRONIZE);
        if (!timer) timer = CreateWaitableTimerW(NULL, FALSE, NULL);
        LONGLONG next = 0;
        int rate = 0;
        MSG msg;
        while (window.running) {
            if (timer && window.hz > 1 && !IsIconic(hwnd)) {
                QueryPerformanceCounter(&now);
                if (rate != window.hz) {
                    rate = window.hz;
                    next = now.QuadPart + frequency.QuadPart/rate;
                }
                if (now.QuadPart >= next) {
                    const LONGLONG interval = frequency.QuadPart/rate;
                    next += interval;
                    if (next <= now.QuadPart) next = now.QuadPart + interval;
                    SendMessageW(hwnd, SW_ANIMATE, 0, 0);
                    if (!window.running) break;
                } else {
                    LARGE_INTEGER due;
                    due.QuadPart = -1 - ((next-now.QuadPart)*10000000LL)/frequency.QuadPart;
                    if (SetWaitableTimer(timer, &due, 0, NULL, NULL, FALSE)) {
                        MsgWaitForMultipleObjectsEx(1, &timer, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
                    } else {
                        CloseHandle(timer);
                        timer = NULL;
                    }
                }
                if (!PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) continue;
                if (msg.message == WM_QUIT) { PostQuitMessage((int)msg.wParam); break; }
                if (msg.hwnd == hwnd && msg.message == WM_TIMER && window.hz > 1) continue;
            } else {
                rate = 0;
                int result = GetMessageW(&msg, NULL, 0, 0);
                if (result <= 0) {
                    if (result == 0) PostQuitMessage((int)msg.wParam);
                    else success = 0;
                    break;
                }
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (timer) CloseHandle(timer);
        KillTimer(hwnd, 1);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
    }
    swDestroyRenderer(window.renderer);
    DestroyWindow(hwnd);
    return success;
}
