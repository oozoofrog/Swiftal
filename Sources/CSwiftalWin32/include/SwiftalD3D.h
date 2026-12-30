#pragma once

#ifdef __cplusplus
extern "C" {
#endif

/// One vertex already transformed into homogeneous Direct3D clip space.
/// Color is straight (non-premultiplied) RGBA; u/v address the optional texture.
typedef struct {
    float x, y, z, w;
    float r, g, b, a;
    float u, v;
} SWVertex;

/// Creates a Direct3D 11 renderer bound to an HWND. Tries a hardware device first and
/// falls back to WARP. Returns NULL on failure.
void *swCreateRenderer(void *hwnd);

/// Releases every GPU resource owned by the renderer. NULL is ignored.
void swDestroyRenderer(void *renderer);

/// Resizes the swap chain if needed, binds the back buffer and clears color and depth.
/// Returns 1 when the frame can be drawn, 0 when it must be skipped (zero size, device lost).
int swBeginFrame(void *renderer, int width, int height, float r, float g, float b, float a);

/// Copies the current back buffer into tightly packed BGRA8 rows before presentation.
int swReadFrame(void *renderer, unsigned char *pixels, int width, int height);

/// Presents the frame (vsync).
int swEndFrame(void *renderer);
/// Optional DXGI statistics for the last image actually displayed.
int swDisplayStatistics(void *renderer, unsigned *presents, unsigned *refreshes);

/// Immutable shader bytecode shared across devices. Inputs are normalized
/// R8 / RG8 / RGBA8 planes, sampled linearly with wrap-U and clamp-V at s1.
/// Uniforms are up to 16 float4s at b1. The entry point is psMain.
void *swCompileProgram(const char *source, char *error, int capacity);
void swReleaseProgram(void *program);
int swBindPlane(void *renderer, int slot, unsigned long long token,
                const unsigned char *bytes, int width, int height, int channels);
int swBindProgram(void *renderer, void *program, int inputCount,
                  const void *uniforms, int byteCount);

/// Draws a triangle list (lines == 0) or line list (lines != 0).
/// depth != 0 enables depth test and write. A clip rectangle with non-positive size
/// disables clipping. bgra, when non-NULL, is a tightly packed texWidth x texHeight BGRA8
/// image with straight alpha that is sampled and multiplied by the vertex color.
void swDraw(void *renderer, const SWVertex *vertices, int count, int lines, int depth,
            int clipX, int clipY, int clipWidth, int clipHeight,
            const unsigned char *bgra, int texWidth, int texHeight, int useProgram);

#ifdef __cplusplus
}
#endif
