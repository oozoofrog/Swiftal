#include <metal_stdlib>
using namespace metal;
// info.x packs kind (bits 0-7), flags (bit 8: linear gradient, bits 9-11: glass profile, bit 12: dark, bit 13: window glass) and the coordinate-space id (bits 16-31).
// A gradient keeps its end colour in `motion` and its angle bits in info.z (both unused without an effect).
struct Instance {
    float4 frame, clip, fill, border, style, params;
    uint4 info;
    float4 motion;
};
static_assert(sizeof(Instance) == 128, "Instance stride must stay 128 bytes");
uint kindOf(Instance s) { return s.info.x & 0xFFu; }
uint spaceOf(Instance s) { return s.info.x >> 16; }
// Per-frame content -> view mapping of every scroll / transform group (index 0 = the view).
// `layer` 0 is the flat 2D projection; k > 0 projects the flat point through SpatialLayer k - 1.
struct Space {
    float4 clip;      // visible region in view points (flat, pre-projection, on 3D layers)
    float2 translate;
    float scale;
    uint layer;
};
static_assert(sizeof(Space) == 32, "Space stride must match SpaceGPU");
// One Surface3D / Viewport3D plane: flat view point (x, y, 0, 1) -> clip space of the whole view.
struct SpatialLayer {
    float4x4 mvp;
    float4 params; // opacity, projected points per flat point, depth brightness, flags (bit 0: depth tested)
};
static_assert(sizeof(SpatialLayer) == 80, "SpatialLayer stride must match SpatialLayerGPU");
struct Uniforms {
    float2 viewport;
    float pixel, flash;
    float2 scale;
    float brightness, alpha;
    float4 beam;
    float2 raster;
    float clock;
    float flatDepth; // 0 in 2D scenes; 1 (far plane, behind opaque meshes) when a depth pass is active
};
static_assert(sizeof(Uniforms) == 64, "Uniforms stride must stay 64 bytes");
struct Presentation {
    float4 state; // epoch, scroll from, scroll to, clock-driven glitch
    float4 scrollTime, crtTime; // start relative to epoch, duration, curve, repeats
    float4 crt; // kind + 1, intensity, seed
};
float progress(float clock, float4 timeline) {
    if (clock < timeline.x) return 0;
    if (timeline.y <= 0) return 1;
    float t = (clock - timeline.x) / timeline.y;
    t = timeline.w > 0 ? fract(t) : saturate(t);
    if (timeline.z == 1) return t*t*(3-2*t);
    if (timeline.z == 2) return 1-(1-t)*(1-t)*(1-t);
    return t;
}
Uniforms envelope(Uniforms u, constant Presentation &a) {
    if (a.crt.x == 1 || a.crt.x == 2) {
        float t = progress(u.clock, a.crtTime);
        if (a.crt.x == 2) t = 1-t;
        float beam = smoothstep(.04f,.34f,t);
        float expand = smoothstep(.3f,.8f,t);
        float glow = saturate(a.crt.y) * smoothstep(0.f,.04f,t);
        float flash = glow * smoothstep(.48f,.76f,t) * (1-smoothstep(.76f,1.f,t));
        u.scale *= float2(beam, expand);
        u.alpha *= smoothstep(.28f,.5f,t);
        u.flash += .65f*flash;
        u.brightness += .4f*flash;
        u.beam = float4(beam, 4, glow*(1-expand), glow*(1-beam));
        u.raster = float2(.4f,.28f)*flash;
    }
    if (a.crt.x == 4) {
        // Impact: one smooth 0.25 s Gaussian phosphor pulse, peak 0.28 (WCAG 2.3.1 single flash).
        float e = u.clock - a.crtTime.x;
        float z = (e - .125f) / .042f;
        float pulse = e >= 0 && e <= .25f ? exp(-.5f*z*z) : 0;
        u.flash += .28f * saturate(a.crt.y) * pulse;
    }
    return u;
}
struct Vertex {
    float4 position [[position]];
    float2 point;   // content space of the primitive's group
    float4 line [[flat]];
    uint index [[flat]];
    float pixel [[flat]]; // one device pixel in content units
};
float2 corner(uint v) { return float2(v & 1, v >> 1); }
float2 spin(float2 p, float4 m, float t) {
    float cycles = m.w + m.z * t;
    float a = 2.f * M_PI_F * (cycles - floor(cycles));
    float c = cos(a), s = sin(a);
    float2 d = p - m.xy;
    return m.xy + float2(d.x * c - d.y * s, d.x * s + d.y * c);
}
float4 project(float2 p, Uniforms u) {
    // Scale in clip space, where the viewport center is the origin.
    float2 ndc = p / u.viewport * float2(2,-2) + float2(-1,1);
    return float4(ndc * u.scale, 0, 1);
}
// Flat spaces keep the exact 2D projection (z = 0 without a depth pass). Spaces on a 3D layer project
// their flat point through the layer; an invisible layer collapses every vertex outside the clip volume.
float4 place(float2 view, Space sp, Uniforms u, constant SpatialLayer *layers) {
    if (sp.layer == 0) {
        float4 p = project(view, u);
        p.z = u.flatDepth;
        return p;
    }
    SpatialLayer layer = layers[sp.layer - 1];
    if (layer.params.x <= .001f) return float4(0, 0, -2, 1);
    float4 clip = layer.mvp * float4(view, 0, 1);
    clip.xy *= u.scale;
    return clip;
}
// One device pixel in content units for anti-aliasing, the layer opacity (`fade`, scales the premultiplied
// color) and its depth brightness (`shade`, RGB only). 3D layers use screen-space derivatives
// (perspective-correct); flat spaces keep the exact per-instance value and `fade == shade == 1`.
float spatialPixel(float px, float2 dx, float2 dy, uint space, constant Space *spaces,
                   constant SpatialLayer *layers, thread float &fade, thread float &shade) {
    fade = 1;
    shade = 1;
    if (space == 0) return px;
    uint layer = spaces[space].layer;
    if (layer == 0) return px;
    fade = saturate(layers[layer - 1].params.x);
    shade = saturate(layers[layer - 1].params.z);
    return max(max(length(dx), length(dy)), 1e-6f);
}
// Depth dimming darkens RGB only, so a recessed stratum never washes out its coverage.
float4 dim(float4 c, float shade) { return float4(c.rgb * shade, c.a); }
float4 phosphor(float4 color, Uniforms u) {
    color.rgb = min(color.rgb * u.brightness + u.flash * color.a, float3(color.a));
    return color * u.alpha;
}
bool outside(float2 p, float4 rect) {
    return any(p < rect.xy) || any(p >= rect.xy + rect.zw);
}
// Maps the space's view-space clip into content space (an axis-aligned scale + translate) and intersects it
// with the primitive's content clip, so one rect test covers both.
float4 contentClip(float4 clip, Space sp) {
    float scale = max(sp.scale, 1e-6f);
    float2 lo = max(clip.xy, (sp.clip.xy - sp.translate) / scale);
    float2 hi = min(clip.xy + clip.zw, (sp.clip.xy + sp.clip.zw - sp.translate) / scale);
    return float4(lo, max(hi - lo, 0.f));
}
vertex Vertex shapeVertex(uint v [[vertex_id]], uint i [[instance_id]],
                   device const Instance *items [[buffer(0)]], constant Uniforms &base [[buffer(1)]],
                   constant Presentation &a [[buffer(3)]], constant Space *spaces [[buffer(4)]],
                   constant SpatialLayer *layers [[buffer(5)]]) {
    Uniforms u = envelope(base,a);
    Instance s = items[i];
    Space sp = spaces[spaceOf(s)];
    uint kind = kindOf(s);
    float px = u.pixel / sp.scale;
    if (sp.layer != 0) px /= max(layers[sp.layer - 1].params.y, 1e-3f);
    float2 lo = s.frame.xy, hi = lo + s.frame.zw;
    float4 seg = s.params;
    float pad = px + 3 * max(0.f,s.style.z);
    if (kind == 4) {
        if (s.motion.z != 0.f || s.motion.w != 0.f) {
            seg.xy = spin(seg.xy, s.motion, u.clock);
            seg.zw = spin(seg.zw, s.motion, u.clock);
        }
        lo = min(seg.xy, seg.zw);
        hi = max(seg.xy, seg.zw);
        pad += s.style.y * .5f;
    }
    if (kind == 6 || kind == 7) pad = 0;
    else if (s.info.y >= 7) pad += 2; // Jittered outlines and bloom tails reach past the frame.
    float2 p = mix(lo-pad,hi+pad,corner(v));
    return {place(p * sp.scale + sp.translate,sp,u,layers),p,seg,i,px};
}
float segment(float2 p, float2 a, float2 b) {
    float2 ab = b-a;
    return length(p-a-ab*saturate(dot(p-a,ab)/max(dot(ab,ab),1e-10f)));
}
float box(float2 q) { return length(max(q,0.f)) + min(max(q.x,q.y),0.f); }
float chamfer(float2 q, float r) {
    // First quadrant, relative to the uncut corner. Project onto each finite edge.
    float plane = max(max(q.x,q.y),(q.x+q.y+r)*.70710678f);
    if (plane <= 0) return plane;
    float sides = min(length(float2(q.x,max(q.y+r,0.f))),
                      length(float2(q.y,max(q.x+r,0.f))));
    return min(sides, segment(q,float2(-r,0),float2(0,-r)));
}
float4 premul(float4 c) { return float4(c.rgb*c.a,c.a); }
float coverage(float d, float px) { return saturate(.5f-d/px); }
float halo(float d, float radius) {
    return radius > 0 ? .55f*exp(-2*max(d,0.f)/radius) : 0;
}
vertex float4 screenVertex(uint v [[vertex_id]]) {
    return float4(corner(v)*2-1,0,1);
}
struct CRTControls {
    float curvature, scanlines, grille, aberration;
    float vignette, bloom, glitch, time;
    float4 tear; // normalized UV min.xy, max.xy; active when z > x
    float strain, fury, blackwall, trail; // trail < 0 encodes Reduce Motion
};
static_assert(sizeof(CRTControls) == 64, "CRTControls must stay 64 inline fragment bytes");
float sq(float x) { return x*x; }
float crtHash(float2 p) {
    float3 q = fract(p.xyx * float3(.1031f, .1030f, .0973f));
    q += dot(q, q.yzx + 33.33f);
    return fract((q.x + q.y) * q.z);
}
fragment float4 crtPostProcess(float4 pixel [[position]], texture2d<float> scene [[texture(0)]],
                               constant CRTControls &controls [[buffer(0)]],
                               constant Uniforms &u [[buffer(2)]],
                               constant Presentation &a [[buffer(3)]]) {
    CRTControls fx = controls;
    bool still = fx.trail < 0;
    if (a.state.w > 0) fx.time += u.clock;
    bool burst = a.crt.x == 3;
    if (burst) {
        float t = progress(u.clock,a.crtTime);
        fx.glitch += a.crt.y * (1-smoothstep(.15f,1.f,t));
        fx.time += u.clock + a.crt.z;
    }
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    float2 texel = 1.f / float2(scene.get_width(), scene.get_height());
    float2 c = pixel.xy * texel * 2 - 1;
    c *= 1 + fx.curvature * dot(c, c);
    if (any(abs(c) > 1.f)) return 0;
    float2 uv = c * .5f + .5f;
    float2 screenUV = uv;
    float g = still ? 0.f : saturate(fx.glitch);
    // A tear rect confines the full glitch to a feathered region. Outside it, the glitch
    // is capped so numeric readouts never shear.
    bool localized = fx.tear.z > fx.tear.x;
    float inside = 0;
    if (localized) {
        float2 m = smoothstep(fx.tear.xy, fx.tear.xy + .015f, uv)
                 * (1 - smoothstep(fx.tear.zw - .015f, fx.tear.zw, uv));
        inside = m.x * m.y;
        g = mix(min(g, .04f), g, inside);
    }
    float3 noise = 0;
    if (g > .001f) {
        float t = floor(fx.time * 24);
        float2 coarse = float2(floor(uv.y * 18), t);
        float2 fine = float2(floor(uv.y * 72), t + 17);
        float tear = step(.62f, crtHash(coarse)) * (crtHash(coarse + 3) - .5f) * .065f
                   + step(.78f, crtHash(fine)) * (crtHash(fine + 5) - .5f) * .022f;
        uv += g * float2(tear + sin(fx.time * 89) * .003f, cos(fx.time * 67) * .002f);
        if (inside > 0) {
            // Relic block-mosh: sparse blocks slide inside the tear rect only.
            float2 block = floor(screenUV * float2(32, 18));
            float pick = step(.84f, crtHash(block + t * .61f));
            uv += inside * g * pick * (float2(crtHash(block + 7), crtHash(block + 13)) - .5f) * float2(.06f, .025f);
        }
        float line = crtHash(float2(floor(pixel.y), t));
        float snow = crtHash(floor(pixel.xy) + t);
        float3 tint = line > .99f ? float3(1) : (line > .98f ? float3(1,1,0) : float3(0,1,1));
        // WCAG 2.3.1: the 24 Hz tinted rows stay at or below 0.05 outside glitch transitions.
        float rows = burst ? g * .7f : min(g * .7f, .05f);
        noise = snow * (g * .055f + step(.965f, line) * tint * rows);
    }
    // Gentle phosphor-cell snap gives discrete CRT pixel tactility while keeping small UI text crisp.
    float2 cell = float2(3.f, 4.f);
    float2 snappedUV = (floor(uv / (texel * cell)) + .5f) * (texel * cell);
    float pixelSnap = saturate(max(fx.scanlines, fx.grille)) * .28f * (1.f - g);
    float2 sampleUV = mix(uv, snappedUV, pixelSnap);
    float4 center = scene.sample(linearClamp, sampleUV);
    if (center.a == 0) return 0;
    float2 ab = float2(fx.aberration * (.35f + length(c)) + .011f * g, 0);
    float4 red = scene.sample(linearClamp, sampleUV + ab);
    float4 blue = scene.sample(linearClamp, sampleUV - ab);
    // Keep coverage from the displaced center. Fade missing channels back to
    // the center color at transparent edges instead of mixing in black.
    float3 rgb = center.rgb / center.a;
    rgb.rb = float2(red.r, blue.b) + rgb.rb * (1 - float2(red.a, blue.a));
    float2 d = texel * 1.5f;
    float3 glow = (scene.sample(linearClamp, sampleUV + float2(d.x,0)).rgb
                 + scene.sample(linearClamp, sampleUV - float2(d.x,0)).rgb
                 + scene.sample(linearClamp, sampleUV + float2(0,d.y)).rgb
                 + scene.sample(linearClamp, sampleUV - float2(0,d.y)).rgb) * .25f;
    rgb += fx.bloom * glow * smoothstep(.24f, .82f, max3(glow.r, glow.g, glow.b)) + noise;
    if (fx.trail > 0) {
        // Sandevistan: three spatial hue taps, no history textures. Only light brighter
        // than this pixel leaves a ghost, so flat backgrounds keep their color.
        float lit = max3(center.r, center.g, center.b);
        float2 stepUV = float2(1, .35f) * texel * (2.f + 6.f * fx.trail);
        const float3 hue[3] = {float3(0,1,1), float3(.2f,1,.35f), float3(1,0,1)};
        const float weight[3] = {.28f, .16f, .08f};
        for (int k = 0; k < 3; ++k) {
            float4 tap = scene.sample(linearClamp, sampleUV - stepUV * float(k + 1));
            rgb += fx.trail * weight[k] * hue[k] * max(0.f, max3(tap.r, tap.g, tap.b) - lit);
        }
    }
    // Energy-preserving phosphor gain so physical mask + scanline trenches stay bright and vivid.
    rgb *= 1.f + .26f * fx.scanlines + .22f * fx.grille;
    // Dynamic electron-beam scanline profile (bright neon expands beam width; dark areas carve deep trenches).
    float luma = dot(saturate(rgb), float3(.299f, .587f, .114f));
    float rowPhase = fract(pixel.y / 4.f);
    float beamDist = abs(rowPhase - .5f) * 2.f;
    float beamWidth = mix(.48f, .86f, luma);
    float scan = mix(1.f - fx.scanlines, 1.f, smoothstep(1.f, beamWidth * .35f, beamDist));
    // Staggered slot-mask RGB phosphor triad bricks (3px RGB subpixels x 4px staggered cells).
    float triad = floor(pixel.x / 3.f);
    uint sub = uint(pixel.x - triad * 3.f) % 3;
    float3 triadMask = float3(sub == 0 ? 1.18f : .62f, sub == 1 ? 1.18f : .62f, sub == 2 ? 1.18f : .62f);
    float slotY = fract((pixel.y + fmod(triad, 2.f) * 2.f) / 4.f);
    float brickGap = smoothstep(0.f, .16f, slotY) * smoothstep(1.f, .82f, slotY);
    float3 mask = mix(float3(1.f), triadMask * mix(.76f, 1.06f, brickGap), fx.grille);
    rgb *= mask * scan * (1 - fx.vignette * dot(c,c) * .5f);
    if (fx.fury > 0) {
        // Fury: peripheral heartbeat, amber to crimson with strain. 154/256 Hz (~0.6 Hz)
        // keeps the phase seamless across the 256 s clock wrap.
        float edge = smoothstep(.55f, 1.f, max(abs(c.x), abs(c.y)));
        float ph = fract(fx.time * .6015625f);
        float hb = still ? 0 : saturate(exp(-sq((ph - .08f) / .045f)) + .65f * exp(-sq((ph - .26f) / .05f)));
        float3 tint = mix(float3(1, .62f, .08f), float3(.86f, .03f, .12f), saturate(fx.strain));
        rgb = mix(rgb, tint, edge * fx.fury * (.18f + .12f * hb));
    }
    float rim = min(screenUV.y, 1 - screenUV.y);
    if (fx.blackwall > 0 && rim < .025f) {
        // Blackwall: crimson/black noise crawling along the top and bottom rim only.
        float crawl = still ? 0 : fx.time;
        float n = .6f * crtHash(float2(floor(pixel.x / 3.f - crawl * 26.f), floor(pixel.y / 2.f)))
                + .4f * crtHash(float2(floor(pixel.x / 7.f + crawl * 11.f), floor(pixel.y / 3.f) + 5.f));
        float depth = 1 - rim / .025f;
        float3 ink = mix(float3(0), float3(.55f, 0, .06f), n);
        rgb = mix(rgb, ink, fx.blackwall * depth * smoothstep(.2f, .8f, n));
    }
    return float4(saturate(rgb) * center.a, center.a);
}

// Compose in viewport points so a collapsed or invisible scene still emits light.
fragment float4 emission(float4 position [[position]], constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]]) {
    Uniforms u = envelope(base,anim);
    float2 p = position.xy*u.pixel-u.viewport*.5f;
    float2 extent = u.viewport*abs(u.scale)*.5f;
    float4 cyan = float4(.208f,.965f,1,1), result = 0;
    if (all(abs(p)<extent)) {
        if (fmod(p.y+extent.y,4.f)<1.f)
            result = float4(.035f,.039f,.082f,1)*saturate(u.raster.x);
        float t = saturate(length(p)/(1.2f*max(extent.x,extent.y)));
        result = mix(result,mix(float4(1),cyan,saturate(2*t)),saturate(u.raster.y)*(1-t));
    }
    float h = max(u.pixel,u.beam.y);
    if (abs(p.x)<u.viewport.x*.5f*u.beam.x) {
        result = mix(result,cyan,saturate(u.beam.z)*saturate(1-abs(p.y)/(3*h)));
        if (abs(p.y)<h*.5f) result = mix(result,float4(1),saturate(u.beam.z));
    }
    float t = saturate((length(p)-h*.5f)/(2.5f*h));
    return mix(result,mix(float4(1),cyan,saturate(2*t)),saturate(u.beam.w)*saturate(2-2*t));
}
float pattern(Instance s, float2 p, float2 size, float clock, float epoch, float px) {
    // Keep the subsecond term out of the large uptime product. Otherwise
    // a continuously running effect loses frame precision after long uptimes.
    float epochs = epoch - float(int(s.info.w) >> 1);
    float local = clock - s.motion.z;
    float cycles = 0;
    if (epochs > 0 || (epochs == 0 && local >= 0)) {
        if (s.motion.w > 0 && epochs*256.f + local >= s.motion.w) {
            cycles = s.motion.w*s.motion.x;
        } else {
            cycles = fract(epochs*fract(256.f*s.motion.x)) + local*s.motion.x;
        }
    }
    float t = fract(cycles+s.motion.y);
    float pitch = s.params.x > 0 ? s.params.x : 14.f;
    float stroke = s.params.y > 0 ? s.params.y : 1.f;
    p -= s.params.zw;
    float2 uv = (p+size)/max(2*size,px);
    switch (s.info.y) {
    case 1: {
        float2 d = abs(fract(p/pitch-t+.5f)-.5f)*pitch;
        return coverage(min(d.x,d.y)-stroke*.5f,px);
    }
    case 2: return exp(-abs(fract(uv.x*.72f+uv.y*.28f-t+.5f)-.5f)*16);
    case 3: return exp(-abs(fract(uv.x-t+.5f)-.5f)*size.x/stroke);
    case 4: return coverage((abs(fract((p.x+p.y)/pitch-t)-.5f)-.25f)*pitch,px);
    case 5: {
        float light = 0;
        for (int i=0;i<10;i++) {
            float h = crtHash(float2(i+1, s.info.z%65521u));
            float life = fract(t+h);
            float angle = 2*M_PI_F*(h+i*.382f);
            float2 velocity = float2(cos(angle),sin(angle)) * size * .95f;
            float2 gravity = float2(0,size.y*.65f);
            float prev = max(0.f,life-.14f);
            float d = segment(p,prev*(velocity+gravity*prev),life*(velocity+gravity*life));
            light = max(light,coverage(d-stroke,px)*(1-life));
        }
        return light;
    }
    default: {
        float angle = fract(atan2(p.y,p.x)/(2*M_PI_F)-t);
        float ring = abs(length(p)-min(size.x,size.y)*.72f);
        return coverage(ring-2*stroke,px)*angle*(.75f+.25f*cos(t*2*M_PI_F));
    }
    }
}
// Additive VFX kinds (info.y >= 7). info.z packs seed (bits 0-15), intensity / 128
// (bits 16-23) and flags (bit 24: frozen at phase for Reduce Motion).
float vh(float a, float b) { return crtHash(float2(a, b)); }
// Premultiplied light whose RGB may exceed alpha, so white-hot cores saturate to pure
// white instead of being clamped by phosphor(). Only the envelope alpha and opacity scale it.
float4 vfxShade(float3 light, float a, float opacity, Uniforms u) {
    float3 rgb = light * u.brightness + u.flash * saturate(a);
    return float4(rgb, saturate(a) * .45f) * (u.alpha * opacity);
}
// False once a one-shot (motion.w > 0) has not started or has expired, so it fades to nothing.
bool vfxClock(Instance s, float clock, float epoch, thread float &cycles, thread float &progress) {
    float epochs = epoch - float(int(s.info.w) >> 1);
    float local = clock - s.motion.z;
    float elapsed = epochs * 256.f + local;
    bool oneShot = s.motion.w > 0;
    if (oneShot && (elapsed < 0 || elapsed > s.motion.w)) return false;
    if ((s.info.z >> 24) & 1u) {
        cycles = s.motion.y;
    } else {
        float c = 0;
        if (epochs > 0 || (epochs == 0 && local >= 0))
            c = fract(epochs * fract(256.f * s.motion.x)) + local * s.motion.x;
        cycles = c + s.motion.y;
    }
    progress = oneShot && !((s.info.z >> 24) & 1u) ? saturate(elapsed / s.motion.w) : fract(cycles);
    return true;
}
// Six-segment midpoint-displaced bolt plus two forks off vertices 2 and 4.
float arcDistance(float2 p, float2 a, float2 b, float step, float seed, thread float &fork) {
    float2 ab = b - a;
    float len = max(length(ab), 1e-3f);
    float2 dir = ab / len, n = float2(-dir.y, dir.x);
    float mid = (vh(step * 7.f + 3.f, seed) - .5f) * .36f * len;
    float2 v[7];
    for (int k = 0; k < 7; ++k) {
        float f = float(k) / 6.f;
        float jitter = (k == 0 || k == 3 || k == 6) ? 0 : (vh(step * 7.f + float(k), seed + 1) - .5f) * .16f * len;
        v[k] = a + ab * f + n * (mid * (1 - abs(f * 2 - 1)) + jitter);
    }
    float d = INFINITY;
    for (int k = 0; k < 6; ++k) d = min(d, segment(p, v[k], v[k + 1]));
    fork = INFINITY;
    for (int j = 0; j < 2; ++j) {
        float2 root = v[2 + 2 * j];
        float angle = (j == 0 ? 1 : -1) * mix(.35f, .75f, vh(step * 5.f + float(j), seed + 2));
        float ca = cos(angle), sa = sin(angle);
        float2 heading = float2(dir.x * ca - dir.y * sa, dir.x * sa + dir.y * ca);
        float reach = len * mix(.18f, .3f, vh(step * 3.f + float(j), seed + 3));
        float2 kink = root + heading * reach * .5f + n * (vh(step * 11.f + float(j), seed + 4) - .5f) * reach * .3f;
        fork = min(fork, min(segment(p, root, kink), segment(p, kink, root + heading * reach)));
    }
    return d;
}
float4 vfx(Instance s, float2 p, float2 size, Uniforms u, float epoch, float px) {
    float cycles, t;
    if (!vfxClock(s, u.clock, epoch, cycles, t)) return 0;
    float seed = float(s.info.z & 0xFFFFu);
    float intensity = float((s.info.z >> 16) & 255u) / 128.f;
    float4 fill = s.fill, sec = s.border;
    float3 hot = fill.rgb * fill.a, cold = sec.rgb * sec.a;
    float3 light = 0;
    float alpha = 0;
    switch (s.info.y) {
    case 7: { // arc
        float2 a = s.params.xy, b = s.params.zw;
        if (all(a == b)) { a = float2(-size.x * .85f, 0); b = -a; }
        float fork;
        // 16 discrete shapes per cycle at constant energy: the bolt re-forms, it never strobes.
        float d = arcDistance(p, a, b, floor(cycles * 16), seed, fork);
        d = min(d, fork + .25f);
        float core = coverage(d - .35f, px);
        float corona = exp(-d / 1.8f);
        float bloom = exp(-d / (s.style.z > 0 ? s.style.z : 4.5f)) * .45f;
        light = core + hot * corona * (1 - core) + cold * bloom;
        alpha = max(core, max(corona * fill.a, bloom * sec.a));
        break;
    }
    case 8: { // ember
        float2 die = s.params.x > 0 && s.params.y > 0 ? s.params.xy : size * .35f;
        float reach = min(size.x, size.y);
        float tail = s.style.z > 0 ? s.style.z : 1.6f;
        float3 ash = sec.a > 0 ? cold : hot;
        float w = 2 * die.x, h = 2 * die.y;
        for (int i = 0; i < 16; ++i) {
            float ct = cycles + vh(float(i + 1), seed);
            float cycle = floor(ct), life = ct - cycle;
            // Re-hash per cycle so spawn points and angles never repeat.
            float h1 = vh(float(i) * 3.17f + cycle * 1.61f + .5f, seed + 11);
            float h2 = vh(float(i) * 5.71f + cycle * 2.37f + .3f, seed + 23);
            float h3 = vh(float(i) * 7.13f + cycle * 3.11f + .7f, seed + 37);
            float q = h1 * 2 * (w + h);
            float2 origin, normal;
            if (q < w) { origin = float2(q - die.x, -die.y); normal = float2(0, -1); }
            else if (q < w + h) { origin = float2(die.x, q - w - die.y); normal = float2(1, 0); }
            else if (q < 2 * w + h) { origin = float2(die.x - (q - w - h), die.y); normal = float2(0, 1); }
            else { origin = float2(-die.x, die.y - (q - 2 * w - h)); normal = float2(-1, 0); }
            float angle = atan2(normal.y, normal.x) + (h2 - .5f) * 1.3f;
            float2 velocity = float2(cos(angle), sin(angle)) * reach * mix(.45f, .75f, h3);
            float2 gravity = float2(0, reach * .55f);
            float l0 = max(0.f, life - .12f);
            float d = segment(p, origin + velocity * l0 + gravity * l0 * l0,
                              origin + velocity * life + gravity * life * life);
            float core = coverage(d - .6f, px), glow = exp(-d / tail) * .5f;
            float fade = 1 - life;
            float3 temperature = life < .2f ? mix(float3(fill.a), hot, life / .2f)
                                            : mix(hot, ash, saturate((life - .2f) / .6f));
            light += temperature * (core + glow) * fade;
            alpha += (core + glow * .6f) * fade;
        }
        break;
    }
    case 9: { // shockwave
        float e = 1 - exp2(-10 * t);
        float radius = (s.params.x > 0 ? s.params.x : min(size.x, size.y) * .95f) * e;
        float width = s.params.y > 0 ? s.params.y : 2.f;
        float split = 1.8f * (1 - t), r = length(p);
        float3 ring = float3(r - radius - split, r - radius, r - radius + split) / width;
        ring = exp(-ring * ring);
        float halo = exp(-abs(r - radius) / (3 * width)) * .35f;
        float fade = sq(1 - t);
        light = (mix(fill.rgb, float3(1), .35f) * fill.a * ring + cold * halo) * fade;
        alpha = max(max3(ring.x, ring.y, ring.z) * fill.a, halo * sec.a) * fade;
        break;
    }
    default: { // jitterOutline: outlines only, interior never drawn
        float step = floor(cycles * 8);
        float2 j = (float2(vh(step, seed + 5), vh(step + .5f, seed + 9)) - .5f) * 1.4f;
        float width = s.params.y > 0 ? s.params.y : 1.f;
        float r = clamp(s.style.x, 0.f, max(min(size.x, size.y), 0.f));
        float dc = abs(box(abs(p - j) - size + r) - r) - width * .5f;
        float dr = abs(box(abs(p + j) - size + r) - r) - width * .5f;
        float cc = coverage(dc, px), cr = coverage(dr, px);
        float hc = halo(dc, s.style.z), hr = halo(dr, s.style.z);
        light = hot * (cc + hc) + cold * (cr + hr);
        alpha = max((cc + hc) * fill.a, (cr + hr) * sec.a);
        break;
    }
    }
    return vfxShade(light * intensity, alpha * min(intensity, 1.f), saturate(s.style.w), u);
}
// Root-space primitives (the flat v0.6 case) skip the space lookup: their clip is already in view space, and
// keeping the space clip out of `Vertex` holds the per-vertex output at v0.6 size.
bool clipped(Vertex in, Instance s, constant Space *spaces) {
    uint space = spaceOf(s);
    return outside(in.point, space == 0 ? s.clip : contentClip(s.clip, spaces[space]));
}
// Two-stop linear gradient across the primitive (0 rad = leading -> trailing, pi/2 = top -> bottom).
float4 shade(Instance s, float2 p, float2 size) {
    if ((s.info.x & 0x100u) == 0) return s.fill;
    float angle = as_type<float>(s.info.z);
    float2 dir = float2(cos(angle), sin(angle));
    float extent = max(dot(abs(dir), size), 1e-4f);
    return mix(s.fill, s.motion, saturate(dot(p, dir) / extent * .5f + .5f));
}
float4 shapeColor(Vertex in, Instance s, float px, Uniforms u, constant Presentation &anim,
                  float glassDistance = 0, bool merged = false) {
    float2 size = s.frame.zw*.5f, p = in.point-s.frame.xy-size;
    float2 q = abs(p)-size;
    float radius = min(size.x,size.y);
    float r = clamp(s.style.x,0.f,max(radius,0.f)), stroke = max(0.f,s.style.y);
    float d = merged ? glassDistance : box(q+r)-r;
    float4 color = shade(s,p,size), b = s.border, a = s.params;
    if (s.info.y >= 7) return vfx(s, p, size, u, anim.state.x, px);
    uint kind = kindOf(s);
    if (kind == 8) {
        // Drop shadow of a rounded rect (0), chamfer (1) or circle (2).
        float sd = a.x == 2 ? length(p)-radius : (a.x == 1 ? chamfer(q,r) : d);
        float blur = max(s.style.z,0.f);
        float alpha = blur > 0 ? 1-smoothstep(-blur,blur,sd) : coverage(sd,px);
        return phosphor(premul(s.fill)*alpha*saturate(s.style.w), u);
    }
    switch (kind) {
    case 1: d = chamfer(q,r); break;
    case 2:
        d = length(p)-radius;
        if (a.x > 0) {
            if (a.y <= 0) discard_fragment();
            d = max(d,-d-a.x);
            if (a.y < 1) {
                float angle = 2*M_PI_F*a.y;
                float end = p.x*cos(angle)+p.y*sin(angle);
                d = max(d,a.y <= .5 ? max(-p.x,end) : min(-p.x,end));
            }
        }
        stroke = 0;
        break;
    case 3: {
        float x = p.x+size.x;
        float lit = coverage(x-s.frame.z*saturate(a.x),px);
        if (a.y >= 2 && a.z > 0) {
            float gap = max(a.z,0.f)*px;
            float pitch = (s.frame.z+gap)/floor(a.y);
            float local = fmod(x,pitch);
            d = max(d,max(-local,local-pitch+gap));
        }
        color = mix(b,color,lit);
        stroke = 0;
        break;
    }
    case 4:
        d = segment(in.point,in.line.xy,in.line.zw)-stroke*.5f;
        if (color.a == 0) color = b;
        stroke = 0;
        break;
    case 5:
        color.a *= saturate(a.y);
        break;
    }
    if (s.info.y > 0 && kind <= 1) color.a *= pattern(s,p,size,u.clock,anim.state.x,px);
    float outer = coverage(d,px);
    float inner = coverage(d+stroke,px);
    float4 body = premul(color)*inner + premul(b)*(outer-inner);
    if (kind == 5) {
        float2 uv = p/max(size,px);
        float rim = saturate(.5f-.38f*(uv.x+uv.y))*saturate(a.x)*exp(-abs(d+px)*.6f/px);
        body = mix(body,float4(outer),rim);
    }
    float4 light = stroke > 0 && b.a > 0 ? b : color;
    return phosphor((body + premul(light)*halo(d,s.style.z)*(1-outer))*saturate(s.style.w), u);
}
fragment float4 shape(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                      constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]], constant Space *spaces [[buffer(4)]],
                      constant SpatialLayer *layers [[buffer(5)]]) {
    // Derivatives before any discard: helper lanes of a quad must still be alive.
    float2 dx = dfdx(in.point), dy = dfdy(in.point);
    Uniforms u = envelope(base,anim);
    Instance s = items[in.index];
    float fade, shade;
    float px = spatialPixel(in.pixel, dx, dy, spaceOf(s), spaces, layers, fade, shade);
    if (clipped(in,s,spaces)) discard_fragment();
    return dim(shapeColor(in, s, px, u, anim) * fade, shade);
}

fragment float4 copyScene(float4 pixel [[position]], texture2d<float> scene [[texture(0)]]) {
    return scene.read(uint2(pixel.xy));
}

// Independent fits to phase and contrast probes. All distances are local points.
// SwiftalCore.GlassProfile: 0 explicit, 1/2 macOS regular/clear, 3/4 iOS regular/clear.
float glassCap(float inset, float width) {
    float t = saturate(inset / max(width, 1e-4f));
    return 1 - sqrt(t * (2 - t));
}

float glassDisplacement(uint profile, bool dark, float inset, float side, float amount) {
    if (profile == 3) {
        if (dark) {
            float t = 1 - saturate(inset / min(16.4f, 1 + .2f * side));
            return min(10.08f, .115f * side) * t * sqrt(t);
        }
        float t = 1 - saturate(inset / min(17.5f, 1 + .2f * side));
        return min(11.7f, .115f * side) * t * t;
    }
    if (profile == 4) {
        float t = 1 - sqrt(saturate(inset / min(18.f, .33f * side)));
        return min(62.15f, .67f * side) * t * sqrt(t);
    }
    float width = min(20.6f, 11 + side * .108f);
    if (profile == 1) amount = min(dark ? 48.83f : 46.88f, .412f * side);
    if (profile == 2) {
        width = min(23.7f, 8 + side * .215f);
        amount = min(56.71f, .635f * side);
    }
    return max(amount, 0.f) * glassCap(inset, min(width, .5f * side));
}

// Filter around the displaced coordinate, never around the glyphs above it.
// A tent across adjacent mip texels avoids sparse rings at large radii.
float4 glassBlur(texture2d<float> scene, float2 uv, float2 texel, float sigmaPixels) {
    constexpr sampler pyramid(address::clamp_to_edge, filter::linear, mip_filter::linear);
    float lod = log2(max(1.f, 1.2f * sigmaPixels));
    float2 step = texel * (1.1f * sigmaPixels);
    float4 sum = 0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float weight = (x == 0 ? .5f : .25f) * (y == 0 ? .5f : .25f);
            sum += weight * scene.sample(pyramid, uv + float2(x,y) * step, level(lod));
        }
    }
    return sum;
}

float4 glassFace(texture2d<float> scene, float2 uv, float2 texel, uint profile,
                 bool dark, float side, float px) {
    float4 face;
    float gain, bias;
    if (profile == 2 || profile == 4) {
        float sigma = profile == 2 ? clamp(side * .19f, 9.3f, 18.7f) : 1.35f;
        face = glassBlur(scene, uv, texel, sigma / px);
        // The clear UIKit probe was unchanged between light and dark.
        gain = profile == 2 ? (dark ? .71f : .68f) : .948f;
        bias = profile == 2 ? (dark ? .098f : .277f) : .128f;
    } else {
        // Regular retains some fine contrast even at its broadest diffusion.
        bool mobile = profile == 3;
        float4 fine = glassBlur(scene, uv, texel, (mobile ? 5.9f : 4.f) / px);
        float sigma = mobile ? 16.05f : (dark ? 10.f : min(13.5f, 10 + .025f * side));
        float4 broad = glassBlur(scene, uv, texel, sigma / px);
        face = mix(fine, broad, mobile ? .71f : .64f);
        gain = mobile ? (dark ? .355f : .457f) : (dark ? .707f : .525f);
        bias = mobile ? (dark ? .265f : .565f) : (dark ? .113f : .405f);
        if (dark && !mobile) {
            // Dark Aqua rolls highlights off above the mid-gray reference.
            face.rgb -= .57f * max(face.rgb - .455f * face.a, 0.f);
        }
    }
    // Work in premultiplied space: an empty scene remains transparent.
    face.rgb = min(face.aaa, face.rgb * gain + face.a * bias);
    return face;
}

// Replace the covered backdrop, including its alpha. Source-over would composite it twice.
fragment float4 glassFragment(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                              constant Uniforms &base [[buffer(2)]], constant Presentation &anim [[buffer(3)]],
                              constant Space *spaces [[buffer(4)]], constant SpatialLayer *layers [[buffer(5)]],
                              constant float4 &pointer [[buffer(6)]],
                              device const float4 *contours [[buffer(7)]],
                              texture2d<float> scene [[texture(0)]]) {
    Instance s = items[in.index];
    Uniforms u = envelope(base,anim);
    float2 dx = dfdx(in.point), dy = dfdy(in.point);
    float fade, light;
    float px = spatialPixel(in.pixel, dx, dy, spaceOf(s), spaces, layers, fade, light);
    float2 size = s.frame.zw * .5f, p = in.point - s.frame.xy - size;
    float r = clamp(s.style.x, 0.f, max(0.f, min(size.x,size.y)));
    float d = box(abs(p) - size + r) - r;
    uint profile = (s.info.x >> 9) & 7u;
    bool dark = (s.info.x & 0x1000u) != 0;
    float side = 2 * min(size.x, size.y);
    // Polynomial smooth union. The bridge narrows continuously as the gap grows.
    for (uint i = 0; i < uint(pointer.w); ++i) {
        float4 rect = contours[2*i];
        float2 halfSize = rect.zw * .5f;
        float radius = clamp(contours[2*i+1].x, 0.f, max(0.f,min(halfSize.x,halfSize.y)));
        float next = box(abs(in.point - rect.xy - halfSize) - halfSize + radius) - radius;
        float k = clamp(min(halfSize.x, halfSize.y) * 1.25f, 1.f, 64.f);
        float h = saturate(1 - abs(d-next)/k);
        // Blend the local size with the same weights as the distance-field gradient.
        float weight = i == 0 ? 1.f : saturate(.5f + .5f * (d - next) / k);
        side = mix(side, min(rect.z, rect.w), weight);
        d = i == 0 ? next : min(d,next) - .25f*k*h*h;
    }
    float2 normal = float2(dfdx(d), dfdy(d)) / max(px, 1e-5f);
    normal /= max(length(normal), 1.f);
    if (clipped(in,s,spaces)) discard_fragment();

    side = max(side, px);
    float inset = max(-d, 0.f);
    float edge = glassCap(inset, min(14.f, side * .5f));
    float2 texel = 1.f / float2(scene.get_width(), scene.get_height());
    float2 delta = in.position.xy * base.pixel - pointer.xy;
    float distanceToPointer = length(delta);
    float hover = pointer.z < 0 ? 0 : exp(-dot(delta,delta) / 4200.f);
    float press = max(pointer.z,0.f) * hover;
    float offset = glassDisplacement(profile, dark, inset, side, s.params.w);
    bool windowGlass = (s.info.x & 0x2000u) != 0;
    float2 lens = normal * (offset / px) + delta * (.22f * press / base.pixel);
    if (windowGlass) lens *= s.params.w;
    float2 uv = (in.position.xy - lens) * texel;
    constexpr sampler linearSampler(address::clamp_to_edge, filter::linear);
    float4 original = scene.read(uint2(in.position.xy));
    float4 blurred;
    if (windowGlass) {
        blurred = s.params.z > 0 ? glassBlur(scene, uv, texel, s.params.z / px)
                                 : scene.sample(linearSampler, uv, level(0));
    } else if (profile != 0) {
        blurred = glassFace(scene, uv, texel, profile, dark, side, px);
    } else {
        blurred = scene.sample(linearSampler, uv, level(0));
    }
    if (profile == 0 && s.params.z > 0) {
        // Two staggered rings with a heavier center, in screen pixels.
        float2 stepUV = texel * s.params.z / px;
        blurred *= 4;
        for (int i = 0; i < 16; ++i) {
            float angle = i * M_PI_F / 8;
            float2 dir = float2(cos(angle),sin(angle));
            blurred += scene.sample(linearSampler, uv + dir * stepUV, level(0));
            if (i % 2 == 0)
                blurred += 2 * scene.sample(linearSampler, uv + dir * stepUV * .45f, level(0));
        }
        blurred /= 36;
    }
    float strength = saturate(s.style.w) * fade * coverage(d,px);
    float4 back = mix(original, blurred, strength);
    // No second diagonal wash over a measured face. Use the actual union normal
    // for a narrow key/fill rim and a separate, shorter-range edge sample.
    Instance coating = s;
    if (profile != 0) coating.params.x = 0;
    float4 surface = dim(shapeColor(in,coating,px,u,anim,d,true) * fade, light);
    float4 result = surface + back * (1 - surface.a);
    if (windowGlass) {
        // Add premultiplied light even over an empty scene. A normal color
        // mix against result.a alone would lose the highlight at zero alpha.
        float key = dot(normal, float2(-.6f, -.8f));
        float fresnel = pow(abs(key), 3.f);
        float lip = glassCap(inset, max(1.6f, px));
        float bevel = glassCap(inset, min(side * .4f, 22.f));
        float reflection = lip * (.17f + .64f * fresnel)
                         + bevel * (.045f + .13f * max(key, 0.f)) * s.params.w;
        float lightAlpha = saturate(reflection * strength * s.params.x * u.alpha);
        float3 lightColor = mix(float3(.54f, .79f, 1.f), float3(1.f), saturate(key + .5f));
        result = mix(result, float4(lightColor, 1.f), lightAlpha);
    } else if (profile != 0 && inset < 3.f) {
        float key = dot(normal, float2(-.6f, -.8f));
        float rim = glassCap(inset, max(1.f, px));
        float2 bleedUV = uv + normal * (.45f * offset / px) * texel;
        float4 bleed = scene.sample(linearSampler, bleedUV, level(0));
        float specular = saturate(s.params.x) * strength;
        result.rgb += (bleed.rgb * result.a - result.rgb * bleed.a) * (.18f * glassCap(inset, 3.f) * specular);
        result.rgb = mix(result.rgb, result.aaa, rim * (.12f + .52f * key * key) * specular);
    } else if (profile == 0) {
        float reflection = saturate(s.params.x) * edge * edge * strength * .32f;
        result.rgb = mix(result.rgb, min(result.aaa, blurred.rgb * 1.4f + .12f * result.a), reflection);
    }
    float glint = hover * (.15f + .55f * edge) + press * (.23f + .27f * exp(-abs(distanceToPointer - 23.f)*.35f));
    float shine = saturate(glint * strength * saturate(s.params.x) * u.alpha);
    return mix(result, float4(.88f,.96f,1,1), shine);
}

struct Glyph { float4 frame, clip, color, uv; uint scrollGroup; };
static_assert(sizeof(Glyph) == 80, "Glyph stride must match GlyphQuad");
struct GlyphVertex {
    float4 position [[position]];
    float2 point, uv;
    float4 clip [[flat]], color [[flat]];
};
vertex GlyphVertex glyphVertex(uint v [[vertex_id]], uint i [[instance_id]],
                               device const Glyph *items [[buffer(0)]], constant Uniforms &base [[buffer(1)]],
                   constant Presentation &a [[buffer(3)]], constant Space *spaces [[buffer(4)]],
                   constant SpatialLayer *layers [[buffer(5)]]) {
    Uniforms u = envelope(base,a);
    Glyph g = items[i];
    Space sp = spaces[g.scrollGroup];
    float2 point = g.frame.xy+corner(v)*g.frame.zw;
    float4 color = g.color;
    if (sp.layer != 0) {
        color.a *= saturate(layers[sp.layer - 1].params.x);
        color.rgb *= saturate(layers[sp.layer - 1].params.z);
    }
    return {place(point * sp.scale + sp.translate,sp,u,layers),point,g.uv.xy+corner(v)*g.uv.zw,contentClip(g.clip,sp),color};
}
fragment float4 ink(GlyphVertex in [[stage_in]], texture2d<float> atlas [[texture(0)]],
                    constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]]) {
    Uniforms u = envelope(base,anim);
    if (outside(in.point,in.clip)) discard_fragment();
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    return phosphor(premul(in.color)*atlas.sample(linearSampler,in.uv).r, u);
}

fragment float4 wave(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                     device const float *values [[buffer(1)]],
                     constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]], constant Space *spaces [[buffer(4)]],
                      constant SpatialLayer *layers [[buffer(5)]]) {
    float2 gx = dfdx(in.point), gy = dfdy(in.point);
    Uniforms u = envelope(base,anim);
    Instance s = items[in.index];
    float fade, shade;
    float px = spatialPixel(in.pixel, gx, gy, spaceOf(s), spaces, layers, fade, shade);
    if (clipped(in,s,spaces)) discard_fragment();
    float2 p = in.point-s.frame.xy;
    int last = int(s.info.z)-1;
    float dx = s.frame.z/last, height = s.frame.w;
    device const float *samples = values+s.info.y;
    float x = clamp(p.x/dx,0.f,float(last));
    int i = min(int(x),last-1);
    float y = height*(1-mix(samples[i],samples[i+1],x-i));
    float width = max(0.f,s.params.x)*.5f;
    float reach = width+3*s.style.z+px;
    float d = INFINITY;
    // Adjacent steep segments can be closer than the one directly under this pixel.
    int stop = min(last-1,int((p.x+reach)/dx));
    for (int j=max(0,int((p.x-reach)/dx)); j<=stop; ++j) {
        float2 a = float2(j*dx,height*(1-samples[j]));
        float2 b = float2((j+1)*dx,height*(1-samples[j+1]));
        d = min(d,segment(p,a,b));
    }
    d -= width;
    float area = coverage(y-p.y,px)*saturate(s.params.y)*(1-p.y/height);
    float stroke = coverage(d,px);
    float alpha = mix(max(area,halo(d,s.style.z)),1.f,stroke);
    return dim(phosphor(premul(s.fill)*alpha*saturate(s.style.w), u) * fade, shade);
}

// RGBA (premultiplied) texture quad with rounded corners, optional border, tint and fit / fill modes.
fragment float4 image(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                      texture2d<float> tex [[texture(0)]],
                      constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]], constant Space *spaces [[buffer(4)]],
                      constant SpatialLayer *layers [[buffer(5)]]) {
    float2 dx = dfdx(in.point), dy = dfdy(in.point);
    Uniforms u = envelope(base,anim);
    Instance s = items[in.index];
    float fade, shade;
    float px = spatialPixel(in.pixel, dx, dy, spaceOf(s), spaces, layers, fade, shade);
    if (clipped(in,s,spaces)) discard_fragment();
    float2 size = s.frame.zw*.5f, p = in.point-s.frame.xy-size;
    float2 q = abs(p)-size;
    float r = clamp(s.style.x,0.f,max(min(size.x,size.y),0.f));
    float d = box(q+r)-r;
    float outer = coverage(d,px);
    if (outer <= 0) discard_fragment();
    float2 local = (in.point-s.frame.xy)/max(s.frame.zw,float2(1e-4f));
    float2 window = max(s.params.zw,float2(1e-6f));
    float2 texSize = float2(tex.get_width(),tex.get_height())*window;
    float frameAspect = s.frame.z/max(s.frame.w,1e-4f);
    float texAspect = texSize.x/max(texSize.y,1e-4f);
    float2 uv = local;
    float inside = 1;
    if (s.info.y == 1) {
        if (texAspect > frameAspect) uv.y = (local.y-.5f)*(texAspect/frameAspect)+.5f;
        else uv.x = (local.x-.5f)*(frameAspect/texAspect)+.5f;
        inside = all(uv >= 0.f) && all(uv <= 1.f) ? 1 : 0;
    } else if (s.info.y == 2) {
        if (texAspect > frameAspect) uv.x = (local.x-.5f)*(frameAspect/texAspect)+.5f;
        else uv.y = (local.y-.5f)*(texAspect/frameAspect)+.5f;
    }
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    float4 texel = tex.sample(linearClamp, s.params.xy+saturate(uv)*window)*inside;
    float stroke = max(0.f,s.style.y);
    float inner = coverage(d+stroke,px);
    float4 body = texel*premul(s.fill)*inner + premul(s.border)*(outer-inner);
    return dim(phosphor(body*saturate(s.style.w), u) * fade, shade);
}

// MARK: - 3D meshes (Pass 1: opaque, depth write) and 3D lines (Pass 2: depth-tested, no write)

struct Vertex3D {
    float4 positionEmissive; // xyz position, w emissive
    float4 normal;           // xyz normal
    float4 color;
};
static_assert(sizeof(Vertex3D) == 48, "Vertex3D stride must match the Swift Vertex3D");
struct Line3DVertex {
    float4 position; // xyz position, w stroke width in points (0 = 1.5)
    float4 color;
};
static_assert(sizeof(Line3DVertex) == 32, "Line3DVertex stride must match the Swift Line3DVertex");
struct MeshUniforms {
    float4x4 mvp;   // mesh vertex -> clip space of the whole view
    float4x4 model; // mesh vertex -> viewport world (lighting)
    float4 eye;     // xyz: (parallax-shifted) camera position in the viewport world, w: depth brightness
    float4 params;  // debug depth, near, far, opacity
};
static_assert(sizeof(MeshUniforms) == 160, "MeshUniforms stride must match the Swift MeshUniforms");
struct MeshVertex {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float4 color;
    float emissive;
    float depth;
};
vertex MeshVertex mesh3DVertex(uint v [[vertex_id]], device const Vertex3D *vertices [[buffer(0)]],
                               constant Uniforms &base [[buffer(1)]], constant Presentation &a [[buffer(3)]],
                               constant MeshUniforms &m [[buffer(6)]]) {
    Uniforms u = envelope(base, a);
    Vertex3D vx = vertices[v];
    float4 local = float4(vx.positionEmissive.xyz, 1);
    float4 clip = m.mvp * local;
    float depth = clip.w;
    clip.xy *= u.scale;
    return {clip, (m.model * local).xyz, (m.model * float4(vx.normal.xyz, 0)).xyz, vx.color,
            vx.positionEmissive.w, depth};
}
fragment float4 mesh3DFragment(MeshVertex in [[stage_in]], constant Uniforms &base [[buffer(2)]],
                               constant Presentation &a [[buffer(3)]], constant MeshUniforms &m [[buffer(6)]]) {
    Uniforms u = envelope(base, a);
    float3 n = length_squared(in.normal) > 1e-12f ? normalize(in.normal) : float3(0, 0, 1);
    float3 view = normalize(m.eye.xyz - in.world);
    if (dot(n, view) < 0) n = -n; // Two-sided: no winding convention required.
    float3 rgb;
    if (m.params.x > 0) {
        // Debug depth: near = bright cyan, far = deep violet.
        float t = saturate((in.depth - m.params.y) / max(m.params.z - m.params.y, 1e-3f));
        t = pow(t, .35f);
        rgb = mix(float3(.21f, .96f, 1), float3(.08f, .02f, .2f), t);
    } else {
        // World is Y-down / Z-toward-viewer: the key light comes from the upper left, in front.
        float3 key = normalize(float3(-.45f, -.75f, .55f));
        float3 fill = normalize(float3(.65f, .3f, .4f));
        float3 albedo = in.color.rgb;
        float diffuse = .2f + .66f * max(dot(n, key), 0.f) + .24f * max(dot(n, fill), 0.f);
        float specular = pow(max(dot(n, normalize(key + view)), 0.f), 48.f) * .5f;
        float fresnel = pow(1 - saturate(dot(n, view)), 3.f);
        rgb = albedo * diffuse + specular + float3(.21f, .96f, 1) * fresnel * .55f;
        rgb = mix(rgb, albedo * 1.35f + .12f, saturate(in.emissive));
    }
    rgb = rgb * saturate(m.eye.w) * u.brightness + u.flash;
    return float4(saturate(rgb), 1) * u.alpha;
}

struct LineVertex {
    float4 position [[position]];
    float4 color;
    // Screen-space offsets interpolate linearly on screen (the quad is built in screen space).
    float across [[center_no_perspective]]; // signed distance from the centerline in points
    float along [[center_no_perspective]];  // distance from the start point along the segment in points
    float halfWidth [[flat]];
    float length [[flat]];                  // projected segment length in points
};
vertex LineVertex line3DVertex(uint v [[vertex_id]], uint i [[instance_id]],
                               device const Line3DVertex *points [[buffer(0)]],
                               constant Uniforms &base [[buffer(1)]], constant Presentation &a [[buffer(3)]],
                               constant MeshUniforms &m [[buffer(6)]]) {
    Uniforms u = envelope(base, a);
    Line3DVertex pa = points[2 * i], pb = points[2 * i + 1];
    float4 ca = m.mvp * float4(pa.position.xyz, 1), cb = m.mvp * float4(pb.position.xyz, 1);
    const float nearW = 1e-3f;
    if (ca.w < nearW && cb.w < nearW) return {float4(0, 0, -2, 1), 0, 0, 0, 0, 0};
    // Clip the segment against the camera plane before the perspective divide.
    if (ca.w < nearW) ca = mix(ca, cb, (nearW - ca.w) / (cb.w - ca.w));
    if (cb.w < nearW) cb = mix(cb, ca, (nearW - cb.w) / (ca.w - cb.w));
    ca.xy *= u.scale;
    cb.xy *= u.scale;
    float2 halfView = u.viewport * .5f;
    float2 sa = ca.xy / ca.w * halfView, sb = cb.xy / cb.w * halfView;
    float2 dir = sb - sa;
    float span = length(dir);
    dir = span > 1e-6f ? dir / span : float2(1, 0);
    float2 normal = float2(-dir.y, dir.x);
    float width = pa.position.w > 0 ? pa.position.w : 1.5f;
    float reach = width * .5f + 4.f + u.pixel; // core + glow tail
    float2 c = corner(v);
    float side = c.y * 2 - 1;
    float4 clip = c.x > 0 ? cb : ca;
    float2 offset = normal * side * reach + dir * (c.x > 0 ? reach : -reach);
    clip.xy += offset / halfView * clip.w;
    return {clip, c.x > 0 ? pb.color : pa.color, side * reach, c.x > 0 ? span + reach : -reach, width * .5f, span};
}
fragment float4 line3DFragment(LineVertex in [[stage_in]], constant Uniforms &base [[buffer(2)]],
                               constant Presentation &a [[buffer(3)]], constant MeshUniforms &m [[buffer(6)]]) {
    Uniforms u = envelope(base, a);
    // Capsule distance: round caps end the core and glow at the endpoints (no overshoot at polyline corners).
    float beyond = max(max(-in.along, in.along - in.length), 0.f);
    float d = length(float2(beyond, in.across)) - in.halfWidth;
    float core = coverage(d, u.pixel);
    float glow = exp(-max(d, 0.f) / 1.8f) * .55f;
    float4 c = in.color;
    float3 light = (c.rgb * c.a * (core + glow * (1 - core)) + float3(.35f) * core * c.a) * saturate(m.eye.w);
    float alpha = c.a * max(core, glow * .5f);
    return float4(light * u.brightness + u.flash * alpha, alpha) * (u.alpha * saturate(m.params.w));
}
