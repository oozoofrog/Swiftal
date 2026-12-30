#pragma once
#include <stdint.h>

typedef struct { int width, height; } SWSize;
typedef struct {
    const uint16_t *family;
    int size, weight, italic, tracking;
} SWFont;

// A null mask requests measurement only. Otherwise supply width * height * 4 bytes.
SWSize swText(uint8_t *mask, SWSize size, SWFont font, const uint16_t *text, int count,
              int alignment, int limit, int truncate);

typedef enum {
    SW_PAINT, SW_TICK, SW_DOWN, SW_DRAG, SW_UP, SW_CANCEL, SW_HOVER, SW_LEAVE,
    SW_RIGHT, SW_WHEEL, SW_KEY
} SWEvent;
// For a live SW_PAINT/SW_TICK, return a cadence (2...240 Hz), 0/1 for idle,
// or a negative value to exit cleanly. Single-frame calls return success.
typedef int (*SWCallback)(void *context, void *renderer, SWEvent event, int x, int y, int value);
int swRunWindow(const uint16_t *title, int width, int height, int singleFrame,
                void *context, SWCallback callback);
