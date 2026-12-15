#include <metal_stdlib>
using namespace metal;
// info.x packs kind (bits 0-7), flags (bit 8: linear gradient) and the coordinate-space id (bits 16-31).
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
struct Space {
    float4 clip;      // visible region in view points
    float2 translate;
    float scale, pad;
};
static_assert(sizeof(Space) == 32, "Space stride must match SpaceGPU");
struct Uniforms {
    float2 viewport;
    float pixel, flash;
    float2 scale;
    float brightness, alpha;
    float4 beam;
    float2 raster;
    float clock;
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
                   constant Presentation &a [[buffer(3)]], constant Space *spaces [[buffer(4)]]) {
    Uniforms u = envelope(base,a);
    Instance s = items[i];
    Space sp = spaces[spaceOf(s)];
    uint kind = kindOf(s);
    float px = u.pixel / sp.scale;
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
    float2 p = mix(lo-pad,hi+pad,corner(v));
    return {project(p * sp.scale + sp.translate,u),p,seg,i,px};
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
};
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
    if (a.state.w > 0) fx.time += u.clock;
    if (a.crt.x == 3) {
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
    float g = saturate(fx.glitch);
    float3 noise = 0;
    if (g > .001f) {
        float t = floor(fx.time * 24);
        float2 coarse = float2(floor(uv.y * 18), t);
        float2 fine = float2(floor(uv.y * 72), t + 17);
        float tear = step(.62f, crtHash(coarse)) * (crtHash(coarse + 3) - .5f) * .065f
                   + step(.78f, crtHash(fine)) * (crtHash(fine + 5) - .5f) * .022f;
        uv += g * float2(tear + sin(fx.time * 89) * .003f, cos(fx.time * 67) * .002f);
        float line = crtHash(float2(floor(pixel.y), t));
        float snow = crtHash(floor(pixel.xy) + t);
        float3 tint = line > .99f ? float3(1) : (line > .98f ? float3(1,1,0) : float3(0,1,1));
        noise = g * snow * (.055f + step(.965f, line) * tint * .7f);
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
fragment float4 shape(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                      constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]], constant Space *spaces [[buffer(4)]]) {
    Uniforms u = envelope(base,anim);
    Instance s = items[in.index];
    if (clipped(in,s,spaces)) discard_fragment();
    float2 size = s.frame.zw*.5f, p = in.point-s.frame.xy-size;
    float2 q = abs(p)-size;
    float radius = min(size.x,size.y);
    float r = clamp(s.style.x,0.f,max(radius,0.f)), stroke = max(0.f,s.style.y);
    float d = box(q+r)-r;
    float4 color = shade(s,p,size), b = s.border, a = s.params;
    float px = in.pixel;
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

struct Glyph { float4 frame, clip, color, uv; uint scrollGroup; };
static_assert(sizeof(Glyph) == 80, "Glyph stride must match GlyphQuad");
struct GlyphVertex {
    float4 position [[position]];
    float2 point, uv;
    float4 clip [[flat]], color [[flat]];
};
vertex GlyphVertex glyphVertex(uint v [[vertex_id]], uint i [[instance_id]],
                               device const Glyph *items [[buffer(0)]], constant Uniforms &base [[buffer(1)]],
                   constant Presentation &a [[buffer(3)]], constant Space *spaces [[buffer(4)]]) {
    Uniforms u = envelope(base,a);
    Glyph g = items[i];
    Space sp = spaces[g.scrollGroup];
    float2 point = g.frame.xy+corner(v)*g.frame.zw;
    return {project(point * sp.scale + sp.translate,u),point,g.uv.xy+corner(v)*g.uv.zw,contentClip(g.clip,sp),g.color};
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
                      constant Presentation &anim [[buffer(3)]], constant Space *spaces [[buffer(4)]]) {
    Uniforms u = envelope(base,anim);
    Instance s = items[in.index];
    if (clipped(in,s,spaces)) discard_fragment();
    float2 p = in.point-s.frame.xy;
    int last = int(s.info.z)-1;
    float dx = s.frame.z/last, height = s.frame.w;
    device const float *samples = values+s.info.y;
    float x = clamp(p.x/dx,0.f,float(last));
    int i = min(int(x),last-1);
    float y = height*(1-mix(samples[i],samples[i+1],x-i));
    float width = max(0.f,s.params.x)*.5f;
    float reach = width+3*s.style.z+in.pixel;
    float d = INFINITY;
    // Adjacent steep segments can be closer than the one directly under this pixel.
    int stop = min(last-1,int((p.x+reach)/dx));
    for (int j=max(0,int((p.x-reach)/dx)); j<=stop; ++j) {
        float2 a = float2(j*dx,height*(1-samples[j]));
        float2 b = float2((j+1)*dx,height*(1-samples[j+1]));
        d = min(d,segment(p,a,b));
    }
    d -= width;
    float area = coverage(y-p.y,in.pixel)*saturate(s.params.y)*(1-p.y/height);
    float stroke = coverage(d,in.pixel);
    float alpha = mix(max(area,halo(d,s.style.z)),1.f,stroke);
    return phosphor(premul(s.fill)*alpha*saturate(s.style.w), u);
}

// RGBA (premultiplied) texture quad with rounded corners, optional border, tint and fit / fill modes.
fragment float4 image(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                      texture2d<float> tex [[texture(0)]],
                      constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]], constant Space *spaces [[buffer(4)]]) {
    Uniforms u = envelope(base,anim);
    Instance s = items[in.index];
    if (clipped(in,s,spaces)) discard_fragment();
    float2 size = s.frame.zw*.5f, p = in.point-s.frame.xy-size;
    float2 q = abs(p)-size;
    float r = clamp(s.style.x,0.f,max(min(size.x,size.y),0.f));
    float d = box(q+r)-r;
    float px = in.pixel;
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
    return phosphor(body*saturate(s.style.w), u);
}
