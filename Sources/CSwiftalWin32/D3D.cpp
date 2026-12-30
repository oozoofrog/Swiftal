// Direct3D 11 backend for Swiftal on Windows.
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <d3dcompiler.h>
#include <stddef.h>
#include <string.h>
#include <new>

#include "SwiftalD3D.h"

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d3dcompiler.lib")

namespace {

template <typename T> void safeRelease(T *&p) {
    if (p) { p->Release(); p = nullptr; }
}

const char *kShaderSource = R"(
cbuffer DrawConstants : register(b0) {
    float4 uvTransform;   // xy = scale, zw = max uv (clamped to the valid sub-rectangle)
    float4 uvMin;         // xy = min uv
};
Texture2D tex0 : register(t0);
SamplerState samp0 : register(s0);

struct VSIn  { float4 pos : POSITION; float4 col : COLOR; float2 uv : TEXCOORD0; };
struct PSIn  { float4 pos : SV_POSITION; float4 col : COLOR; float2 uv : TEXCOORD0; };

PSIn vsMain(VSIn i) {
    PSIn o;
    o.pos = i.pos;
    o.col = i.col;
    o.uv = i.uv;
    return o;
}

float4 psColor(PSIn i) : SV_TARGET {
    return i.col;
}

float4 psTexture(PSIn i) : SV_TARGET {
    float2 uv = clamp(i.uv * uvTransform.xy, uvMin.xy, uvTransform.zw);
    float4 color = tex0.Sample(samp0, uv) * i.col;
    clip(color.a - 0.001);
    return color;
}
)";

struct DrawConstants {
    float uvTransform[4];
    float uvMin[4];
};

constexpr int kPlaneCount = 4;

struct Renderer {
    HWND hwnd = nullptr;
    ID3D11Device *device = nullptr;
    ID3D11DeviceContext *context = nullptr;
    IDXGISwapChain1 *swapChain = nullptr;
    bool flipModel = false;
    ID3D11RenderTargetView *rtv = nullptr;
    ID3D11Texture2D *depthTexture = nullptr;
    ID3D11DepthStencilView *dsv = nullptr;
    int width = 0, height = 0;

    ID3D11VertexShader *vs = nullptr;
    ID3D11PixelShader *psColor = nullptr;
    ID3D11PixelShader *psTexture = nullptr;
    ID3D11InputLayout *layout = nullptr;
    ID3D11Buffer *constants = nullptr;

    ID3D11Buffer *vertexBuffer = nullptr;
    UINT vertexCapacity = 0;  // in vertices
    UINT vertexOffset = 0;    // in vertices, ring position

    ID3D11Texture2D *texture = nullptr;
    ID3D11ShaderResourceView *textureView = nullptr;
    int textureCapW = 0, textureCapH = 0;

    ID3D11BlendState *blend = nullptr;
    ID3D11RasterizerState *raster = nullptr;
    ID3D11DepthStencilState *depthOn = nullptr;
    ID3D11DepthStencilState *depthOff = nullptr;
    ID3D11SamplerState *sampler = nullptr;

    ID3DBlob *code = nullptr;
    ID3D11PixelShader *customPS = nullptr;
    ID3D11Buffer *uniforms = nullptr;
    ID3D11SamplerState *wrapped = nullptr;
    ID3D11ShaderResourceView *planes[kPlaneCount] = {};
    unsigned long long tokens[kPlaneCount] = {};

    bool frameActive = false;
    bool lost = false;
};

void releaseTargets(Renderer *r) {
    if (r->context) r->context->OMSetRenderTargets(0, nullptr, nullptr);
    safeRelease(r->rtv);
    safeRelease(r->dsv);
    safeRelease(r->depthTexture);
}

void releaseAll(Renderer *r) {
    if (r->context) {
        r->context->ClearState();
        r->context->Flush();
    }
    releaseTargets(r);
    safeRelease(r->textureView);
    safeRelease(r->texture);
    safeRelease(r->vertexBuffer);
    for (auto &plane : r->planes) safeRelease(plane);
    safeRelease(r->wrapped);
    safeRelease(r->uniforms);
    safeRelease(r->customPS);
    safeRelease(r->code);
    safeRelease(r->sampler);
    safeRelease(r->depthOff);
    safeRelease(r->depthOn);
    safeRelease(r->raster);
    safeRelease(r->blend);
    safeRelease(r->constants);
    safeRelease(r->layout);
    safeRelease(r->psTexture);
    safeRelease(r->psColor);
    safeRelease(r->vs);
    safeRelease(r->swapChain);
    safeRelease(r->context);
    safeRelease(r->device);
}

bool createDevice(Renderer *r) {
    const D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0,
    };
    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
#if defined(_DEBUG) && defined(SWIFTAL_D3D_DEBUG)
    flags |= D3D11_CREATE_DEVICE_DEBUG;
#endif
    const D3D_DRIVER_TYPE drivers[] = { D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP };
    for (D3D_DRIVER_TYPE driver : drivers) {
        D3D_FEATURE_LEVEL got;
        HRESULT hr = D3D11CreateDevice(nullptr, driver, nullptr, flags, levels,
                                       (UINT)(sizeof(levels) / sizeof(levels[0])),
                                       D3D11_SDK_VERSION, &r->device, &got, &r->context);
        if (hr == E_INVALIDARG) {
            // Runtimes without 11.1 reject the list; retry without it.
            hr = D3D11CreateDevice(nullptr, driver, nullptr, flags, levels + 1,
                                   (UINT)(sizeof(levels) / sizeof(levels[0])) - 1,
                                   D3D11_SDK_VERSION, &r->device, &got, &r->context);
        }
        if (SUCCEEDED(hr)) return true;
    }
    return false;
}

bool createSwapChain(Renderer *r) {
    IDXGIDevice *dxgiDevice = nullptr;
    IDXGIAdapter *adapter = nullptr;
    IDXGIFactory2 *factory = nullptr;
    bool ok = false;
    if (SUCCEEDED(r->device->QueryInterface(__uuidof(IDXGIDevice), (void **)&dxgiDevice)) &&
        SUCCEEDED(dxgiDevice->GetAdapter(&adapter)) &&
        SUCCEEDED(adapter->GetParent(__uuidof(IDXGIFactory2), (void **)&factory))) {
        RECT rc;
        GetClientRect(r->hwnd, &rc);
        DXGI_SWAP_CHAIN_DESC1 desc = {};
        desc.Width = (UINT)(rc.right - rc.left > 0 ? rc.right - rc.left : 1);
        desc.Height = (UINT)(rc.bottom - rc.top > 0 ? rc.bottom - rc.top : 1);
        desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 2;
        desc.Scaling = DXGI_SCALING_STRETCH;
        desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
        HRESULT hr = factory->CreateSwapChainForHwnd(r->device, r->hwnd, &desc, nullptr, nullptr,
                                                     &r->swapChain);
        if (SUCCEEDED(hr)) {
            r->flipModel = true;
        } else {
            // Pre-Windows 10 fallback: blt model.
            desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
            desc.BufferCount = 1;
            hr = factory->CreateSwapChainForHwnd(r->device, r->hwnd, &desc, nullptr, nullptr,
                                                 &r->swapChain);
            r->flipModel = false;
        }
        if (SUCCEEDED(hr)) {
            factory->MakeWindowAssociation(r->hwnd, DXGI_MWA_NO_ALT_ENTER);
            r->width = (int)desc.Width;
            r->height = (int)desc.Height;
            ok = true;
        }
    }
    safeRelease(factory);
    safeRelease(adapter);
    safeRelease(dxgiDevice);
    return ok;
}

bool createTargets(Renderer *r) {
    ID3D11Texture2D *back = nullptr;
    if (FAILED(r->swapChain->GetBuffer(0, __uuidof(ID3D11Texture2D), (void **)&back))) return false;
    HRESULT hr = r->device->CreateRenderTargetView(back, nullptr, &r->rtv);
    back->Release();
    if (FAILED(hr)) return false;

    D3D11_TEXTURE2D_DESC dd = {};
    dd.Width = (UINT)r->width;
    dd.Height = (UINT)r->height;
    dd.MipLevels = 1;
    dd.ArraySize = 1;
    dd.Format = DXGI_FORMAT_D24_UNORM_S8_UINT;
    dd.SampleDesc.Count = 1;
    dd.Usage = D3D11_USAGE_DEFAULT;
    dd.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    if (FAILED(r->device->CreateTexture2D(&dd, nullptr, &r->depthTexture))) return false;
    if (FAILED(r->device->CreateDepthStencilView(r->depthTexture, nullptr, &r->dsv))) return false;
    return true;
}

ID3DBlob *compile(const char *entry, const char *target) {
    ID3DBlob *code = nullptr, *errors = nullptr;
    HRESULT hr = D3DCompile(kShaderSource, strlen(kShaderSource), "SwiftalD3D", nullptr, nullptr,
                            entry, target, D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &code, &errors);
    if (errors) {
        if (FAILED(hr)) OutputDebugStringA((const char *)errors->GetBufferPointer());
        errors->Release();
    }
    if (FAILED(hr)) { safeRelease(code); return nullptr; }
    return code;
}

bool createPipeline(Renderer *r) {
    // Shader model 4.0 runs on every feature level we accept (10_0+).
    ID3DBlob *vsCode = compile("vsMain", "vs_4_0");
    ID3DBlob *psColorCode = compile("psColor", "ps_4_0");
    ID3DBlob *psTexCode = compile("psTexture", "ps_4_0");
    bool ok = vsCode && psColorCode && psTexCode;
    if (ok) {
        ok = SUCCEEDED(r->device->CreateVertexShader(vsCode->GetBufferPointer(), vsCode->GetBufferSize(), nullptr, &r->vs)) &&
             SUCCEEDED(r->device->CreatePixelShader(psColorCode->GetBufferPointer(), psColorCode->GetBufferSize(), nullptr, &r->psColor)) &&
             SUCCEEDED(r->device->CreatePixelShader(psTexCode->GetBufferPointer(), psTexCode->GetBufferSize(), nullptr, &r->psTexture));
    }
    if (ok) {
        const D3D11_INPUT_ELEMENT_DESC elements[] = {
            { "POSITION", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(SWVertex, x), D3D11_INPUT_PER_VERTEX_DATA, 0 },
            { "COLOR",    0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(SWVertex, r), D3D11_INPUT_PER_VERTEX_DATA, 0 },
            { "TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT,       0, offsetof(SWVertex, u), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        };
        ok = SUCCEEDED(r->device->CreateInputLayout(elements, 3, vsCode->GetBufferPointer(),
                                                    vsCode->GetBufferSize(), &r->layout));
    }
    safeRelease(vsCode);
    safeRelease(psColorCode);
    safeRelease(psTexCode);
    if (!ok) return false;

    D3D11_BUFFER_DESC cb = {};
    cb.ByteWidth = sizeof(DrawConstants);
    cb.Usage = D3D11_USAGE_DYNAMIC;
    cb.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    cb.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(r->device->CreateBuffer(&cb, nullptr, &r->constants))) return false;

    D3D11_BLEND_DESC bd = {};
    D3D11_RENDER_TARGET_BLEND_DESC &rt = bd.RenderTarget[0];
    rt.BlendEnable = TRUE;
    rt.SrcBlend = D3D11_BLEND_SRC_ALPHA;
    rt.DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    rt.BlendOp = D3D11_BLEND_OP_ADD;
    rt.SrcBlendAlpha = D3D11_BLEND_ONE;
    rt.DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    rt.BlendOpAlpha = D3D11_BLEND_OP_ADD;
    rt.RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    if (FAILED(r->device->CreateBlendState(&bd, &r->blend))) return false;

    D3D11_RASTERIZER_DESC rd = {};
    rd.FillMode = D3D11_FILL_SOLID;
    rd.CullMode = D3D11_CULL_NONE;
    rd.DepthClipEnable = TRUE;
    rd.ScissorEnable = TRUE;
    if (FAILED(r->device->CreateRasterizerState(&rd, &r->raster))) return false;

    D3D11_DEPTH_STENCIL_DESC ds = {};
    ds.DepthEnable = TRUE;
    ds.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
    ds.DepthFunc = D3D11_COMPARISON_LESS_EQUAL;
    if (FAILED(r->device->CreateDepthStencilState(&ds, &r->depthOn))) return false;
    ds.DepthEnable = FALSE;
    ds.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
    ds.DepthFunc = D3D11_COMPARISON_ALWAYS;
    if (FAILED(r->device->CreateDepthStencilState(&ds, &r->depthOff))) return false;

    D3D11_SAMPLER_DESC sd = {};
    sd.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sd.AddressU = sd.AddressV = sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sd.ComparisonFunc = D3D11_COMPARISON_NEVER;
    sd.MaxLOD = D3D11_FLOAT32_MAX;
    if (FAILED(r->device->CreateSamplerState(&sd, &r->sampler))) return false;
    sd.AddressU = D3D11_TEXTURE_ADDRESS_WRAP;
    if (FAILED(r->device->CreateSamplerState(&sd, &r->wrapped))) return false;
    return true;
}

bool ensureVertexCapacity(Renderer *r, UINT count) {
    if (r->vertexBuffer && count <= r->vertexCapacity) return true;
    UINT capacity = r->vertexCapacity ? r->vertexCapacity : 4096;
    while (capacity < count) capacity *= 2;
    safeRelease(r->vertexBuffer);
    D3D11_BUFFER_DESC desc = {};
    desc.ByteWidth = capacity * (UINT)sizeof(SWVertex);
    desc.Usage = D3D11_USAGE_DYNAMIC;
    desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(r->device->CreateBuffer(&desc, nullptr, &r->vertexBuffer))) {
        r->vertexCapacity = 0;
        return false;
    }
    r->vertexCapacity = capacity;
    r->vertexOffset = 0;
    return true;
}

bool ensureTexture(Renderer *r, int w, int h) {
    if (r->texture && w <= r->textureCapW && h <= r->textureCapH) return true;
    int cw = r->textureCapW > 0 ? r->textureCapW : 256;
    int ch = r->textureCapH > 0 ? r->textureCapH : 256;
    while (cw < w) cw *= 2;
    while (ch < h) ch *= 2;
    const int maxDim = D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION;  // 16384 (8192 on 10_x, checked by create)
    if (cw > maxDim) cw = maxDim;
    if (ch > maxDim) ch = maxDim;
    if (w > cw || h > ch) return false;
    safeRelease(r->textureView);
    safeRelease(r->texture);
    D3D11_TEXTURE2D_DESC desc = {};
    desc.Width = (UINT)cw;
    desc.Height = (UINT)ch;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(r->device->CreateTexture2D(&desc, nullptr, &r->texture)) ||
        FAILED(r->device->CreateShaderResourceView(r->texture, nullptr, &r->textureView))) {
        safeRelease(r->textureView);
        safeRelease(r->texture);
        r->textureCapW = r->textureCapH = 0;
        return false;
    }
    r->textureCapW = cw;
    r->textureCapH = ch;
    return true;
}

bool isDeviceLost(HRESULT hr) {
    return hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET ||
           hr == DXGI_ERROR_DRIVER_INTERNAL_ERROR;
}

bool initialize(Renderer *r) {
    return createDevice(r) && createSwapChain(r) && createTargets(r) && createPipeline(r);
}

}  // namespace

extern "C" void *swCreateRenderer(void *hwnd) {
    if (!hwnd || !IsWindow((HWND)hwnd)) return nullptr;
    Renderer *r = new (std::nothrow) Renderer();
    if (!r) return nullptr;
    r->hwnd = (HWND)hwnd;
    if (!initialize(r)) {
        releaseAll(r);
        delete r;
        return nullptr;
    }
    return r;
}

extern "C" void swDestroyRenderer(void *renderer) {
    Renderer *r = (Renderer *)renderer;
    if (!r) return;
    releaseAll(r);
    delete r;
}

extern "C" int swBeginFrame(void *renderer, int width, int height, float red, float green,
                            float blue, float alpha) {
    Renderer *r = (Renderer *)renderer;
    if (!r) return 0;
    r->frameActive = false;
    if (width <= 0 || height <= 0) return 0;

    if (r->lost) {
        // Recreate everything after device removal.
        releaseAll(r);
        r->textureCapW = r->textureCapH = 0;
        r->vertexCapacity = r->vertexOffset = 0;
        if (!initialize(r)) { releaseAll(r); return 0; }
        r->lost = false;
    }

    if (width != r->width || height != r->height) {
        releaseTargets(r);
        HRESULT hr = r->swapChain->ResizeBuffers(0, (UINT)width, (UINT)height,
                                                 DXGI_FORMAT_UNKNOWN, 0);
        if (FAILED(hr)) {
            if (isDeviceLost(hr)) r->lost = true;
            return 0;
        }
        r->width = width;
        r->height = height;
        if (!createTargets(r)) { releaseTargets(r); r->width = r->height = 0; return 0; }
    }
    if (!r->rtv || !r->dsv) {
        if (!createTargets(r)) { releaseTargets(r); return 0; }
    }

    ID3D11DeviceContext *c = r->context;
    c->OMSetRenderTargets(1, &r->rtv, r->dsv);
    const float clear[4] = { red, green, blue, alpha };
    c->ClearRenderTargetView(r->rtv, clear);
    c->ClearDepthStencilView(r->dsv, D3D11_CLEAR_DEPTH | D3D11_CLEAR_STENCIL, 1.0f, 0);

    D3D11_VIEWPORT vp = {};
    vp.Width = (float)r->width;
    vp.Height = (float)r->height;
    vp.MinDepth = 0.0f;
    vp.MaxDepth = 1.0f;
    c->RSSetViewports(1, &vp);
    c->RSSetState(r->raster);
    const float blendFactor[4] = { 0, 0, 0, 0 };
    c->OMSetBlendState(r->blend, blendFactor, 0xffffffff);
    c->IASetInputLayout(r->layout);
    c->VSSetShader(r->vs, nullptr, 0);
    c->PSSetConstantBuffers(0, 1, &r->constants);
    c->PSSetSamplers(0, 1, &r->sampler);
    r->frameActive = true;
    return 1;
}

extern "C" int swReadFrame(void *renderer, unsigned char *pixels, int width, int height) {
    Renderer *r = (Renderer *)renderer;
    if (!r || !r->frameActive || !pixels || width != r->width || height != r->height) return 0;
    ID3D11Texture2D *back = nullptr;
    if (FAILED(r->swapChain->GetBuffer(0, IID_PPV_ARGS(&back)))) return 0;
    D3D11_TEXTURE2D_DESC desc;
    back->GetDesc(&desc);
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = desc.MiscFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Texture2D *copy = nullptr;
    HRESULT hr = r->device->CreateTexture2D(&desc, nullptr, &copy);
    if (SUCCEEDED(hr)) {
        r->context->CopyResource(copy, back);
        D3D11_MAPPED_SUBRESOURCE mapped;
        hr = r->context->Map(copy, 0, D3D11_MAP_READ, 0, &mapped);
        if (SUCCEEDED(hr)) {
            for (int y = 0; y < height; ++y)
                memcpy(pixels + y * width * 4, (const BYTE *)mapped.pData + y * mapped.RowPitch, width * 4);
            r->context->Unmap(copy, 0);
        }
        copy->Release();
    }
    back->Release();
    return SUCCEEDED(hr);
}

extern "C" int swEndFrame(void *renderer) {
    Renderer *r = (Renderer *)renderer;
    if (!r || !r->frameActive) return 0;
    r->frameActive = false;
    HRESULT hr = r->swapChain->Present(1, 0);
    if (isDeviceLost(hr)) r->lost = true;
    // Flip model unbinds the back buffer after Present; rebind happens in swBeginFrame.
    return hr == S_OK;
}

extern "C" int swDisplayStatistics(void *renderer, unsigned *presents, unsigned *refreshes) {
    Renderer *r = (Renderer *)renderer;
    DXGI_FRAME_STATISTICS stats = {};
    if (!r || !presents || !refreshes || !r->swapChain ||
        FAILED(r->swapChain->GetFrameStatistics(&stats))) return 0;
    *presents = stats.PresentCount;
    *refreshes = stats.PresentRefreshCount;
    return stats.PresentCount > 0;
}

extern "C" void *swCompileProgram(const char *source, char *error, int capacity) {
    if (!source) return nullptr;
    ID3DBlob *bytecode = nullptr, *errors = nullptr;
    HRESULT hr = D3DCompile(source, strlen(source), "SwiftalPixelProgram", nullptr, nullptr,
                            "psMain", "ps_4_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &bytecode, &errors);
    if (FAILED(hr) && errors && error && capacity > 0) {
        size_t n = errors->GetBufferSize();
        if (n >= (size_t)capacity) n = (size_t)capacity - 1;
        memcpy(error, errors->GetBufferPointer(), n);
        error[n] = 0;
    }
    safeRelease(errors);
    if (FAILED(hr)) safeRelease(bytecode);
    return bytecode;
}

extern "C" void swReleaseProgram(void *program) {
    if (program) ((ID3DBlob *)program)->Release();
}

extern "C" int swBindPlane(void *renderer, int slot, unsigned long long token,
                            const unsigned char *bytes, int width, int height, int channels) {
    Renderer *r = (Renderer *)renderer;
    if (!r || !r->frameActive || slot < 0 || slot >= kPlaneCount || !token || !bytes ||
        width < 1 || height < 1 || width > 16384 || height > 16384) return 0;
    if (r->planes[slot] && r->tokens[slot] == token) return 1;
    D3D11_TEXTURE2D_DESC d = {};
    switch (channels) {
        case 1: d.Format = DXGI_FORMAT_R8_UNORM; break;
        case 2: d.Format = DXGI_FORMAT_R8G8_UNORM; break;
        case 4: d.Format = DXGI_FORMAT_R8G8B8A8_UNORM; break;
        default: return 0;
    }
    d.Width = width;
    d.Height = height;
    d.MipLevels = d.ArraySize = d.SampleDesc.Count = 1;
    d.Usage = D3D11_USAGE_IMMUTABLE;
    d.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA data = { bytes, (UINT)(width*channels), 0 };
    ID3D11Texture2D *texture = nullptr;
    ID3D11ShaderResourceView *view = nullptr;
    HRESULT hr = r->device->CreateTexture2D(&d, &data, &texture);
    if (SUCCEEDED(hr)) hr = r->device->CreateShaderResourceView(texture, nullptr, &view);
    safeRelease(texture);
    if (FAILED(hr)) return 0;
    safeRelease(r->planes[slot]);
    r->planes[slot] = view;
    r->tokens[slot] = token;
    return 1;
}

extern "C" int swBindProgram(void *renderer, void *program, int inputCount,
                              const void *uniforms, int byteCount) {
    Renderer *r = (Renderer *)renderer;
    if (!r || !r->frameActive || !program || inputCount < 0 || inputCount > kPlaneCount ||
        !uniforms || byteCount <= 0 || byteCount > 256 || (byteCount % 16)) return 0;
    ID3DBlob *code = (ID3DBlob *)program;
    if (r->code != code) {
        ID3D11PixelShader *shader = nullptr;
        if (FAILED(r->device->CreatePixelShader(code->GetBufferPointer(), code->GetBufferSize(),
                                               nullptr, &shader))) return 0;
        safeRelease(r->customPS);
        safeRelease(r->code);
        r->customPS = shader;
        code->AddRef();
        r->code = code;
    }
    if (!r->uniforms) {
        D3D11_BUFFER_DESC d = {};
        d.ByteWidth = 256;
        d.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
        d.Usage = D3D11_USAGE_DYNAMIC;
        d.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
        if (FAILED(r->device->CreateBuffer(&d, nullptr, &r->uniforms))) return 0;
    }
    D3D11_MAPPED_SUBRESOURCE m;
    auto context = r->context;
    if (FAILED(context->Map(r->uniforms, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) return 0;
    memset(m.pData, 0, 256);
    memcpy(m.pData, uniforms, byteCount);
    context->Unmap(r->uniforms, 0);
    context->PSSetConstantBuffers(1, 1, &r->uniforms);
    context->PSSetSamplers(1, 1, &r->wrapped);
    context->PSSetShaderResources(0, inputCount, r->planes);
    context->PSSetShader(r->customPS, nullptr, 0);
    return 1;
}

extern "C" void swDraw(void *renderer, const SWVertex *vertices, int count, int lines, int depth,
                       int clipX, int clipY, int clipWidth, int clipHeight,
                       const unsigned char *bgra, int texWidth, int texHeight, int useProgram) {
    Renderer *r = (Renderer *)renderer;
    if (!r || !r->frameActive || !vertices || count <= 0) return;
    const int unit = lines ? 2 : 3;
    count -= count % unit;
    if (count <= 0) return;
    ID3D11DeviceContext *c = r->context;

    // Scissor.
    D3D11_RECT scissor;
    if (clipWidth > 0 && clipHeight > 0) {
        LONG x0 = clipX < 0 ? 0 : clipX;
        LONG y0 = clipY < 0 ? 0 : clipY;
        LONG x1 = clipX + clipWidth;
        LONG y1 = clipY + clipHeight;
        if (x1 > r->width) x1 = r->width;
        if (y1 > r->height) y1 = r->height;
        if (x1 <= x0 || y1 <= y0) return;
        scissor = { x0, y0, x1, y1 };
    } else {
        scissor = { 0, 0, r->width, r->height };
    }
    c->RSSetScissorRects(1, &scissor);

    // Texture.
    bool textured = bgra && texWidth > 0 && texHeight > 0;
    if (textured) {
        if (!ensureTexture(r, texWidth, texHeight)) return;
        D3D11_BOX box = { 0, 0, 0, (UINT)texWidth, (UINT)texHeight, 1 };
        c->UpdateSubresource(r->texture, 0, &box, bgra, (UINT)texWidth * 4,
                             (UINT)texWidth * (UINT)texHeight * 4);
        D3D11_MAPPED_SUBRESOURCE mapped;
        if (FAILED(c->Map(r->constants, 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped))) return;
        DrawConstants *k = (DrawConstants *)mapped.pData;
        const float cw = (float)r->textureCapW, ch = (float)r->textureCapH;
        k->uvTransform[0] = (float)texWidth / cw;
        k->uvTransform[1] = (float)texHeight / ch;
        k->uvTransform[2] = ((float)texWidth - 0.5f) / cw;
        k->uvTransform[3] = ((float)texHeight - 0.5f) / ch;
        k->uvMin[0] = 0.5f / cw;
        k->uvMin[1] = 0.5f / ch;
        k->uvMin[2] = k->uvMin[3] = 0.0f;
        c->Unmap(r->constants, 0);
        c->PSSetShader(r->psTexture, nullptr, 0);
        c->PSSetShaderResources(0, 1, &r->textureView);
    } else if (!useProgram) {
        c->PSSetShader(r->psColor, nullptr, 0);
    }

    // Vertices: ring buffer with NO_OVERWRITE, DISCARD on wrap.
    UINT n = (UINT)count;
    if (!ensureVertexCapacity(r, n)) return;
    D3D11_MAP mapType = D3D11_MAP_WRITE_NO_OVERWRITE;
    if (r->vertexOffset + n > r->vertexCapacity) {
        r->vertexOffset = 0;
        mapType = D3D11_MAP_WRITE_DISCARD;
    }
    if (r->vertexOffset == 0) mapType = D3D11_MAP_WRITE_DISCARD;
    D3D11_MAPPED_SUBRESOURCE vm;
    HRESULT hr = c->Map(r->vertexBuffer, 0, mapType, 0, &vm);
    if (FAILED(hr)) {
        if (isDeviceLost(hr)) r->lost = true;
        return;
    }
    memcpy((SWVertex *)vm.pData + r->vertexOffset, vertices, n * sizeof(SWVertex));
    c->Unmap(r->vertexBuffer, 0);

    UINT stride = sizeof(SWVertex), offset = 0;
    c->IASetVertexBuffers(0, 1, &r->vertexBuffer, &stride, &offset);
    c->IASetPrimitiveTopology(lines ? D3D11_PRIMITIVE_TOPOLOGY_LINELIST
                                    : D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    c->OMSetDepthStencilState(depth ? r->depthOn : r->depthOff, 0);
    c->Draw(n, r->vertexOffset);
    r->vertexOffset += n;

    if (textured || useProgram) {
        ID3D11ShaderResourceView *none[kPlaneCount] = {};
        c->PSSetShaderResources(0, useProgram ? kPlaneCount : 1, none);
    }
}
