#include <metal_stdlib>
using namespace metal;
// info.x packs kind (bits 0-7), flags (bit 8: linear gradient, bits 9-11: glass profile, bit 12: dark, bit 13: window glass, bit 14: spinning point) and the coordinate-space id (bits 16-31).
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
    float4 crt; // kind + 1, intensity, seed, isolated foreground orbit turns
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
float orbitPulse(float turns) {
    return .5f-.5f*cos(6.2831853f*192.f*turns);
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
        if ((s.info.x & (1u<<14)) != 0) {
            // Rodrigues' rotation, followed by perspective. Every point on an
            // edge uses the same rotation, so the twelve edges stay rigid.
            float3 p = float3(seg.xy - s.motion.xy,s.style.x);
            float3 n = s.border.xyz;
            float angle = 2*M_PI_F*fract(s.motion.w+s.motion.z*u.clock);
            float c = cos(angle);
            float3 q = p*c+cross(n,p)*sin(angle)+n*dot(n,p)*(1-c);
            float z = clamp(q.z/s.border.w,-.8f,.8f);
            // Pulse spinning points around their own pivot. A post-process
            // zoom would also drag nearby anchored strokes back and forth.
            float pulse = orbitPulse(a.crt.w);
            seg.xy = s.motion.xy + q.xy * (1.f + .105f*pulse)/(1-z);
            // The point has only one endpoint. Carry near/far shading in
            // the spare endpoint once the raster bounds have been computed.
            lo = hi = seg.xy;
            seg.zw = float2(z, saturate(.68f+2.7f*z+.21f*pulse));
        } else if ((s.info.x & (1u<<15)) != 0) {
            // The unused stroke carries the displacement in local coordinates.
            float t = fract(s.motion.w + s.motion.z * u.clock);
            seg.xy += (t - .5f) * s.border.xy;
            float2 tail = seg.xy - s.style.x * s.border.xy;
            lo = min(seg.xy, tail);
            hi = max(seg.xy, tail);
            seg.w = smoothstep(0.f, .13f, t) * smoothstep(0.f, .23f, 1.f-t);
        } else {
            if (s.motion.z != 0.f || s.motion.w != 0.f) {
                seg.xy = spin(seg.xy, s.motion, u.clock);
                seg.zw = spin(seg.zw, s.motion, u.clock);
            }
            lo = min(seg.xy, seg.zw);
            hi = max(seg.xy, seg.zw);
        }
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
// Measured at 25 fps. The raster on a cold start pulls up from below,
// pinches briefly, then re-locks. Rows are (visible height, centre y).
constant float2 warmup[] = {
    {0,.85f},{.25f,.85f},{.27f,.83f},{.17f,.69f},{.14f,.63f},
    {.35f,.52f},{.57f,.45f},{.61f,.53f},{.60f,.56f},{.57f,.57f},
    {.70f,.53f},{.87f,.51f},{.92f,.48f},{.92f,.48f},{.89f,.49f},{.94f,.51f},{1,.50f}
};

// Map the assembled scene once. This keeps the same beam across glass, glyphs
// and nested viewports. The returned emission is independent of source alpha.
float4 tubeRaster(thread float2 &uv, thread float &coverage, float2 texel,
                  float t, bool starting, float intensity) {
    float2 p = uv - .5f;
    float x = abs(p.x) * 2;
    float3 ice = float3(.46f,.73f,1);
    if (starting) {
        float frame = t * 16;
        int i = min(15, int(frame));
        float2 raster = mix(warmup[i], warmup[i+1], frame - float(i));
        float settle = 1 - smoothstep(9.f,16.f,frame);
        float v = (uv.y-raster.y) / max(raster.x,.001f);
        uv.y = v + .5f;
        uv.x += settle * (.014f * v + .004f * sin(75*v + 4*frame));
        float energy = smoothstep(0.f,.95f,frame);
        coverage = energy * mix(.22f,1.f,smoothstep(3.f,16.f,frame));
        float edge = 1 - smoothstep(.465f,.50f,abs(v));
        float sweep = exp(-sq((v + .43f - fract(frame*.15f))/.09f));
        float grain = crtHash(floor(p/texel) + floor(frame*2));
        float light = energy * edge * (1 - t) * (.32f + .29f*grain + .43f*sweep);
        float line = exp(-sq((abs(v)-.47f)/.024f)) * energy * settle;
        float alpha = saturate(light + .55f*line) * intensity;
        return float4(mix(float3(.50f,1,.91f),float3(1),saturate(sweep+line))*alpha,alpha);
    }

    // Hot switch-off: vertical flyback, a short white filament, then the
    // blue phosphor spot decays while all source geometry is already dark.
    float f = t*11;
    float h = 1 - smoothstep(.48f,2.25f,f);
    float taper = smoothstep(0.f,1.1f,f) * (1 - smoothstep(1.1f,2.2f,f));
    float v = (p.y+.09f*taper)/max(h,.001f);
    uv = float2(p.x / max(.5f,1-.30f*taper*(v+.5f)),v)+.5f;
    coverage = 1-smoothstep(.7f,2.1f,f);
    float y = p.y - .018f*smoothstep(0.f,2.f,f);
    float width = 1-smoothstep(.1f,3.75f,f);
    float radius = max(texel.y*.72f, mix(.038f,.0021f,smoothstep(.8f,2.f,f)));
    float wire = (1-smoothstep(.8f,1.f,x/max(.001f,width))) * smoothstep(.1f,1.f,f)
                * (1-smoothstep(2.8f,3.75f,f));
    float beam = wire * (exp(-sq(y/radius)) + .28f*exp(-sq(y/(radius*4))));
    float aspect = texel.x/texel.y;
    float r = length(float2(p.x,y*aspect));
    float dotSize = max(1.1f*texel.x,mix(.018f,.003f,smoothstep(3.f,10.f,f)));
    float spot = smoothstep(1.2f,3.f,f) * (1-smoothstep(8.f,11.f,f));
    float core = exp(-sq(r/dotSize)) * spot;
    float halo = exp(-sq(r/(.012f+3*dotSize))) * .6f*spot*(1-smoothstep(3.f,9.f,f));
    float alpha = saturate(beam + core + halo)*intensity;
    return float4(mix(ice,float3(1),saturate(beam+1.4f*core))*alpha,alpha);
}

// Both passes use the same departure time and source rectangle. A fragment
// in flight replaces its cells in the live raster instead of adding a copy.
struct ParticleControls {
    float4 field; // attractor.xy, exclusion radius, strength (0 = off)
    float4 grid;  // pitch, columns, phase in seconds, CRT curvature
    float4 keep;  // fixed controls, in viewport points
    float4 limits; // bottom of active area, cycle (0 holds), reach in points, height
    float4 pointer;
    float4 focus;
    float4 segment;
    float4 disk; // major axis, inclination, angular sweep
    float4 orbit; // zoom (-1 on arrival), clock turns, seconds from release, radius
    float4 lens;
    float4 style;
    float4 tint;
    float4 path;
    float4 options;
    float4 region;
    float4 ambient;
    float4 emission;
    float4 prism;       // half side, focal distance, upward drift threshold, strength
    float4 rotor;
    float4 orientation;
    float4 formation; // plasma radius, compression, launch, final landing
    float4 fold; // size, normalized formation, compression, outgoing focus / incoming drawing
    float4 contacts; // two projected offsets
    float4 afterglow; // center, half length, local age
    float4 convergence; // flat center, radius, half of the tip-to-tip extent
    float4 event;       // age, rotation sign, first extra vertex, sample grid width
    uint4 rayGrid;      // columns, rows, physical tile side, seed
    float4 rayTime;     // first hit, last hit, flight, duration
    float4 rayStyle;    // spread, intensity, tail, reserved
    float4 rayFront;
    uint4 rayEdges;
    float2 approach;
    uint approachCount;
    uint contactWake;
    float4 crossing; // normalized interval, back and front world Z in view points
};

// Three reversible shears permute the source raster without collisions.
// Every destination tile, including isolated fingertips, has a carrier.
float2 assemblyTile(float2 cell, constant ParticleControls &flow) {
    float2 extent = float2(flow.grid.y,ceil(flow.limits.w/flow.grid.x));
    cell.x = fmod(cell.x + 37*cell.y,extent.x);
    cell.y = fmod(cell.y + 71*cell.x,extent.y);
    cell.x = fmod(cell.x + 29*cell.y,extent.x);
    return cell;
}

float dockingPhase(float2 tile, constant ParticleControls &flow) {
    float2 d = (tile+.5f)*flow.grid.x-flow.field.xy;
    float span = max(flow.field.z,length(flow.segment.xy));
    float reach = saturate(length(d)/max(1.f,1.4f*span));
    float wave = crtHash(floor(tile/5.f)+47.f);
    if (flow.formation.x > 0) {
        // Neighbouring seats land in narrow ripples. The focus and the
        // distant silhouette share a launch, not a final opacity ramp.
        float scatter = .39f*wave + .61f*crtHash(tile+317.f);
        float travel = .19f + .61f*pow(reach,.70f) + .20f*scatter;
        return mix(flow.formation.z,flow.formation.w,travel);
    }
    return 9.5f + 4.5f*reach + 2.f*wave + 4.5f*crtHash(tile+317.f);
}

// A prism lives in the same camera as the input raster. The first four
// corners are the far face, the second four are the near face.
float foldAngle(constant ParticleControls &f, float clock) {
    float phase = fract(f.rotor.w*clock+.5f)-.5f;
    float gain = f.orbit.x < 0 ? 1.f : smoothstep(.44f,.46f,f.fold.y);
    return 2*M_PI_F*phase*gain;
}

// Receiver times use the normalized 3.2 s burst clock.
constant float writingEnd = 2.62f;
constant float lineTime = 2.76f;
constant float darkTime = 3.18f;
constant float4 penStarts = float4(.105f,0.f,.21f,.33f);
float4 drawingTimes(float e) {
    // Equal-area tracks start and settle separately. The same four clocks
    // locate the writing heads and determine the volume left in the prism.
    float4 duration = float4(2.29f,2.52f,2.39f,writingEnd)-penStarts-.115f;
    return saturate((e-penStarts-.115f)/duration);
}

uint landedTiles(constant ParticleControls &f) {
    uint n = f.rayGrid.x*f.rayGrid.y;
    if (f.orbit.z<f.rayTime.x) return 0;
    if (f.orbit.z>=f.rayTime.y) return n;
    float t = (f.orbit.z-f.rayTime.x)/(f.rayTime.y-f.rayTime.x);
    return min(n,1+uint(t*float(n-1)));
}

float foldScale(constant ParticleControls &f) {
    if (f.orbit.x < 0 && (f.fold.w>0 || f.rayGrid.z>0)) {
        float area = f.rayGrid.z>0 ? float(landedTiles(f))/float(f.rayGrid.x*f.rayGrid.y)
                                   : dot(drawingTimes(f.orbit.z),float4(.25f));
        // Keep a 1.1% glass seed for the final CRT contraction.
        return 2.36f*pow(1-.989f*area,1.f/3.f);
    }
    if (f.orbit.x < 0) return 2.36f;
    float approach = f.crossing.y>0 ? .44f*(1-smoothstep(.10f,.46f,f.fold.y)) : 0.f;
    return 1.22f-approach + .49f*smoothstep(.44f,.72f,f.fold.y)
         + .33f*smoothstep(.91f,1.f,f.fold.y) + .32f*smoothstep(0.f,1.f,f.fold.z) + .19f*f.fold.w;
}

float3 projectedCorner(uint i, constant ParticleControls &f, float clock) {
    float3 p = float3((i&1)?1:-1,(i&2)?1:-1,(i&4)?1:-1);
    float3 q = f.orientation.xyz;
    p += 2*cross(q,cross(q,p)+f.orientation.w*p);
    float a = foldAngle(f,clock);
    float3 n = f.rotor.xyz;
    p = p*cos(a) + cross(n,p)*sin(a) + n*dot(n,p)*(1-cos(a));
    return float3(p.xy*(f.prism.x*foldScale(f)/max(.25f,1.f-p.z*f.prism.x/max(.01f,f.prism.y))),p.z);
}

float2 foldCorner(uint i, constant ParticleControls &f, float clock) {
    return projectedCorner(i,f,clock).xy;
}

float2 edgePoint(uint edge, float along, constant ParticleControls &f, float clock) {
    const uint order[] = {0,1,3,2,0};
    uint k = edge%4;
    uint a = order[k] + (edge>=8 ? 4 : 0);
    uint b = (edge>=4 && edge<8) ? a+4 : order[k+1]+(edge>=8 ? 4 : 0);
    return mix(foldCorner(a,f,clock),foldCorner(b,f,clock),along);
}

// Adjacent raster chips depart in groups. A small population supplies the
// edges. The rest recoil, stop, then follow the depth-resolved drawing.
float foldLift(float2 cell, constant ParticleControls &f) {
    float grain = crtHash(floor(cell/float2(4,1))+43.f);
    float group = crtHash(floor(cell/float2(8,2))+29.f);
    float t = f.fold.y;
    float start = grain < .045f ? .046f+.24f*group : .464f+.074f*group+.025f*grain;
    // Leave fragments of the live raster between the nearest planes long
    // enough for the viewer to see them cross. Use the same clock on lift.
    if (f.crossing.y>0 && grain>=.045f) start += .046f*(1-group);
    return smoothstep(start,start+.024f,t);
}

// Local surface slope and its reflected light. The long tangent follows
// the contact, while short crossing crests travel at unequal speeds. There
// is no distance contour or opaque fill between the reflected fragments.
float2 contactSurface(float2 ray, constant ParticleControls &f, float pixel) {
    float e = f.orbit.z, t = f.fold.y;
    bool leaving = e > -.87f;
    float age = leaving ? (e+.87f)/.87f : (t-.444f)/.115f;
    if (f.contactWake == 0 || e >= 0 || age <= 0 || age >= 1) return 0;
    float unit = max(1.f,f.fold.x);
    float2 result = 0;
    for (int i=0; i<2; ++i) {
        float side = i==0 ? -1.f : 1.f;
        float2 pad = (i==0 ? f.contacts.xy : f.contacts.zw);
        float2 q = (ray-pad*(leaving ? .78f : .84f))/unit;
        q.x *= side;
        q.y -= (leaving ? .005f : .012f) + .074f*q.x;
        if (abs(q.x)>.135f || abs(q.y)>.065f) continue;
        float x = q.x;
        float k = age*4.6f+side*.65f;
        float drift = sin(x*67.f-1.18f*k);
        float cross = sin(x*138.f+1.56f*k);
        float y = q.y + .0044f*drift + .0015f*cross;
        float width = .030f+.086f*sqrt(age);
        float envelope = (1-smoothstep(.14f,1.f,abs(x-.01f*age)/width))
                        *smoothstep(.04f,.40f,age)*(1-smoothstep(leaving ? .65f : .43f,1.f,age));
        float a = y - (age-.26f)*.032f + x*x*1.33f;
        float b = y + (age-.22f)*.021f - .0038f*sin(92.f*x-.8f*k);
        float slope = sin(408.f*a)*exp(-sq(a/.018f))+.64f*sin(645.f*b)*exp(-sq(b/.012f));
        float glint = 0;
        float aa = pixel/unit;
        for (int j=0; j<3; ++j) {
            float h = j==0 ? a : j==1 ? b : a+.010f-.002f*cross;
            float light = .52f+.26f*sin(106.f*x+2.1f*j+side-k)+.22f*sin(257.f*x+3.72f*j+k);
            float spec = exp(-sq(h/max(.0011f,aa*.8f)));
            float haze = exp(-sq(h/max(.0048f,aa*1.45f)));
            glint += (.83f*spec+.22f*haze)*smoothstep(.16f,.87f,light)*(1.f-.19f*j);
        }
        result += float2(slope,glint)*envelope;
    }
    return result;
}

// A single moving depth threshold. No distance-to-contact mask is drawn.
// The front and back endpoints include the soft interval at each end.
float crossingTime(constant ParticleControls &f) {
    float enter = saturate((f.fold.y-f.crossing.x)/(f.crossing.y-f.crossing.x));
    float leave = saturate(-f.orbit.z/1.55f);
    return min(enter,leave);
}

// Return coverage and registration separately. The partial coverage behind
// the plane leaves the live raster legible until that surface overtakes it.
float2 crossingAt(float z, constant ParticleControls &f) {
    float rank = saturate((z-f.crossing.z)/(f.crossing.w-f.crossing.z));
    float t = crossingTime(f);
    float d = t-.84f*(1-rank);
    float sharp = smoothstep(.012f,.158f,d);
    float ghost = .34f*smoothstep(-.22f,.04f,d)*smoothstep(0.f,.07f,t);
    return float2(mix(ghost,1.f,sharp),sharp);
}

float foldSeat(float2 p, constant ParticleControls &f) {
    float2 a = f.contacts.xy*.79f, b = f.contacts.zw*.79f;
    float d = min(length(p-a),length(p-b))/f.fold.x;
    float near = 1-smoothstep(.022f,.142f,d);
    float grain = crtHash(floor(p/f.grid.x));
    float band = crtHash(floor(p/(4.f*f.grid.x)));
    float far = .585f+.098f*saturate(length(p)/(.41f*f.fold.x));
    return mix(far,.455f,near)+(.065f*grain+.026f*band)*(1-.87f*near);
}

float surfaceLight(constant ParticleControls &f) {
    float t = f.fold.y;
    return (.20f*smoothstep(.50f,.69f,t)+.80f*smoothstep(.812f,.848f,t))*(1-smoothstep(.03f,.91f,f.fold.z));
}

float assemblyLight(constant ParticleControls &flow) {
    if (flow.fold.x > 0) return surfaceLight(flow);
    return flow.formation.x > 0 ? smoothstep(flow.formation.z+.19f,flow.formation.z+1.97f,flow.grid.z)
                                : smoothstep(21.9f,22.f,flow.grid.z);
}

float2 orbitSample(float2 ray, constant ParticleControls &flow, float pulse, thread float &focus) {
    if (flow.fold.x > 0) { focus = 0; return ray; }
    float extent = max(3.f*flow.field.z,length(flow.segment.xy)+1.5f*flow.field.z);
    float outer = smoothstep(1.f,1.65f,length(ray)/(extent*flow.orbit.x));
    float2 local = ray / mix(flow.orbit.x,1.f,outer);
    float dist = length(local)/max(.1f,flow.lens.x*flow.lens.y);
    focus = 1-smoothstep(.55f,1.04f,dist);
    return local / mix(1.f,flow.lens.y*(1+.105f*pulse),focus);
}

bool insideParticles(float2 p, constant ParticleControls &flow) {
    return flow.region.z == 0 || (all(p >= flow.region.xy) && all(p < flow.region.zw));
}

float readable(float2 p, constant ParticleControls &flow) {
    float fade = flow.limits.x < flow.limits.w ? smoothstep(0.f,28.f,flow.limits.x-p.y) : 1.f;
    if (flow.keep.z > flow.keep.x) {
        float2 delta = max(max(flow.keep.xy-p, p-flow.keep.zw),float2(0));
        fade *= flow.fold.x > 0 ? step(.001f,length(delta)) : smoothstep(0.f,26.f,length(delta));
    }
    if (all(p >= flow.focus.xy) && all(p <= flow.focus.zw)) return 0;
    if (flow.pointer.w == 0) return fade;
    // A soft reading area follows the existing hardware pointer, without a layout.
    float2 d = (p-flow.pointer.xy)*float2(1,1.65f);
    return fade * smoothstep(72.f,126.f,length(d));
}

struct ParticleCell {
    float2 source;
    float age;
    float weight;
    float vacancy;
    float core;
};

// A short vertical sink keeps the package and the figure's face intact.
// Measure both the release and the arrival from this same surface.
float2 sinkOffset(float2 d, constant ParticleControls &flow) {
    if (flow.orbit.x > 0 && flow.lens.w > 0) return d;
    // A lateral support keeps the flow converging to a single point. As
    // it folds into the center, the sink lengthens along the upright axis.
    float span = max(0.f,flow.field.z-.25f*length(flow.segment.xy));
    return float2(d.x, d.y - clamp(d.y, -1.32f*span, 1.46f*span));
}

ParticleCell particleCell(float2 id, constant ParticleControls &flow, bool sourcePass) {
    float2 p = (id + .5f)*flow.grid.x;
    float radius = flow.field.z;
    float2 d = p-flow.field.xy;
    float distance = length(sinkOffset(d,flow));
    float active = readable(p,flow);
    if (active <= 0) return {p,0,0,0,0};
    float protectedDistance = distance;
    float2 axis = flow.segment.zw-flow.segment.xy;
    float norm = dot(axis,axis);
    if (norm > .01f) {
        float2 q = d-flow.segment.xy;
        float2 local = q-axis*saturate(dot(q,axis)/norm);
        // Taper the support before the bottom lip of a compact surface.
        float margin = smoothstep(.88f*radius,1.36f*radius,flow.limits.w-p.y);
        protectedDistance = mix(distance,min(distance,length(local)*1.15f),margin);
    }
    // When the focal artwork has its own texture there is no protected disk
    // in the source. The same cell owns both a vacancy and a moving chip.
    bool isolated = flow.orbit.x > 0 && flow.lens.w > 0;
    float edge = isolated ? 1.f : smoothstep(.94f,1.40f,protectedDistance/radius);
    bool repeats = flow.limits.y > 0;
    float core = (1-edge)*active*flow.field.w * smoothstep(0.f,3.f,flow.grid.z);
    if (repeats) core *= smoothstep(0.f,3.f,flow.limits.y-flow.grid.z);
    if (edge <= 0) return {p,0,0,0,core};
    // All cells have detached by 11s. Keep their holes without recomputing
    // fracture noise on every pixel while the foreground is waiting.
    if (sourcePass && !repeats && flow.grid.z >= 11.f && flow.field.w == 1.f)
        return {p,1,0,edge*active,core};
    // Loosen the closest material first. The pressure front spreads out,
    // while every released fragment travels inward.
    float gap = isolated ? distance : max(0.f,distance-radius);
    float reach = saturate(1.5f*gap/(gap+.5f*(flow.limits.z+(isolated ? radius : 0.f))));
    // Adjacent chips take a piece of the same letter with them. Local fractures
    // spread out afterwards, with different release times for individual grains.
    float2 patch = floor((id+1.4f*sin(id.yx*.38f))/float2(5,3));
    float region = crtHash(patch + 16.f + flow.options.w);
    float grain = crtHash(id + 271.f + flow.options.w);
    float drift = .34f*sin(p.y*.041f + p.x*.023f) + .23f*sin(p.x*.09f - p.y*.03f);
    float departure = max(0.f, 8.3f*reach + drift + .92f*region + .46f*grain - .38f);
    // Leave time for the overlay to assemble before the orbit settles.
    // Source and particle passes must use exactly the same launch clock.
    if (isolated) departure *= .59f;
    float flight = 5.2f + 4.6f*reach + .79f*region + .34f*grain;
    float age;
    if (isolated && flow.formation.x > 0) {
        // Retain the same cell identity across the pause. Age 0...1/2 is
        // intake, 1/2...1 carries that texel from the core to its final seat.
        if (flow.grid.z < flow.formation.z) {
            float capture = flow.formation.y - 4.1f*(1-reach) - 1.3f*region - .62f*grain;
            age = .5f*saturate((flow.grid.z-departure)/(capture-departure));
        } else {
            float land = dockingPhase(assemblyTile(id,flow),flow);
            float launch = flow.formation.z + .32f*grain;
            age = .5f + .5f*saturate((flow.grid.z-launch)/(land-launch));
        }
    } else {
        if (isolated) flight = dockingPhase(assemblyTile(id,flow),flow) - departure;
        age = saturate((flow.grid.z-departure)/flight);
    }
    // Keep the inner channel vacant for the next shells to flow through.
    // Outer cells can refill while their fragments are still in flight.
    float refill = flow.limits.y - 3.6f - reach*(6.4f-reach) + .9f*region + .27f*grain;
    float threshold = mix(-.055f,1.055f,flow.field.w);
    float selected = smoothstep(grain-.055f,grain+.055f,threshold) * min(1.f,flow.field.w*2);
    float weight = edge * active * smoothstep(0.f,.073f,age) * selected;
    float vacancy = repeats ? weight * (1-smoothstep(refill,refill+2.25f,flow.grid.z)) : weight;
    return {p,age,weight,vacancy,core};
}

struct ParticleVertex {
    float4 position [[position]];
    float size [[point_size]];
    float2 source;
    float texelSpan;
    float weight;
    float age;
    float2 squeeze;
    float3 glow;
};

// Travel times are shared by the moving chips and the live destination raster.
// Correlated delays fracture the surface into clumps instead of a circular wipe.
float arrival(float2 cell, constant ParticleControls &flow) {
    float2 d = (cell+.5f)*flow.grid.x-flow.field.xy;
    float reach = saturate(length(d)/(flow.limits.z+flow.field.z));
    float2 patch = floor((cell+2.3f*sin(.19f*cell.yx))/float2(8,6));
    float seam = crtHash(patch+51.f+flow.options.w);
    float grain = crtHash(cell+73.f+flow.options.w);
    float2 n = d/max(1.f,length(d));
    float plume = .5f+.28f*sin(6.f*n.x+3.8f*n.y+2.f*reach)+.21f*sin(12.f*n.y-3.f*n.x);
    float lag = .21f*seam*seam + .12f*grain + .15f*plume;
    float duration = .56f + 1.20f*sqrt(reach) + .60f*plume + .36f*seam + .32f*grain;
    return (flow.orbit.z-lag)/min(duration,3.12f-lag);
}

struct BurstPoint {
    float4 start, end, tint;
};

float2 projectBurst(float3 p, float scale) {
    return p.xy * (scale / max(.42f,1.f-p.z/158.f));
}

// Skin and emitters share the same camera. Only the leading points emit
// screen cells, so none of the preparatory artwork enters the new texture.
float2 launchPoint(uint i, BurstPoint point, constant ParticleControls &flow,
                   constant Uniforms &u, thread ParticleVertex &v) {
    float e = flow.orbit.z;
    bool emitter = i < uint(flow.lens.x);
    float seed = crtHash(float2(i,15.f));
    float jitter = crtHash(float2(i,182.f));
    float delay = emitter ? .0f : .07f*seed;
    float reach = smoothstep(-1.04f+delay,-.16f+delay,e);
    float growth = smoothstep(-.75f,-.11f,e);
    float3 p = mix(point.start.xyz,point.end.xyz,emitter ? growth : reach);
    if (emitter) {
        float angle = min(0.f,e)*1.64f;
        p.xz = float2(cos(angle)*p.x+sin(angle)*p.z,cos(angle)*p.z-sin(angle)*p.x);
    }
    float scale = flow.lens.y;
    float2 pos = projectBurst(p,scale);
    float life = emitter ? .28f+.47f*jitter : .24f+.48f*seed;
    float age = saturate((e+(emitter ? -.028f*seed : .045f*(seed-.5f)+.025f))/life);
    float arc = 6.2831853f * jitter + age*(seed-.5f);
    float2 scatter = float2(cos(arc),sin(arc));
    float2 kick = pos + (emitter ? 34.f : 14.f)*scale*scatter;
    pos += kick * (1-sq(1-age)) * (emitter ? 1.1f+3.4f*seed : .22f+.58f*jitter);
    float appear = smoothstep(-1.08f+.16f*seed,-.57f,e);
    float light = emitter ? .96f : .87f+.13f*sin(8.f*e+6.28f*seed);
    v.weight = point.tint.w*light*appear*(1-smoothstep(.02f,1.f,age));
    v.glow = mix(point.tint.rgb,float3(.94f,1,1),emitter ? .46f*growth : .10f*age);
    v.age = 1;
    v.texelSpan = -1;
    float depth = scale / max(.42f,1.f-p.z/158.f);
    v.size = clamp(point.start.w*depth*(emitter ? .78f+.96f*growth : 1.f)*(1-.53f*age)/u.pixel,1.f,42.f);
    return flow.field.xy+pos;
}

float3 orbitPosition(float2 cell, float turns) {
    // Inclined orbits with independent speeds and a slow latitude drift.
    // Integer turns keep the clock wrap continuous.
    float seed = crtHash(cell+311.f);
    float a = 6.2831853f * (seed + turns * (22.f + floor(17.f*crtHash(cell+6.f))));
    float b = 6.2831853f * (crtHash(cell+90.f) + 7.f*turns);
    float y = (2.f*crtHash(cell+41.f)-1)*.91f + .085f*sin(b);
    float r = sqrt(max(0.f,1-y*y));
    float3 p = float3(r*cos(a), y, r*sin(a));
    p.yz = float2(.94f*p.y-.341f*p.z, .341f*p.y+.94f*p.z);
    return p * (.82f+.18f*crtHash(cell+11.f));
}

// A chip starts exactly at the sampled texel, then falls into a tilted disk.
// Local X follows the line of nodes. Positive camera Z is towards the viewer.
struct Infall {
    float2 offset;
    float2 tangent;
    float depth;
    float scale;
};

Infall infall(float2 d, float2 cell, float t, float4 disk, float2 room) {
    float2 major = disk.xy;
    float2 minor = float2(-major.y,major.x);
    float2 initial = float2(dot(d,major),dot(d,minor));
    float r0 = max(.01f,length(initial));
    float gather = smoothstep(.015f,.46f,t);
    float pitch = crtHash(cell+53.f)-.5f;
    float stream = crtHash(floor(cell/5.f)+117.f)-.5f;
    float sweep = disk.w*(1 + .16f*stream + .048f*pitch);
    float angle = sweep*t*t*(.78f+.22f*t);
    float c = cos(angle), s = sin(angle);
    float2 radial = float2(c*initial.x-s*initial.y, s*initial.x+c*initial.y)/r0;

    // Keep the disk inside a narrow HUD. On a tall panel the distant rows
    // join from outside the disk instead of circling outside the window.
    float inclination = disk.z + pitch*.20f + stream*.14f;
    float si = sin(inclination), co = cos(inclination);
    float2 extent = sqrt(major*major + minor*minor*co*co);
    float limit = max(1.f,.92f*min(room.x/extent.x,room.y/extent.y));
    float remaining = (1-t)*(1+.48f*t);
    float radius = r0*remaining;
    float compression = rsqrt(1+sq(radius/limit));
    float r = radius*compression;
    float height = (.16f*pitch+.085f*stream)*r*(1-t);
    float3 p = float3(r*radial.x,r*radial.y*co-height*si,r*radial.y*si+height*co);
    float focal = limit*2.28f;
    float perspective = focal/(focal-p.z);
    float2 flat = p.xy*perspective;
    float2 projected = major*flat.x+minor*flat.y;
    float depth = gather*p.z/max(.22f*limit,r);
    float2 offset = mix(d*remaining,projected,gather);

    // Differentiate the projected trajectory so streaks follow the curve.
    float dr = -r0*(.52f+.96f*t)*compression*compression*compression;
    float omega = sweep*t*(1.56f+.66f*t);
    float2 v = radial*dr+float2(-radial.y,radial.x)*(r*omega);
    float2 speed = (float2(v.x,v.y*co)+flat*(v.y*si/focal))*perspective;
    float2 tangent = mix(-d*(.52f+.96f*t),major*speed.x+minor*speed.y,gather);
    float u = saturate((t-.015f)/.445f);
    tangent += (projected-d*remaining)*(6*u*(1-u)/.445f);
    return {offset,tangent,depth,mix(1.f,perspective,gather)*(1+.43f*depth)};
}

// A shared envelope keeps the source and destination registered even when
// several path modifiers are combined. Spin is a peak angle in radians.
float2 animateFragment(float2 pos, float2 cell, float t, constant ParticleControls &flow) {
    float envelope = 4*t*(1-t);
    if (flow.options.y != 0) {
        float a = flow.options.y*envelope;
        float2 d = pos-flow.field.xy;
        pos = flow.field.xy + cos(a)*d + sin(a)*float2(-d.y,d.x);
    }
    float2 move = flow.path.xy;
    if (flow.path.z != 0)
        move.x += flow.path.z*sin(t*flow.options.x*6.2831853f + cell.y*.12f);
    if (flow.path.w != 0) {
        float2 seed = cell+flow.options.w;
        move += flow.path.w*(2*float2(crtHash(seed+37.f),crtHash(seed+83.f))-1);
    }
    return pos + move*envelope;
}

// Sample the depth-resolved layer itself. Empty targets drain to the core,
// while a real glyph supplies both the landing coordinate and the final ink.
float4 assemblyInk(float2 center, texture2d<float> artwork, constant ParticleControls &flow,
                   constant Uniforms &u, thread float2 &target) {
    constexpr sampler tap(filter::linear, address::clamp_to_zero);
    float4 best = 0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float2 p = center + float2(x,y)*(flow.grid.x/3.f);
            float focus;
            float2 local = orbitSample(p-flow.field.xy,flow,0.f,focus);
            float4 sample = artwork.sample(tap, (flow.field.xy+local)/u.viewport, level(0));
            if (sample.a > best.a) {
                best = sample;
                target = p;
            }
        }
    }
    return best;
}

// Both passes choose the same subset of opaque foreground texels. The
// maximum search footprint is 130 x 130 pixels, independent of window size.
bool gathering(float2 p, constant ParticleControls &flow, constant Uniforms &u) {
    float2 d = (p-flow.convergence.xy)/flow.convergence.z;
    float r2 = dot(d,d);
    float pixels = flow.convergence.z/u.pixel;
    bool centered = flow.prism.w > 0 && distance_squared(flow.convergence.xy,flow.field.xy) < 1;
    float inner = centered ? .39f : .024f;
    return r2 < 1 && r2 > inner && crtHash(floor(p/u.pixel)+61.f) < (centered ? 95.f : 32.f)/(pixels*pixels);
}

vertex ParticleVertex particleVertex(uint id [[vertex_id]],
                                      texture2d<float> artwork [[texture(0)]],
                                      const device BurstPoint *points [[buffer(0)]],
                                      constant ParticleControls &flow [[buffer(1)]],
                                      constant Uniforms &u [[buffer(2)]]) {
    uint cols = uint(flow.grid.y);
    float2 cell = float2(id % cols, id / cols);
    ParticleVertex v = {float4(-3,-3,0,1),1,float2(0),0,0,0,float2(0),float3(0)};
    bool inward = flow.orbit.x > 0;
    bool outward = flow.orbit.x < 0;
    float pitch = flow.grid.x/u.pixel;
    bool launchVertex = outward && flow.lens.x > 0 && id >= uint(flow.lens.w);
    bool cluster = flow.event.w > 0 && id >= uint(flow.event.z);
    if (!cluster && !launchVertex && !insideParticles((cell+.5f)*flow.grid.x,flow)) return v;
    float2 pos;
    if (cluster) {
        float age = flow.event.x;
        if (age >= 1.26f) return v;
        uint j = id-uint(flow.event.z), width = uint(flow.event.w);
        float2 origin = flow.convergence.xy;
        float2 source = (floor(origin/u.pixel)+float2(j%width,j/width)-.5f*flow.event.w+.5f)*u.pixel;
        if (!gathering(source,flow,u) || !insideParticles(source,flow)) return v;
        float focus;
        float2 sampleAt = flow.field.xy+orbitSample(source-flow.field.xy,flow,0.f,focus);
        constexpr sampler tap(filter::nearest,address::clamp_to_zero);
        float4 dye = artwork.sample(tap,sampleAt/u.viewport,level(0));
        if (dye.a < .9f || (flow.prism.w > 0 && dye.r < dye.b)) return v;
        float seed = crtHash(floor(source/u.pixel)+17.f);
        float t = saturate(age/1.2f), rise = smoothstep(0.f,.16f,t);
        float2 d = source-origin;
        // Briefly share an orbit before falling inward. The rim streak follows
        // the tangent in projection and contracts back to a point at ignition.
        float radius = flow.convergence.z;
        float radial = length(d)/radius;
        float angle = flow.event.y*(7.f+seed*1.6f)*t*(.45f+.55f*t);
        float2 q = cos(angle)*d+sin(angle)*float2(-d.y,d.x);
        q *= mix(1.f,(.44f+.4f*radial)/radial,smoothstep(0.f,.32f,t));
        if (flow.prism.w > 0 && distance_squared(origin,flow.field.xy)<1) {
            // Clear the glass silhouette on the first turn before descending
            // into the core. Do not enlarge the donor search.
            q *= 1+.52f*rise*(1-smoothstep(.47f,.84f,t));
        }
        float depth = clamp(q.y/radius,-1.f,1.f);
        float tilt = 1-.34f*rise;
        float collapse = smoothstep(.24f,1.f,t);
        float2 axis = float2(1,tilt);
        pos = origin + q*axis*(1-collapse)/(1-.18f*depth*rise);
        float2 travel = (flow.event.y*float2(-q.y,q.x)-q*collapse*.67f)*axis;
        float2 across = normalize(float2(-travel.y,travel.x));
        float flight = rise*(1-smoothstep(.6f,.97f,t));
        float streak = 1+flight*min(1.8f,radius*.072f);
        float pointSize = clamp(.095f*radius,1.15f,2.75f);
        v.squeeze = across*sqrt(streak-1);
        v.size = mix(1.f,max(2.4f,pointSize/u.pixel)*(1+.28f*depth),rise)*streak;
        float3 hot = mix(dye.rgb,float3(1,.42f,.47f),rise*(.73f+.27f*depth));
        v.glow = mix(hot,float3(1,.94f,.97f),smoothstep(.65f,1.f,t));
        v.texelSpan = -1;
        v.weight = 1-smoothstep(1.2f,1.26f,age);
    } else if (launchVertex) {
        uint index = id - uint(flow.lens.w);
        pos = launchPoint(index,points[index],flow,u,v);
        if (v.weight < .003f) return v;
    } else if (flow.fold.x > 0 && inward) {
        float t = flow.fold.y;
        float seed = crtHash(floor(cell/float2(4,1))+43.f);
        float h = crtHash(cell+17.f);
        float companion = step(h, min(.039f, (.57f*flow.fold.x+46.f)/max(1.f,flow.grid.y*ceil(u.viewport.y/flow.grid.x))));
        if (t >= .78f && companion==0) return v;
        float2 source = (cell+.5f)*flow.grid.x;
        float2 d = source-flow.field.xy;
        float2 room = min(flow.field.xy,u.viewport-flow.field.xy);
        float release = smoothstep(-1.55f,0.f,flow.orbit.z);
        float lift = foldLift(cell,flow);
        if (lift <= 0 || release >= 1 || readable(source,flow)==0) return v;
        v.source = source/u.viewport;
        v.texelSpan = pitch;
        v.weight = lift;
        if (seed < .045f) {
            float group = crtHash(floor(cell/float2(8,2))+29.f);
            float progress = smoothstep(.046f+.24f*group,.14f+.30f*group,t);
            if (progress >= 1) return v;
            uint edge = min(11u, uint(group*12));
            float2 seat = edgePoint(edge,h,flow,u.clock);
            float2 normal = float2(-d.y,d.x);
            pos = flow.field.xy+mix(d,seat,progress)+normal*sin(M_PI_F*progress)*.15f;
            v.age = progress;
            v.glow = flow.emission.rgb*smoothstep(.3f,1.f,progress)*.84f;
            v.size = mix(pitch,1.5f,progress);
        } else {
            float2 seat = (assemblyTile(cell,flow)+.5f)*flow.grid.x-flow.field.xy;
            float land = foldSeat(seat,flow);
            float pull = smoothstep(.567f+.024f*h,max(.636f,land),t);
            float out = smoothstep(.464f,.544f+.011f*h,t);
            float2 bank = d+float2(sign(d.x)*min(.13f*room.x, .16f*abs(d.x)+6.f),-.035f*d.x)*out;
            float2 target = seat;
            float4 dye = 0;
            if (pull > 0 && pull < 1) {
                float2 dock = 0;
                dye = assemblyInk(flow.field.xy+seat,artwork,flow,u,dock);
                if (dye.a > .025f) target = dock-flow.field.xy;
            }
            if (dye.a <= .025f) target = .17f*seat;
            float pair = (1-smoothstep(1.f,flow.grid.x*1.5f,abs(d.y)))*(1-smoothstep(.08f,.13f,abs(d.x)/flow.fold.x));
            target = mix(target,(d.x<0 ? flow.contacts.xy : flow.contacts.zw)*.79f,pair);
            float2 bend = float2(-bank.y,bank.x)*(.10f+.24f*seed);
            float2 path = mix(bank,target,pull)+sin(M_PI_F*pull)*bend;
            float settle = smoothstep(.28f,1.f,pull);
            float orbit = companion*smoothstep(.56f,.79f,t);
            if (pull >= 1 && companion == 0) return v;
            float angle = 2*M_PI_F*(seed + fract(u.clock*(16+floor(seed*13))/256.f)) + release*1.6f;
            float2 ring = float2(cos(angle),.46f*sin(angle)-.22f*cos(angle));
            ring *= min(room*.92f,float2(flow.fold.x*.235f))*(.54f+.55f*seed+.7f*release);
            pos = flow.field.xy+mix(path,ring,orbit);
            // The incoming sheet passes behind the visible contact surface.
            // Attenuate in the band of the two pads before the focal crossing
            // so the compression does not blot out the approaching relief.
            if (flow.crossing.y>0 && flow.lens.w>0 && t<.78f) {
                // Cover only real material. An unoccupied texel keeps the
                // moving background, even between adjacent vertices.
                constexpr sampler tap(filter::linear,address::clamp_to_zero);
                float2 uv = pos/u.viewport;
                float2 stepUV = float2(1.7f*u.pixel,0)/u.viewport;
                float cover = artwork.sample(tap,uv,level(0)).a;
                cover += .52f*(artwork.sample(tap,uv-stepUV,level(0)).a
                               +artwork.sample(tap,uv+stepUV,level(0)).a);
                v.weight *= 1-.94f*saturate(cover*1.9f)*(1-orbit);
                float dist = length(pos-flow.field.xy)/max(1.f,flow.prism.x*foldScale(flow));
                v.weight *= 1-.87f*(1-smoothstep(.8f,1.95f,dist))*out;
            } else if (flow.contactWake && t < .78f) {
                float2 uv = (pos-flow.field.xy)/flow.fold.x;
                float2 a = (uv-flow.contacts.xy/flow.fold.x)*float2(7,10);
                float2 b = (uv-flow.contacts.zw/flow.fold.x)*float2(7,10);
                float cover = exp(-1.22f*min(dot(a,a),dot(b,b)));
                v.weight *= 1-.92f*cover*smoothstep(.46f,.56f,t)*(1-orbit);
            }
            v.age = max(.38f*out,pull);
            v.weight *= (1-.37f*out)*mix(1-smoothstep(.74f,1.f,pull),.86f,companion)*(1-release);
            v.size = mix(pitch,max(1.15f,pitch*.37f),saturate(.25f*out+settle));
            float trail = sin(M_PI_F*pull);
            float2 tangent = target-bank;
            v.squeeze = float2(-tangent.y,tangent.x)/max(length(tangent),1.f)*trail*1.5f;
            v.size *= 1+1.32f*trail;
            float proximity = 1-smoothstep(.66f,1.65f,length(ring)/max(1.f,flow.prism.x*foldScale(flow)));
            float3 ink = mix(flow.ambient.rgb,flow.emission.rgb,proximity*surfaceLight(flow));
            float front = smoothstep(-.36f,.37f,sin(angle));
            v.weight *= mix(1.f,.14f+.86f*front,orbit);
            ink *= 1+flow.fold.w*proximity*.51f;
            v.glow = mix(flow.ambient.rgb*(.16f+.72f*dye.a)*settle,ink*(.28f+.40f*seed),orbit);
        }
    } else if (outward) {
        if (flow.orbit.z <= 0) return v;
        float t = arrival(cell,flow);
        if (t <= 0 || t >= 1) return v;
        float2 target = (cell+.5f)*flow.grid.x;
        float2 d = target-flow.field.xy;
        float r = crtHash(cell+103.f), h = crtHash(cell+515.f);
        float2 source = 0;
        if (flow.lens.x > 0) {
            uint i = min(uint(flow.lens.x)-1,uint(crtHash(cell+787.f)*flow.lens.x));
            source = projectBurst(points[i].end.xyz,flow.lens.y);
        }
        // Nearby fragments share a pressure jet. A small fast population
        // overtakes the slower sheets, then drifts back into registration.
        float2 n = d/max(length(d),1.f);
        float2 tangent = float2(-n.y,n.x);
        float theta = atan2(n.y,n.x);
        float branch = 5.f*theta+1.14f*sin(2.f*theta+.3f)+.6f*sin(8.f*t);
        float curl = -.32f*sin(branch)-.098f*sin(12.f*theta+2.1f);
        float clump = crtHash(floor(cell/6.f)+19.f);
        float jet = .5f+.5f*cos(branch+.36f*clump);
        float hot = smoothstep(.81f,.99f,h);
        float launch = 1-pow(1-t,2.2f+.8f*clump+1.7f*jet+3.f*hot);
        float settle = smoothstep(.42f,1.f,t);
        float impulse = launch*(1-settle)*(1-t);
        float lateral = curl+.11f*(clump-.5f)+.15f*(r-.5f)+.073f*sin(9.f*t+6.28f*clump);
        float speed = .92f*jet+.45f*(h-.54f)+.72f*hot-.51f;
        float reach = length(d);
        float z = (2*r-1)*impulse;
        float2 path = mix(source,d,launch)+(speed*d+lateral*tangent*(reach+36.f))*impulse;
        pos = flow.field.xy+mix(path/(1-.38f*z),d,settle);
        pos = animateFragment(pos,cell,t,flow);
        v.source = target/u.viewport;
        v.texelSpan = pitch;
        v.age = 1-smoothstep(.47f,.94f,t);
        float magnify = (.31f+.62f*r+.56f*hot)/(1-.76f*z);
        v.size = mix(pitch,max(1.1f,pitch*magnify),v.age);
        v.squeeze = tangent*(.24f+1.2f*hot+.39f*jet)*v.age;
        float heat = (1-smoothstep(.02f,.68f,t))*(.08f+.69f*hot+.28f*r+.25f*jet*jet);
        v.glow = mix(float3(.07f,.76f,1),float3(1,.06f,.23f),step(.79f,clump))*heat;
        v.weight = (1-smoothstep(.87f,1.f,t))*mix(.28f+.47f*hot,1.f,smoothstep(.1f,.76f,t));
    } else {
        float seed = crtHash(cell+183.f);
        float population = max(1.f,flow.grid.y*ceil(u.viewport.y/flow.grid.x));
        float companions = (52.f+6.f*flow.orbit.w)*(flow.emission.a > 0 ? 2.f : 1.f);
        bool captured = inward && seed < min(.46f,companions/population);
        bool plasma = inward && flow.lens.w > 0 && flow.formation.x > 0;
        if (inward && flow.grid.z >= (plasma ? flow.formation.w : 21.f) && !captured) return v;
        ParticleCell part = particleCell(cell,flow,false);
        if (part.weight < .002f || (part.age >= 1 && !captured)) return v;
        bool assembly = inward && flow.lens.w > 0;
        float2 dock = 0;
        float4 dye = 0;
        if (plasma && part.age == .5f) return v;
        if (assembly && part.age >= (plasma ? .5f : .43f) && part.age < 1) {
            float2 center = (assemblyTile(cell,flow)+.5f)*flow.grid.x;
            dye = assemblyInk(center,artwork,flow,u,dock);
        }
        bool carrier = dye.a > .001f;
        float t = assembly ? min(1.f,part.age*(plasma ? 2.f : 1.55f)) : part.age;
        float2 d = part.source-flow.field.xy;
        float2 travel = sinkOffset(d,flow);
        float scale = 1, gate;
        if (flow.disk.w != 0 && t < 1) {
            float2 room = min(flow.field.xy,u.viewport-flow.field.xy);
            Infall arc = infall(d,cell,t,flow.disk,room);
            pos = flow.field.xy+arc.offset;
            scale = arc.scale;
            travel = arc.tangent;
            // Darken the far sheet behind the retained figure. Let the near
            // sheet sweep over the hand while protecting the luminous cube.
            float cube = max(.38f*flow.field.z,.5f*flow.lens.x*flow.lens.y*max(1.f,flow.orbit.x));
            float front = smoothstep(-.25f,.5f,arc.depth);
            float clear = smoothstep(.40f,1.12f,length(sinkOffset(arc.offset,flow))/flow.field.z);
            gate = smoothstep(.64f*cube,1.14f*cube,length(arc.offset));
            if (inward && flow.lens.w > 0) {
                // Inner chips originate behind the hands too. Keep their full
                // footprint at takeoff, then narrow the opening to the cube.
                float target = max(.5f, .5f*flow.lens.x*flow.lens.y*flow.orbit.x);
                float aperture = mix(1.f, target, smoothstep(16.f,22.f,flow.grid.z));
                gate = mix(1.f, smoothstep(.12f*aperture, .85f*aperture, length(arc.offset)),
                           smoothstep(0.f,.23f,t));
            } else {
                gate *= mix(.33f+.45f*clear,1.f,front)*mix(clear,1.f,front);
            }
        } else {
            // In a planar sink, radial speed rises as 1/r. Drain the squared
            // radius, starting gently, and soften the center to bound the speed.
            float drained = t*(.26f+.74f*t);
            float core = .30f;
            float remaining = (sqrt(1.f + core*core - drained)-core)/(sqrt(1.f + core*core)-core);
            float fall = 1-remaining;
            float eddy = .045f*sin(dot(part.source,float2(.041f,.058f))) + .085f*(crtHash(cell+19.f)-.5f);
            pos = part.source - travel*fall + float2(-travel.y,travel.x)*eddy*(4*remaining*fall);
            gate = smoothstep(.45f,1.02f,length(sinkOffset(pos-flow.field.xy,flow))/flow.field.z);
        }
        pos = animateFragment(pos,cell,t,flow);
        if (plasma) {
            // Keep source detail through the outer orbit. The chips pick up
            // the core's color on the last turn, then disappear into it.
            float ion = smoothstep(.66f,.99f,t);
            float proximity = length(pos-flow.field.xy)/flow.formation.x;
            float heat = ion*(.07f+.47f*seed*seed);
            v.glow = float3(.018f,.41f,1)*heat;
            gate = mix(1.f,smoothstep(.26f,1.17f,proximity),smoothstep(.12f,.65f,t));
            if (t >= 1) gate = 0;
        }
        gate *= readable(pos,flow);
        float deliver = carrier ? smoothstep(.50f,1.f,part.age) : 0;
        if (carrier) {
            // A chip turns at the center, accelerates along a curved spoke,
            // then brakes onto the exact texel that will replace it.
            float2 radius = dock-flow.field.xy;
            float2 tangent = float2(-radius.y,radius.x);
            float bend = (.25f+.42f*crtHash(cell+89.f))*sin(3.14159265f*deliver);
            if (plasma) {
                float f = part.age*2-1;
                deliver = 1-sq(1-f);
                bend = (.10f+.23f*crtHash(cell+89.f))*sin(3.14159265f*deliver);
                pos = flow.field.xy + (radius + tangent*bend)*deliver;
                float exposure = smoothstep(.16f,.9f,length(pos-flow.field.xy)/flow.formation.x);
                gate = exposure * (.36f+.55f*seed);
                v.glow = mix(float3(.035f,.46f,1),dye.rgb/dye.a,smoothstep(.22f,.88f,deliver));
            } else {
                float2 route = flow.field.xy + (radius + tangent*bend)*deliver;
                pos = mix(pos,route,smoothstep(.45f,.65f,part.age));
                gate = mix(gate,1.f,smoothstep(.43f,.60f,part.age));
                v.glow = dye.rgb/dye.a * smoothstep(.44f,.65f,part.age);
            }
            travel = radius + tangent*bend;
        }
        float orbitMix = captured ? smoothstep(.82f,1.f,t) : 0;
        if (captured && flow.lens.w > 0) {
            // Fold early arrivals into the nucleus, then peel them off into
            // individual orbits as the last glyphs lock into place.
            float release = plasma ? smoothstep(flow.formation.z,flow.formation.w,flow.grid.z)
                                   : smoothstep(16.f,21.8f,flow.grid.z - seed*1.5f);
            orbitMix *= release * (carrier ? 0.f : 1.f);
        }
        float diameter = 0;
        if (orbitMix > 0) {
            float e = flow.orbit.z;
            float3 p = orbitPosition(cell,flow.orbit.y);
            float depth = .5f+.5f*p.z;
            float perspective = .968f/(1-.25f*p.z);
            float radius = flow.orbit.w*(1-.98f*smoothstep(-.59f,.04f,e));
            radius += (1-pow(1-saturate(e*1.6f),2.f)) * length(u.viewport) * (.30f+.8f*crtHash(cell+72.f));
            float2 offset = p.xy*radius*perspective;
            pos = mix(pos,flow.field.xy+offset,orbitMix);
            float occlusion = smoothstep(.35f,.62f,length(offset)/max(radius,1.f));
            float opacity = (.12f+.70f*depth)*(.035f+.965f*occlusion)*(1-smoothstep(.12f,.62f,e));
            gate = mix(gate,opacity,orbitMix);
            diameter = max(1.1f,(.32f+.73f*depth)*perspective/u.pixel);
            float hue = crtHash(cell+202.f);
            v.glow = mix(float3(.10f,.76f,1), float3(1,.055f,.24f), step(.69f,hue)) * orbitMix;
            if (assembly && flow.emission.a > 0) {
                float pulse = orbitPulse(flow.orbit.y);
                float incidence = 1-smoothstep(.79f,1.06f,length(p));
                float bounce = (.46f+.54f*incidence)*(.61f+.39f*pulse)*flow.emission.a;
                float lit = assemblyLight(flow);
                v.glow = mix(flow.ambient.rgb,flow.emission.rgb*bounce,lit)*orbitMix;
                diameter *= .64f+.56f*bounce*lit;
                gate *= 1+.72f*bounce*lit;
            }
        }
        if (gate <= 0) return v;
        v.source = part.source/u.viewport;
        v.texelSpan = flow.grid.x / u.pixel;
        v.weight = gate * part.weight;
        v.age = t;
        // Pull each chip into a thin grain along its own direction of travel.
        float width = max(1.f,pitch * scale * (1-.70f*smoothstep(.04f,.9f,t)));
        v.size = mix(width + pitch*scale*.72f*smoothstep(.26f,.95f,t),diameter,orbitMix);
        v.squeeze = float2(-travel.y,travel.x)/max(1.f,length(travel))*sqrt(max(0.f,v.size/width-1))*(1-orbitMix);
        if (carrier) {
            v.size = mix(v.size,max(1.35f,pitch*.47f),deliver);
            float streak = sin(3.14159265f*deliver);
            float2 across = float2(-travel.y,travel.x)/max(1.f,length(travel));
            v.size *= 1+.95f*streak;
            v.squeeze = v.squeeze*(1-deliver)+across*1.42f*streak;
        }
    }
    v.size *= flow.style.x;
    v.weight *= flow.style.y;
    v.squeeze *= flow.style.z;
    // Match the inverse CRT lens at the exact point of departure and landing.
    float2 flat = pos / u.viewport * 2 - 1;
    float2 ndc = flat;
    for (int i = 0; i < 3; ++i) ndc = flat / (1 + flow.grid.w * dot(ndc, ndc));
    v.position = float4(ndc.x,-ndc.y,0,1);
    return v;
}

fragment float4 particleInk(ParticleVertex v [[stage_in]], float2 at [[point_coord]],
                            texture2d<float> scene [[texture(0)]],
                            constant ParticleControls &flow [[buffer(1)]],
                            constant Uniforms &u [[buffer(2)]]) {
    if (flow.region.z > 0) {
        float2 ndc = v.position.xy*u.pixel/u.viewport*2-1;
        ndc *= 1 + flow.grid.w*dot(ndc,ndc);
        if (!insideParticles((ndc*.5f+.5f)*u.viewport,flow)) return 0;
    }
    // Keep the original sub-texels of a glyph or border. Each textured chip
    // rounds into a speck only after it has moved away from the surface.
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 texel = 1.f/float2(scene.get_width(),scene.get_height());
    float2 q = at-.5f;
    q += v.squeeze * dot(q,v.squeeze);
    if (any(abs(q)>.5f)) return 0;
    float2 uv = v.source + q * v.texelSpan * texel;
    if (v.texelSpan < 0) {
        float envelope = 1-smoothstep(.18f,.5f,length(q));
        float3 color = mix(v.glow,flow.tint.rgb,flow.tint.a)*flow.style.w;
        return float4(saturate(color),1) * (envelope*v.weight);
    }
    if (flow.region.z > 0)
        uv = clamp(uv, flow.region.xy/u.viewport+.5f*texel, flow.region.zw/u.viewport-.5f*texel);
    float4 ink = scene.sample(s,uv);
    if (flow.orbit.x > 0 && flow.lens.w > 0) ink *= 1-smoothstep(.82f,1.f,v.age);
    ink = max(ink,float4(v.glow,max3(v.glow.r,v.glow.g,v.glow.b)));
    float roundness = smoothstep(.04f,.52f,v.age);
    float mask = mix(1.f,1-smoothstep(.31f,.54f,length(q)),roundness);
    int shape = int(flow.options.z);
    if (shape == 1) mask = 1-smoothstep(.39f,.5f,length(q));
    if (shape == 2) mask = 1;
    if (shape == 3) mask = 1-smoothstep(.42f,.5f,abs(q.x)+abs(q.y));
    if (shape == 4) {
        float r = .34f+.14f*cos(5*atan2(q.x,-q.y));
        mask = 1-smoothstep(r-.08f,r,length(q));
    }
    ink.rgb = mix(ink.rgb,flow.tint.rgb*max3(ink.r,ink.g,ink.b),flow.tint.a)*flow.style.w;
    float light = max3(ink.r,ink.g,ink.b);
    // Isolated screens carry dark texels just as far as bright ones.
    float alpha = mask * v.weight;
    if (!(flow.orbit.x > 0 && flow.lens.w > 0)) {
        alpha *= mix(1.f,smoothstep(.10f,.26f,light),smoothstep(.02f,.18f,v.age));
    }
    return float4(min(ink.rgb * (1 + roundness*.83f),float3(ink.a)),ink.a) * alpha;
}

static float4 crtLayer(float4 pixel, texture2d<float> scene,
                       constant CRTControls &controls, constant ParticleControls &flow,
                       constant Uniforms &u, constant Presentation &a, bool foreground) {
    bool isolated = flow.orbit.x > 0 && flow.lens.w > 0;
    bool background = isolated && !foreground;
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
    float coverage = 1;
    float4 light = 0;
    if (!still && (a.crt.x == 1 || a.crt.x == 2)) {
        light = tubeRaster(uv,coverage,texel,progress(u.clock,a.crtTime),a.crt.x == 1,saturate(a.crt.y));
        if (coverage == 0 || any(uv<0) || any(uv>1)) return light;
    }
    float2 ray = uv*u.viewport-flow.field.xy;
    float focusLight = 0;
    bool affected = insideParticles(uv*u.viewport,flow);
    if (affected && flow.fold.x > 0) {
        float2 p = uv*u.viewport;
        float t = flow.fold.y;
        if (flow.orbit.x < 0 && ((flow.fold.w == 0 && flow.rayGrid.z == 0) || flow.orbit.z < 0)) {
            // Unroll connected bands with a positive spatial derivative.
            // At the deadline the ray-to-texel mapping is exactly identity.
            float e = flow.orbit.z;
            float s = saturate(e / 3.2f);
            float r = max(u.pixel,flow.prism.x*foldScale(flow));
            float2 room = max(float2(1),max(flow.field.xy,u.viewport-flow.field.xy));
            if (e < 0) {
                float2 q = ray/r;
                float line = 1-smoothstep(.035f,.10f,abs(abs(q.y+.27f*q.x)-.13f));
                float cover = line*smoothstep(-1.08f,-.82f,e)*(1-smoothstep(.46f,.84f,abs(q.x)));
                return scene.sample(linearClamp,clamp(.5f+.34f*q,0.f,1.f))*cover;
            }
            // The middle is already in register. Only the leading folds
            // compress an ordered interval of the source. Neighbouring rows
            // open from different sides, without ever swapping samples.
            float pitch = clamp(u.viewport.y/15.f,8.f,41.f);
            float stripe = ray.y/pitch;
            float group = floor(stripe);
            float wing = ray.x < 0 ? -1.f : 1.f;
            float delay = .21f*crtHash(float2(group,wing))+.17f*saturate(abs(ray.y)/room.y);
            float row = smoothstep(delay,.64f+delay*.82f,s);
            float height = smoothstep(0.f,.89f,s);
            float2 side = mix(flow.field.xy,u.viewport-flow.field.xy,step(float2(0),ray));
            float2 span = min(side,float2(r*.65f)) + max(side-r*.65f,0.f)*float2(row,height);
            float2 margin = span-abs(ray);
            if (min(margin.x,margin.y)<0) return 0;
            float2 foldWidth = min(.93f*span,float2(pitch*1.12f,pitch*.67f));
            float2 curl = 1-smoothstep(float2(0),max(float2(u.pixel),foldWidth),margin);
            float2 pressure = curl*(1-float2(row,height));
            float2 q = ray+sign(ray)*min(side-span,foldWidth*1.32f)*curl*curl;
            float rib = fract(stripe);
            float pleat = (1-smoothstep(.02f,.30f,rib))*pressure.x;
            float join = 1-smoothstep(0.f,.095f,min(rib,1-rib));
            float hinge = smoothstep(.48f,.89f,s)*(1-smoothstep(.91f,1.f,s));
            q.y += 2.4f*hinge*exp(-sq(q.y/7.f)-sq(q.x/(r*2.2f)));
            uv = (flow.field.xy+q)/u.viewport;
            float ripple = exp(-sq(q.y/1.08f)-sq(q.x/(r*1.7f)))*.26f*hinge;
            float bevel = .56f*pressure.x+.4f*pressure.y+.26f*pleat;
            coverage *= (1-saturate(bevel))*(1-join*(1-row)*.46f);
            float glint = (1-smoothstep(.18f,1.35f,margin.x))*(1-row);
            light = float4(.12f,.70f,.94f,1)*saturate(ripple+.60f*glint+.21f*bevel);
        } else if (flow.orbit.x > 0 && foreground && flow.crossing.y>0) {
            // Per-fragment world Z has already clipped the depth-tested mesh.
            // Keep its empty pixels transparent. Do not impose a second mask.
            if (flow.orbit.z>=0 || t<=flow.crossing.x) return 0;
            focusLight = 1.38f*exp(-sq((t-.814f)/.009f));
        } else if (flow.orbit.x > 0 && foreground) {
            if (t < .45f || flow.orbit.z >= 0) return 0;
            float seat = foldSeat(ray,flow);
            float phase = smoothstep(seat-.013f,seat+.014f,t);
            if (phase == 0) return 0;
            float retreat = smoothstep(-1.55f,0.f,flow.orbit.z);
            float d = min(length(ray-flow.contacts.xy*.78f),length(ray-flow.contacts.zw*.78f));
            float near = 1-smoothstep(.024f,.15f,d/flow.fold.x);
            float grain = crtHash(floor(p/flow.grid.x));
            float wave = contactSurface(ray,flow,u.pixel).x;
            float depth = .29f+.48f*near+.19f*grain+.06f*wave;
            uv.y += wave*min(4.2f,.0075f*flow.fold.x)/u.viewport.y;
            float rim = exp(-sq((depth-retreat)/.044f));
            uv += rim*float2(sin(ray.y*.74f),cos(ray.x*.39f))*1.8f/u.viewport;
            coverage *= phase*(1-smoothstep(depth-.035f,depth+.045f,retreat));
            focusLight = .32f*rim+1.38f*exp(-sq((t-.814f)/.009f));
        } else if (flow.orbit.x > 0) {
            bool kept = flow.keep.z>flow.keep.x && all(p>=flow.keep.xy) && all(p<flow.keep.zw);
            if (!kept) {
                if (t >= .59f) return 0;
                float2 cell = floor(p/flow.grid.x);
                float lift = foldLift(cell,flow);
                float dip = smoothstep(0.f,.0625f,t)*(1-smoothstep(.35f,.5f,t));
                float span = max(10.f,min(.108f*flow.fold.x,.26f*u.viewport.y));
                float rr = length(ray)/span;
                float2 sampleAt = p + .51f*dip*ray*exp(-1.8f*rr*rr);
                // A passing glint borrows the actual contrast of the bent rule.
                float2 tap = sampleAt/u.viewport;
                float2 tex = float2(0,1.1f)/u.viewport;
                float contrast = length(scene.sample(linearClamp,tap-tex).rgb-scene.sample(linearClamp,tap+tex).rgb);
                float flash = exp(-sq((rr-.89f)/.12f)-sq((t-.040f)/.012f))
                              *(.13f+.87f*saturate(contrast*3.f));
                if (flow.crossing.y>0) {
                    // Borrow the existing high-contrast edges of glyphs.
                    // A broken cell temporarily separates from its neighbour.
                    float noise = crtHash(floor(cell/float2(2,1)));
                    flash = saturate(contrast*2.f)*dip*exp(-rr*rr)*.28f*noise;
                    float shift = smoothstep(.08f,.26f,t)*(1-smoothstep(.44f,.58f,t));
                    float splitCell = smoothstep(.59f,.94f,noise);
                    sampleAt -= ray*(.19f*shift*splitCell)*exp(-.72f*rr*rr);
                }
                float bulge = smoothstep(.436f,.46f,t)*(1-smoothstep(.485f,.558f,t));
                if (flow.crossing.y==0) for (int i=0;i<2;i++) {
                    float2 q = ray-(i==0 ? flow.contacts.xy : flow.contacts.zw)*.79f;
                    float h = length(q)/max(2.f,flow.fold.x*.029f);
                    sampleAt -= .49f*q*bulge*exp(-h*h*.69f);
                    if (!flow.contactWake) flash += .42f*bulge*exp(-sq((h-(t-.435f)*18)/.09f));
                }
                float2 wake = contactSurface(ray,flow,u.pixel);
                sampleAt.y += wake.x*min(3.4f,.006f*flow.fold.x);
                flash += wake.y*.45f;
                float tension = smoothstep(.46f,.533f,t);
                sampleAt.x -= sign(ray.x)*min(.02f*flow.fold.x,.077f*abs(ray.x))*tension;
                float split = smoothstep(0.f,.09f,t);
                float glitch = crtHash(float2(floor(p.y/3),floor(t*146.f)));
                if (glitch > .974f) sampleAt.x += (glitch-.987f)*410.f*split;
                float2 snapped = (floor(sampleAt/flow.grid.x)+.5f)*flow.grid.x;
                uv = mix(sampleAt,snapped,.49f*split)/u.viewport;
                light = float4(.41f,.88f,1,1)*saturate(flash)*(1-lift);
                coverage *= 1-lift;
            }
        }
    } else if (affected && flow.orbit.x > 0 && !background) {

        // Hand the focus to the receiving emitter before its second cube
        // becomes visible. The detached shell continues into the explosion.
        float spread = foreground ? smoothstep(-1.48f,-.70f,flow.orbit.z)
                                  : smoothstep(-1.25f,.08f,flow.orbit.z);
        // Grow the retained silhouette, not the surrounding UI. Chips at the
        // far edge must start from the same texels as the undistorted raster.
        // A destination starts drawing only once its particular incoming
        // chip has landed. No miniature silhouette or global opacity ramp.
        if (foreground && flow.formation.x > 0 && flow.grid.z < flow.formation.z) return 0;
        if (foreground && flow.grid.z < (flow.formation.x > 0 ? flow.formation.w : 21.f) &&
            flow.grid.z < dockingPhase(floor(uv*u.viewport/flow.grid.x),flow)) return 0;
        float pulse = foreground && flow.grid.z >= 22.f ? orbitPulse(flow.orbit.y) : 0;
        float focus;
        // Anchored foregrounds pulse in light only. The emitter still spins.
        float2 local = orbitSample(ray,flow,flow.lens.w == 2.f ? 0.f : pulse,focus);
        focusLight = (flow.lens.z-1+.32f*pulse)*focus;
        float dist = length(local)*mix(1.f,flow.lens.y,focus)/max(.1f,flow.lens.x*flow.lens.y);
        float halo = .24f*focusLight*exp(-dist*dist*3.8f)*(1-spread);
        // The isolated artwork supplies its own focal glow. A post-pass haze
        // would leave nonzero alpha in the gaps between the glyphs.
        if (!foreground) light += float4(.05f,.8f,1,1)*halo;
        float grain = crtHash(floor(local / 1.5f));
        local += (grain-.5f)*spread*(.33f*local+float2(-local.y,local.x));
        uv = (flow.field.xy+local)/u.viewport;
        if (foreground && (any(uv<0) || any(uv>1))) return 0;
        coverage *= 1-smoothstep(.35f+.48f*grain,1.f,spread);
    } else if (affected && flow.orbit.x < 0) {
        float e = flow.orbit.z;
        if (e < 0) {
            if (flow.lens.x <= 0) return 0;
            float heat = smoothstep(-.69f,.0f,e);
            float glow = heat*(.12f*exp(-sq(length(ray)/(flow.lens.y*13.f)))
                             +.34f*exp(-sq(length(ray)/(flow.lens.y*3.9f))));
            return float4(.12f,.85f,1,1)*glow;
        }
        float r = length(ray);
        float spark = exp(-r/(9.f+165.f*e))*exp(-e*5.f);
        float2 n = ray/max(1.f,r);
        float fracture = sin(4.f*n.x+7.f*n.y)+.49f*sin(14.f*n.x-6.f*n.y);
        float shock = exp(-sq((r-(430.f+81.f*fracture)*e)/(3.f+29.f*e)))*exp(-e*4.5f);
        float flash = saturate(1.8f*spark+.32f*shock*smoothstep(-.8f,.65f,fracture));
        light = float4(mix(float3(.19f,.88f,1),float3(1),spark)*flash,flash);
        coverage *= smoothstep(.79f,1.f,arrival(floor(uv*u.viewport/flow.grid.x),flow));
        if (coverage == 0) return light;
    }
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
    constexpr sampler pointClamp(filter::nearest, address::clamp_to_edge);
    float4 center = foreground ? scene.sample(pointClamp, sampleUV) : scene.sample(linearClamp, sampleUV);
    if (center.a == 0) return light;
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
    if (foreground && flow.fold.x > 0) rgb *= 1+focusLight;
    if (!foreground && affected && flow.field.w > 0 && flow.orbit.x >= 0 && flow.fold.x == 0) {
        ParticleCell cell = particleCell(floor(uv*u.viewport/flow.grid.x),flow,true);
        // Clear premultiplied color and alpha together. Even inside the
        // sink, lift the dark backing beneath the luminous focal detail.
        float backing = 1-smoothstep(.09f,.32f,max3(rgb.r,rgb.g,rgb.b));
        rgb *= 1+focusLight*(1-backing);
        coverage *= saturate(1-cell.vacancy-cell.core*backing);
    }
    return light + float4(saturate(rgb), 1) * (center.a * coverage * (1 - light.a));
}

// Inverse of the cloud rotation, followed by the inverse initial pose.
float3 prismLocal(float3 p, constant ParticleControls &flow, float clock) {
    float angle = flow.fold.x > 0 ? -foldAngle(flow,clock) : -2*M_PI_F*fract(flow.rotor.w*clock);
    float3 n = flow.rotor.xyz;
    p = p*cos(angle) + cross(n,p)*sin(angle) + n*dot(n,p)*(1-cos(angle));
    float3 q = -flow.orientation.xyz;
    return p + 2*cross(q,cross(q,p)+flow.orientation.w*p);
}

// The same projection drives the rigid edges and the analytical glass.
// This operates only near the emitter and the narrow horizontal exposure.
// Resolve the small plasma on the same flat focal plane as the inward
// trajectories. Two counter-rotating filaments contract around its hot heart.
// No screen-sized veil remains outside the support or during the hold.
float4 plasmaCore(float4 front, float2 pixel, constant ParticleControls &flow, constant Uniforms &u) {
    float time = flow.grid.z;
    float launch = flow.formation.z;
    float envelope = smoothstep(7.5f,flow.formation.y,time)*(1-smoothstep(launch+.08f,launch+1.74f,time));
    if (envelope <= 0) return front;
    float2 ndc = pixel*u.pixel/u.viewport*2-1;
    float2 flat = (ndc*(1+flow.grid.w*dot(ndc,ndc))*.5f+.5f)*u.viewport;
    float2 d = flat-flow.field.xy;
    float squeeze = smoothstep(flow.formation.y-.72f,launch,time);
    float open = smoothstep(launch,launch+.94f,time);
    float radius = flow.formation.x*(1.52f-.64f*squeeze+.67f*open);
    if (max(abs(d.x),abs(d.y)) > 3.8f*radius || !insideParticles(flat,flow)) return front;
    float2 q = d/radius;
    float r = length(q);
    float a = atan2(q.y,q.x+1e-6f);
    float spin = time*2.73f + squeeze*1.2f;
    float ripple = .09f*sin(3*a+spin+1.7f*r)+.065f*sin(5*a-1.42f*spin+3.8f*r);
    float filament = exp(-sq((r-.88f-ripple)*9.f))*(.58f+.42f*cos(2*a+spin));
    float arc = exp(-sq((r-.60f+.19f*cos(2*a-spin+2.1f*r)+ripple)*12.f));
    float hot = (1-smoothstep(.09f,.56f,r))*(.56f+.44f*squeeze);
    float ion = saturate(.69f*filament+.53f*arc+.52f*exp(-1.5f*r*r));
    float halo = exp(-1.34f*r)*(1-smoothstep(2.f,3.8f,r));
    float alpha = saturate(hot+ion+1.69f*halo)*envelope*flow.style.y*flow.field.w;
    float3 color = mix(float3(.017f,.18f,1),float3(.07f,.85f,1),ion);
    float4 core = float4(mix(color,float3(.86f,1,1),hot),1)*alpha;
    return core+front*(1-alpha);
}

float4 refractEmitter(float4 front, float2 pixel, constant ParticleControls &flow, constant Uniforms &u) {
    float2 uv = pixel*u.pixel/u.viewport*2-1;
    uv *= 1+flow.grid.w*dot(uv,uv);
    float2 p = (uv*.5f+.5f)*u.viewport;
    float2 d = p-flow.field.xy;
    float fade = flow.prism.w*assemblyLight(flow)*(1-smoothstep(-1.48f,-.70f,flow.orbit.z));
    float pulse = orbitPulse(flow.orbit.y);
    float r = flow.prism.x*flow.lens.y*flow.orbit.x*(1+.105f*pulse);
    float age = flow.event.x;
    float peak = smoothstep(1.24f,1.32f,age)*(1-smoothstep(1.32f,1.49f,age));
    float dist = length(d);
    if (fade<=0 || (dist>2.6f*r && (peak<=0 || abs(d.y)>r*.42f)) || !insideParticles(p,flow)) return front;
    float3 ice = mix(flow.emission.rgb,float3(.025f,.94f,1),.67f);
    if (dist < r*1.96f) {
        float focus;
        float2 layer = orbitSample(d,flow,0,focus)/(1+.105f*pulse);
        float3 eye = prismLocal(float3(0,0,flow.prism.y),flow,u.clock);
        float3 look = prismLocal(float3(layer,-flow.prism.y),flow,u.clock);
        float3 inv = copysign(1.f/max(abs(look),float3(.0001f)),look);
        float3 a = (-flow.prism.x-eye)*inv, b = (flow.prism.x-eye)*inv;
        float3 near = min(a,b), far = max(a,b);
        float t = max3(near.x,near.y,near.z);
        if (t < min3(far.x,far.y,far.z)) {
            float3 hit = (eye+look*t)/flow.prism.x;
            float3 q = abs(hit);
            float3 axis = step(float3(t),near);
            float incidence = saturate(abs(dot(axis,normalize(look))));
            float fresnel = pow(1-incidence,3.f);
            float second = max3(q.x*(1-axis.x),q.y*(1-axis.y),q.z*(1-axis.z));
            float bevel = smoothstep(.76f,.99f,second);
            float3 lattice = abs(fract(2.f*hit+.5f)-.5f) + axis;
            float grid = 1-smoothstep(.02f,.084f,min3(lattice.x,lattice.y,lattice.z));
            float4 pane = float4(mix(float3(.012f,.14f,.68f),ice,.35f*grid+.35f*fresnel),1);
            float reflect = saturate((.16f+.80f*fresnel)*bevel + .47f*fresnel);
            pane *= (.17f+.32f*grid+.14f*fresnel)*fade;
            front = pane + front*(1-pane.a);
            front = mix(front,float4(flow.ambient.rgb,1),reflect*fade);
        }
    }
    float power = .62f+.38f*pulse;
    float core = 1-smoothstep(.087f,.29f,dist/(r*(power+.53f*peak)));
    float bloom = (.76f*power+.24f*peak)*exp(-2.36f*dist/r)*(1-smoothstep(1.5f,2.5f,dist/r));
    float extent = min(.48f*u.viewport.x,r*14.f);
    float flare = peak*(1-smoothstep(0.f,extent,abs(d.x)));
    float band = exp(-abs(d.y)/max(.84f*u.pixel,.045f*r));
    float white = saturate(core+.33f*flare*band);
    float halo = saturate(bloom+flare*(band+.32f*exp(-abs(d.y)/(.16f*r))));
    float4 light = (float4(1)*white+float4(ice,1)*halo*(1-white))*fade;
    return light + front*(1-light.a);
}

// One exposure per gathering. The axial needle, horizontal lens streak
// and channel separation share a single peak. Keep empty space transparent.
float4 exposeCluster(float4 front, float2 pixel, constant ParticleControls &flow,
                     constant Uniforms &u) {
    float2 uv = pixel*u.pixel/u.viewport*2-1;
    uv *= 1+flow.grid.w*dot(uv,uv);
    float2 p = (uv*.5f+.5f)*u.viewport;
    float2 d = p-flow.convergence.xy;
    float radius = flow.convergence.z, halfLength = flow.convergence.w;
    float age = flow.event.x;
    if (any(abs(d)>max(radius,float2(halfLength*.48f,halfLength))) || !insideParticles(p,flow)) return front;
    float restore = smoothstep(1.52f,1.6f,age);
    if (front.a > .9f && (flow.prism.w == 0 || front.r >= front.b) && gathering(p,flow,u)) front *= restore;
    if (flow.prism.w == 0 && length(d)<max(u.pixel,radius*.085f)) front *= 1-smoothstep(1.10f,1.2f,age)*(1-restore);
    if (age < .96f || age >= 1.52f) return front;

    float t = age-1.2f;
    float ignite = smoothstep(-.24f,.05f,t)*(1-smoothstep(.12f,.25f,t));
    float peak = smoothstep(.04f,.12f,t)*(1-smoothstep(.12f,.32f,t));
    float glare = smoothstep(.075f,.12f,t)*(1-smoothstep(.12f,.205f,t));
    float x = abs(d.x), y = abs(d.y);
    float span = max(u.pixel,halfLength*smoothstep(.04f,.12f,t));
    float h = y/span;
    float width = max(.44f,u.pixel*.86f)*(1-.62f*saturate(h));
    float ray = peak*(1-smoothstep(.75f,1.f,h));
    float needle = ray*(1-smoothstep(width*.3f,width+.72f*u.pixel,x));
    float fringe = ray*.30f*exp(-x/(width*3.f));
    float cross = (flow.prism.w > 0 ? 0.f : glare)*(1-smoothstep(0.f,.46f*halfLength,x))*exp(-y/(.86f*u.pixel));
    float scale = clamp(halfLength*.031f,.86f*u.pixel,3.8f);
    float r = length(d)/scale;
    float burn = ignite*(1-smoothstep(.46f,1.52f,r));
    float bloom = ignite*exp(-.37f*r)*(1-smoothstep(4.f,7.f,r));
    float white = saturate(needle+burn+.76f*cross);
    float3 rim = mix(float3(1,.015f,.09f),float3(.08f,.9f,1),smoothstep(-u.pixel,u.pixel,d.x));
    float3 color = mix(float3(1,.11f,.21f),rim,glare*.68f);
    float halo = saturate(fringe+.86f*bloom);
    float3 axial = mix(float3(1),float3(1,.19f,.32f),smoothstep(.10f,.88f,h)*flow.prism.w);
    float4 light = float4(axial,1)*white + float4(color,1)*halo*(1-white);
    light *= flow.style.y;
    return light + front*(1-light.a);
}

// A rank identifies one physical tile. The forward and inverse maps use
// the same column rotation and alternate above / below the requested front.
// Even partial last rows and odd host sizes have exactly one destination.
uint rayHash(uint x) {
    x ^= x >> 16; x *= 0x7feb352du;
    x ^= x >> 15; x *= 0x846ca68bu;
    return x ^ (x >> 16);
}
float rayUnit(uint x) { return float(rayHash(x) & 65535u) / 65536.f; }

uint rayOrigin(uint x, uint2 size, constant ParticleControls &f) {
    float s = (float(x)+.5f)/float(size.x), a = 1-s;
    float b = dot(f.rayFront, float4(a*a*a,3*a*a*s,3*a*s*s,s*s*s));
    float jitter = rayUnit(x ^ f.rayGrid.w)-.5f;
    return min(size.y-1,uint(saturate(b+f.rayStyle.x*jitter)*float(size.y)));
}

// A rotation within each row breaks up vertical combs in the ray fan.
uint rayOffset(uint row, uint width, uint seed) {
    return rayHash(row+seed)%width;
}

// Shuffle neighbours independently in each row so adjacent hits do
// not switch on entire vertical slits. XOR is its own inverse; leave an
// unpaired tile in the partial block at its original address.
uint scatterColumn(uint x, uint y, uint width, constant ParticleControls &f) {
    uint mask = min(31u,uint(float(width)*f.rayStyle.x));
    uint peer = x^(rayHash(y^f.rayGrid.w^0x91u)&mask);
    return peer<width ? peer : x;
}

uint2 rayTile(uint rank, constant ParticleControls &f) {
    bool wide = f.rayGrid.x>f.rayGrid.y;
    uint2 size = wide ? f.rayGrid.yx : f.rayGrid.xy;
    uint step = rank/size.x;
    uint x = (rank%size.x+rayOffset(step,size.x,f.rayGrid.w))%size.x;
    uint y = (rayOrigin(x,size,f)+((step&1u) ? (step+1)/2 : size.y-step/2))%size.y;
    x = scatterColumn(x,y,size.x,f);
    return wide ? uint2(y,x) : uint2(x,y);
}

uint tileRank(uint2 tile, constant ParticleControls &f) {
    bool wide = f.rayGrid.x>f.rayGrid.y;
    uint2 size = wide ? f.rayGrid.yx : f.rayGrid.xy;
    uint2 xy = wide ? tile.yx : tile;
    xy.x = scatterColumn(xy.x,xy.y,size.x,f);
    uint dy = (xy.y+size.y-rayOrigin(xy.x,size,f))%size.y;
    uint step = dy==0 ? 0 : min(2*dy-1,2*(size.y-dy));
    uint col = (xy.x+size.x-rayOffset(step,size.x,f.rayGrid.w))%size.x;
    return step*size.x+col;
}

struct TileRay {
    float4 position [[position]];
    float2 uv;
    float4 tint [[flat]];
};

vertex TileRay tileRayVertex(uint v [[vertex_id]], uint index [[instance_id]],
                             constant float2 &raster [[buffer(0)]],
                             constant ParticleControls &f [[buffer(1)]],
                             constant Uniforms &u [[buffer(2)]]) {
    TileRay o = {};
    o.position = float4(-2,-2,0,1);
    uint count = f.rayGrid.x*f.rayGrid.y;
    uint rank = landedTiles(f)+index;
    if (rank>=count) return o;
    float hit = mix(f.rayTime.x,f.rayTime.y,float(rank)/max(1.f,float(count-1)));
    float flight = saturate(1-(hit-f.orbit.z)/f.rayTime.z);
    if (flight<=0 || flight>=1) return o;
    float2 lo = float2(rayTile(rank,f))*float(f.rayGrid.z);
    float2 destination = .5f*(lo+min(lo+float(f.rayGrid.z),raster));
    uint seed = rayHash(rank^f.rayGrid.w);
    float2 source = f.field.xy+edgePoint(f.rayEdges[seed&3u],rayUnit(seed),f,u.clock);
    // Project the emitting edge through the lens. The destination already
    // belongs to the output grid, so a second deflection would miss the tile.
    float2 flat = source/u.viewport*2-1;
    float2 ndc = flat;
    for (int i=0;i<3;i++) ndc = flat/(1+f.grid.w*dot(ndc,ndc));
    source = (ndc*.5f+.5f)*raster;
    float2 delta = destination-source;
    float span = length(delta);
    if (span<1) return o;
    float2 direction = delta/span;
    float weight = rayUnit(seed+2);
    float reach = flight*(1.34f-.34f*flight);
    float tail = min(reach*span,2+f.rayStyle.z*(.11f+.89f*weight*weight)*span);
    float2 uv = corner(v);
    float width = .86f+.94f*weight;
    float2 px = source+direction*(reach*span-tail*(1-uv.x))
              +float2(-direction.y,direction.x)*((2*uv.y-1)*width);
    o.position = float4(px/raster*float2(2,-2)+float2(-1,1),0,1);
    o.uv = uv;
    float hot = pow(weight,4.f);
    float power = f.rayStyle.y*(.14f+.86f*hot)*smoothstep(0.f,.29f,flight);
    o.tint = float4(mix(f.emission.rgb,float3(.70f,.96f,1),hot*.69f),power);
    return o;
}

fragment float4 tileRayInk(TileRay v [[stage_in]],
                           constant ParticleControls &f [[buffer(1)]],
                           constant Uniforms &u [[buffer(2)]]) {
    float2 q = v.position.xy*u.pixel/u.viewport*2-1;
    q *= 1+f.grid.w*dot(q,q);
    float2 p = (q*.5f+.5f)*u.viewport;
    if (any(abs(q)>1) || !insideParticles(p,f)) return 0;
    float r = length(p-f.field.xy)/max(.01f,f.prism.x*foldScale(f));
    float head = smoothstep(.93f,1.f,v.uv.x);
    float opacity = v.tint.w*(1-abs(2*v.uv.y-1))*smoothstep(1.22f,2.60f,r)
                  * (v.uv.x*v.uv.x*.80f+head);
    return float4(mix(v.tint.rgb,float3(.81f,.99f,1),head*.80f),1)*saturate(opacity);
}

// Map four equal areas to a local writing surface. Short hosts turn this
// surface sideways. The address belongs to the destination, never a scaled
// or cached copy of the source.
float2 writingUV(float2 local, uint lane, bool wide) {
    if (lane == 0) local.y = 1-local.y;
    local.y = (float(lane)+local.y)*.25f;
    return wide ? local.yx : local;
}

// A lobe in the middle of a band tilts the track without cutting a hole
// at either end. This is the inverse of y + k*y*(1-y) used by the nib.
float untilt(float y, float k) {
    return 2*y / (1+k+sqrt(max(0.f,sq(1+k)-4*k*y)));
}

float strokeTime(float2 uv, float rows, float tilt) {
    float y = (uv.y+tilt*(2*uv.x-1)*uv.y*(1-uv.y))*rows;
    float row = min(rows-1.f,floor(y));
    float x = (uint(row)&1) ? 1-uv.x : uv.x;
    return (row+x)/rows;
}

float2 penPosition(float t, float rows, float tilt) {
    float s = t*rows;
    float x = 1-abs(2*fract(s*.5f)-1);
    float y = (floor(s)+.5f+.5f*smoothstep(.84f,1.f,fract(s))
               -.5f*(1-smoothstep(0.f,.16f,fract(s))))/rows;
    return float2(x,untilt(y,tilt*(2*x-1)));
}

// A thin shaft with a short, much brighter tip. Distance here is in flat
// points; the entire stroke, including the tip, follows the host's lens.
float shaft(float2 p, float2 source, float2 tip, float width) {
    float2 v = tip-source;
    float along = saturate(dot(p-source,v)/max(.001f,dot(v,v)));
    float2 off = p-(source+along*v);
    float r2 = dot(off,off)/sq(width);
    if (r2>100.f) return 0;
    float core = exp(-1.65f*r2);
    float2 end = p-tip;
    return (.51f+.56f*along)*(core+.20f*exp(-.066f*r2))
         + 1.05f*exp(-dot(end,end)/(7*sq(width)));
}

// Resonance uses the actual scene to seek a luminous sample in each cell.
// Only the active cell is searched. Completed cells never depend on the
// brightness of a previous value of a counter or chart.
float2 beacon(texture2d<float> scene, float2 tile, float2 count, uint lane, bool wide) {
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    float best = -1;
    float2 selected = .5f;
    for (int i=0;i<9;i++) {
        float2 candidate = .5f+.31f*float2(i%3-1,i/3-1);
        float2 uv = writingUV((tile+candidate)/count,lane,wide);
        float3 rgb = scene.sample(linearClamp,uv,level(0)).rgb;
        float score = max3(rgb.r,rgb.g,rgb.b)-.08f*length(candidate-.5f);
        if (score>best) { best = score; selected = candidate; }
    }
    return selected;
}

float4 writeRaster(float4 live, float2 p, texture2d<float> scene,
                   constant ParticleControls &f, constant Uniforms &u) {
    float e = f.orbit.z;
    bool wide = u.viewport.x>u.viewport.y;
    float2 uv = saturate(p/u.viewport);
    if (wide) uv = uv.yx;
    uint owner = min(uint(4*uv.y),3u);
    uv.y = 4*uv.y-float(owner);
    if (owner==0) uv.y = 1-uv.y;
    bool split = f.fold.w == 2;
    bool resonant = f.fold.w == 3;
    float rows = wide ? 6.f : (split ? 7.f : 11.f);
    float4 laneTime = drawingTimes(e);
    float painted = 0, trace = 0, rays = 0;
    float lit = max3(live.r,live.g,live.b);
    float width = max(.91f*u.pixel,wide ? .55f : .71f);
    for (uint lane=0;lane<4;lane++) {
        float t = laneTime[lane];
        if (t>=1) { if (lane==owner) painted = 1; continue; }
        float reach = smoothstep(0.f,.115f,e-penStarts[lane]);
        if (reach<=0) continue;
        float energy = reach*(1-smoothstep(.966f,1.f,t));
        float2 source = f.field.xy+edgePoint(1+lane*3,.18f+.64f*t,f,u.clock);
        if (split) {
            // Opposite time offsets cancel, so each pair spends exactly the
            // volume of its track even when one nib runs ahead of the other.
            const float lag[] = {.41f,-.56f,.53f,-.38f};
            float offset = lag[lane]*t*(1-t);
            float2 second = f.field.xy+edgePoint(1+lane*3,.89f-.67f*t,f,u.clock);
            for (uint arm=0;arm<2;arm++) {
                float clock = arm ? t+offset : t-offset;
                float slope = ((lane+arm)&1) ? -.39f : .52f;
                float passes = rows+float((lane+arm)%3);
                float2 point = penPosition(clock,passes,slope);
                point.x = .5f+(arm ? .5f : -.5f)*point.x;
                if (owner==lane && uint(uv.x>=.5f)==arm && t>0) {
                    float2 q = float2(abs(2*uv.x-1),uv.y);
                    float age = (clock-strokeTime(q,passes,slope))*passes;
                    painted = smoothstep(-.009f,.009f,age);
                    trace = exp(-abs(age)*13.f)*energy;
                }
                float2 end = writingUV(point,lane,wide)*u.viewport;
                float2 start = arm ? second : source;
                float2 head = mix(start,end,reach);
                float strength = arm ? .72f : .93f;
                rays += energy*strength*shaft(p,start,head,width);
                // Short fan of light behind the moving head. The pen and
                // its tail follow the same turn at the end of every pass.
                float2 trail = penPosition(max(0.f,clock-.10f/passes),passes,slope);
                trail.x = .5f+(arm ? .5f : -.5f)*trail.x;
                float2 tail = mix(start,writingUV(trail,lane,wide)*u.viewport,reach);
                float tailLight = saturate(1-length(p-head)/max(1.f,length(head-tail)));
                rays += energy*tailLight*.54f*exp(-segment(p,head,tail)/(2.3f*width));
            }
            continue;
        }
        float2 point;
        if (resonant) {
            float2 count = wide ? float2(2,4) : float2(6,4);
            float s = t*count.x*count.y;
            float row = floor(s/count.x);
            float col = floor(s-row*count.x);
            float2 tile = float2((uint(row)&1) ? count.x-1-col : col,row);
            float2 target = beacon(scene,tile,count,lane,wide);
            point = (tile+target)/count;
            if (lane==owner) {
                float2 cell = uv*count;
                float2 id = min(count-1,floor(cell));
                float index = id.y*count.x+((uint(id.y)&1) ? count.x-1-id.x : id.x);
                float radius = length(max(target,1-target));
                float age = s-index-length(cell-id-target)/radius;
                painted = t>0 ? smoothstep(-.06f,.01f,age) : 0;
                trace = t>0 ? exp(-abs(age)*7.f)*energy : 0;
            }
        } else {
            point = penPosition(t,rows,0);
            if (lane==owner && t>0) {
                float age = (t-strokeTime(uv,rows,0))*rows;
                painted = smoothstep(-.008f,.008f,age);
                trace = exp(-abs(age)*17.f)*energy;
            }
        }
        float2 end = writingUV(point,lane,wide)*u.viewport;
        rays += energy*shaft(p,source,mix(source,end,reach),width);
    }
    // Only the struck part of a glyph glows. Outside the shafts, holes
    // in the app stay transparent even as the pen moves across them.
    float pen = rays+trace*(.21f*live.a+.85f*lit);
    float3 color = mix(float3(.08f,.72f,1),float3(1),smoothstep(.30f,1.06f,pen));
    return mix(live*painted,float4(color,1),saturate(pen));
}

float4 quench(float4 live, float2 d, float r, float pixel, float e) {
    // First the deflection collapses vertically. Hold one fine horizontal
    // line, pinch it to a phosphor point, then let the point cool in place.
    float flash = smoothstep(writingEnd,lineTime,e);
    float pinch = smoothstep(2.80f,2.99f,e);
    float fall = 1-smoothstep(3.f,darkTime,e);
    float spot = max(1.2f*pixel,.78f);
    float lengthX = mix(1.35f*r,3.4f*r+3.f,flash)*(1-pinch);
    float2 delta = float2(max(0.f,abs(d.x)-lengthX),d.y);
    float beam = length(delta)/mix(spot*.73f,spot*1.48f,pinch);
    // Finite support matters over transparent hosts: even the faintest
    // remaining alpha must contract with the point.
    float halo = exp(-.14f*sq(beam))*(1-smoothstep(3.f,4.6f,beam));
    float value = flash*fall*(exp(-sq(beam))+.39f*halo);
    return mix(live,float4(mix(float3(.16f,.82f,1),float3(1),smoothstep(.28f,.90f,value)),1),saturate(value));
}

// Ray-cast the lattice and the volume with the same rigid transform. Neither
// handoff process requires a bitmap of the other process's window.
float4 prismTransition(float4 front, float4 pixel, texture2d<float> scene,
                       constant ParticleControls &f, constant Uniforms &u) {
    float2 ndc = pixel.xy*u.pixel/u.viewport*2-1;
    ndc *= 1+f.grid.w*dot(ndc,ndc);
    float2 p = (ndc*.5f+.5f)*u.viewport;
    if (!insideParticles(p,f) || any(abs(ndc)>1)) return front;
    float2 d = p-f.field.xy;
    float r = max(u.pixel,f.prism.x*foldScale(f));
    bool incoming = f.orbit.x < 0;
    float e = f.orbit.z;
    float t = incoming ? 1.f : f.fold.y;
    float arrival = incoming ? smoothstep(-1.08f,-.97f,e) : 1-smoothstep(-1.55f,-1.39f,e);
    bool tiles = f.rayGrid.z>0;
    bool drawing = incoming && (tiles || f.fold.w>0);
    float focus = incoming ? 0.f : f.fold.w;
    float unfold = incoming && !drawing ? smoothstep(0.f,1.46f,e) : 0;
    if (tiles && e>=0) {
        if (e<f.rayTime.y) {
            uint2 tile = uint2(pixel.xy)/f.rayGrid.z;
            if (tileRank(tile,f)>=landedTiles(f)) front = 0;
            e = 0;
        } else {
            // Fit the optical close into whatever portion the caller reserved.
            float duration = max(.00001f,f.rayTime.w-f.rayTime.y);
            e = mix(writingEnd,f.rayTime.w,saturate((e-f.rayTime.y)/duration));
        }
    } else if (drawing && e>=0 && e<writingEnd) front = writeRaster(front,p,scene,f,u);
    if (drawing && e>=writingEnd) {
        if (e>=darkTime || length(d)>r*4.f+24.f) return front;
        front = quench(front,d,r,u.pixel,e);
        if (e>=lineTime) return front;
        d.y /= max(.025f,1-smoothstep(writingEnd,lineTime,e));
    }
    float pulseAge = f.event.x;
    float heldPeak = smoothstep(1.24f,1.32f,pulseAge)*(1-smoothstep(1.32f,1.49f,pulseAge));
    float exposure = exp(-sq((t-.835f)/.012f));
    float crossLight = max(exposure,.52f*heldPeak);
    // Two points cross the previously blocked seam. The axial trace holds
    // briefly after its white center has cooled, without moving the figure.
    if (t > .80f && t < .89f) {
        float height = min(f.fold.x*.159f,u.viewport.y*.22f);
        float axial = abs(d.y)/height;
        float core = exp(-sq((t-.836f)/.010f));
        float tail = exp(-sq((t-.843f-.010f*axial)/.014f));
        float radial = abs(d.x)/max(u.pixel,r*.042f);
        float blade = (1-smoothstep(.43f,1.f,axial))*(exp(-radial)*tail+.27f*exp(-radial*.21f)*core);
        front = mix(front,float4(1,.74f+.26f*core,.85f+.15f*core,1),saturate(blade));
        for (int i=0;i<2;i++) {
            float tick = smoothstep(.842f+.009f*i,.870f+.009f*i,t);
            float2 side = (i==0 ? f.contacts.xy : f.contacts.zw)*.79f;
            float2 bead = mix(side,-side*.82f,tick);
            float w = exp(-length(bead-d)/(1.9f*u.pixel))*sin(tick*M_PI_F);
            front = mix(front,float4(1),w);
        }
    }
    float unlocked = smoothstep(.809f,.834f,t);
    float2 lhs = f.contacts.xy*.79f, rhs = f.contacts.zw*.79f;
    float gap = min(length(d-lhs),length(d-rhs))/f.fold.x;
    if (!incoming && f.contactWake) {
        float glint = contactSurface(d,f,u.pixel).y;
        float3 highlight = mix(f.ambient.rgb,float3(1,.26f,.35f),saturate(glint*.82f));
        front = mix(front,float4(highlight,1),saturate(glint*(e>-.87f ? .92f : .60f)));
    } else if (!incoming && f.crossing.y==0 && e<0 && (e>-.50f || (t>.46f && t<.56f))) {
        float age = e>-.50f ? saturate((e+.5f)*2.f) : saturate((t-.46f)*10.f);
        float wave = exp(-sq((gap-.048f*age)/.0022f))*sin(age*M_PI_F);
        front = mix(front,float4(f.ambient.rgb,1),.55f*wave);
    }
    if (t<.082f || arrival<=0 || unfold>=1) return front;
    float dist = length(d);
    float3 ice = mix(f.emission.rgb,float3(.1f,.94f,1),.61f);
    if (crossLight>.001f && abs(d.y)<r) {
        float flare = crossLight*exp(-abs(d.y)/max(1.55f*u.pixel,.057f*r))*(1-smoothstep(0.f,8.f*r,abs(d.x)));
        front = mix(front,float4(ice,1),flare);
    }
    if (dist>r*3.8f) return front;
    float4 glass = 0;
    float edge = 9.f*r;
    bool crossing = !incoming && f.crossing.y>0;
    float seam = crossing ? 0.f : 1-smoothstep(.801f,.823f,t);
    if (dist<2.5f*r) {
        // Start with the prism behind the raster. Keep its projected edges
        // registered with their carriers, then resolve each edge by actual Z.
        float3 corners[8];
        float edgeRegistration = 1.f;
        float prismTime = crossing ? saturate((t-.082f)/max(.01f,f.crossing.x-.082f)) : 1.f;
        float2 chip = floor(p/max(1.f,f.grid.x));
        float grain = crtHash(chip);
        if (crossing && prismTime<1) {
            float scatter = (1-smoothstep(.24f,1.f,prismTime))*f.grid.x;
            d += (float2(grain,crtHash(chip+11.f))-.5f)*scatter*1.38f;
        }
        for (uint k=0;k<8;k++) {
            corners[k] = projectedCorner(k,f,u.clock);
            corners[k].xy = mix(corners[k].xy,float2((k&1)?1:-1,(k&2)?1:-1)*r*.68f,unfold);
        }
        const uint order[] = {0,1,3,2,0};
        for (uint i=0;i<12;i++) {
            uint k = i%4;
            float amount = i<4 ? saturate((t-.082f)*32.f-float(i))
                         : i<8 ? smoothstep(.19f,.37f,t)
                         : saturate((t-.354f)*45.f-float(k));
            if (crossing) amount = 1;
            if (amount<=0) continue;
            float3 a = corners[order[k]+(i>=8?4:0)];
            float3 b = corners[i>=4 && i<8 ? order[k]+4 : order[k+1]+(i>=8?4:0)];
            float dist = segment(d,a.xy,mix(a.xy,b.xy,amount));
            if (dist<edge && crossing) {
                float2 delta = b.xy-a.xy;
                float along = saturate(dot(d-a.xy,delta)/max(.0001f,dot(delta,delta)));
                float z = mix(a.z,b.z,along);
                float at = .48f-.20f*z;
                float formed = smoothstep(at-.24f,at+.14f,prismTime);
                edgeRegistration = mix(.24f*step(grain,prismTime+.14f),1.f,formed);
            }
            edge = min(edge,dist);
        }
        float width = max(.85f*u.pixel,r*.030f);
        float line = 1-smoothstep(.34f*width,1.45f*width,edge);
        float glow = exp(-edge/(width*2.85f))*(1-smoothstep(3.f,7.f,edge/width));
        float gap = seam*(1-smoothstep(.038f,.094f,abs(d.y+.12f*d.x)/r));
        float2 aim = f.pointer.w > 0 ? (f.pointer.xy-f.field.xy)/r : float2(.62f,-.45f);
        float highlight = focus*exp(-.6f*length(aim-d/r));
        glow *= 1+highlight*(1.3f+.57f*cos(2*M_PI_F*fract(411.f*u.clock/256.f)));
        float4 wire = float4(mix(ice,float3(1),line*(.32f+.53f*unlocked)),1)
              *saturate(line+.49f*glow)*(1-gap)*(.72f+.28f*unlocked);
        if (t>.36f && dist<1.94f*r) {
            float3 eye = prismLocal(float3(0,0,f.prism.y),f,u.clock);
            float3 ray = prismLocal(float3(d/foldScale(f),-f.prism.y),f,u.clock);
            float3 inv = copysign(1.f/max(abs(ray),float3(.0001f)),ray);
            float3 a = (-f.prism.x-eye)*inv, b = (f.prism.x-eye)*inv;
            float3 lo = min(a,b), hi = max(a,b);
            float hit = max3(lo.x,lo.y,lo.z);
            if (hit<min3(hi.x,hi.y,hi.z)) {
                float3 q = (eye+hit*ray)/f.prism.x;
                float3 axis = step(float3(hit),lo);
                float3 pattern = abs(fract(q*2+.5f)-.5f)+axis;
                float grid = 1-smoothstep(.025f,.102f,min3(pattern.x,pattern.y,pattern.z));
                float graze = pow(saturate(1-abs(dot(normalize(ray),axis))),3.f);
                float rim = incoming ? 0.f : graze*(1-smoothstep(-1.55f,-.48f,e));
                float3 color = mix(mix(f.emission.rgb,ice,grid),f.ambient.rgb,rim);
                float mark = 1-smoothstep(.06f,.16f,length(q-float3(.49f,-.32f,1)));
                color = mix(color,float3(1),saturate(highlight*.65f+mark*f.fold.z));
                glass = float4(color,1)*(.23f+.33f*grid+.16f*graze)*smoothstep(.36f,.55f,t)*(1-gap);
            }
        }
        if (crossing) wire *= edgeRegistration*smoothstep(0.f,.16f,prismTime);
        glass = wire+glass*(1-wire.a);
    }
    float pulse = .5f+.5f*cos(2*M_PI_F*fract(69.f*u.clock/256.f));
    float power = .73f+.13f*pulse+.19f*focus+.65f*exposure;
    float core = unlocked*(1-smoothstep(.07f,.32f,dist/(power*r)));
    float glow = min(1.f,(unlocked+.17f*smoothstep(.37f,.76f,t))*power*exp(-2.36f*dist/r))*(1-smoothstep(1.4f,1.96f,dist/r));
    if (crossing) {
        float seed = smoothstep(.09f,.29f,t)*(1-smoothstep(.46f,.78f,t));
        glow += .52f*seed*exp(-2.9f*dist/r);
    }
    float4 light = float4(1)*core+float4(ice,1)*glow*(1-core);
    float4 result = (light+glass*(1-light.a))*arrival*(1-unfold);
    return result+front*(1-result.a);
}

fragment float4 crtPostProcess(float4 pixel [[position]], texture2d<float> scene [[texture(0)]],
                               texture2d<float> artwork [[texture(1)]],
                               constant CRTControls &controls [[buffer(0)]],
                               constant ParticleControls &flow [[buffer(1)]],
                               constant Uniforms &u [[buffer(2)]],
                               constant Presentation &a [[buffer(3)]]) {
    if (flow.fold.x > 0) {
        if (flow.orbit.x < 0) {
            float4 live = crtLayer(pixel,scene,controls,flow,u,a,false);
            return prismTransition(live,pixel,scene,flow,u);
        }
        float4 front = 0;
        bool crossing = flow.crossing.y>0;
        float start = crossing ? flow.crossing.x : .45f;
        if (flow.lens.w>0 && flow.fold.y>=start && flow.orbit.z<0)
            front = crtLayer(pixel,artwork,controls,flow,u,a,true);
        float4 live = 0;
        if (flow.fold.y < .59f || flow.keep.z>flow.keep.x) {
            float4 at = pixel;
            if (crossing && flow.lens.w>0 && flow.fold.y>=start && flow.fold.y<.59f) {
                // Pull occupied cells apart at the projected surface, leaving
                // the gaps readable. Use the live relief rather than two
                // contact-centred circles or a silhouette texture.
                float2 ndc = pixel.xy*u.pixel/u.viewport*2-1;
                ndc *= 1+flow.grid.w*dot(ndc,ndc);
                float2 local = (ndc*.5f+.5f)*u.viewport;
                float pitch = max(1.f,flow.grid.x);
                float2 cell = floor(local/pitch);
                float2 uv = (cell+.5f)*pitch/u.viewport;
                float2 dx = float2(1.4f*pitch/u.viewport.x,0);
                float2 dy = float2(0,1.4f*pitch/u.viewport.y);
                constexpr sampler tap(filter::linear,address::clamp_to_zero);
                float2 gradient = float2(artwork.sample(tap,uv+dx).a-artwork.sample(tap,uv-dx).a,
                                         artwork.sample(tap,uv+dy).a-artwork.sample(tap,uv-dy).a);
                float amount = smoothstep(start,start+.033f,flow.fold.y);
                if (readable(local,flow)>0) at.xy += gradient*(2.4f*pitch*amount/u.pixel);
            }
            live = crtLayer(at,scene,controls,flow,u,a,false);
            if (crossing && flow.fold.y<.59f) {
                // Dim, unregistered fragments stay behind bright readouts.
                // The fully resolved marks cover those same pixels.
                float ink = smoothstep(.12f,.59f,max3(live.r,live.g,live.b));
                front *= 1-ink*(1-smoothstep(.34f,.86f,front.a));
            }
        }
        front = prismTransition(front,pixel,scene,flow,u);
        if (flow.event.w > 0) front = exposeCluster(front,pixel.xy,flow,u);
        return front + (1-front.a)*live;
    }
    if (flow.orbit.x > 0 && flow.lens.w > 0) {
        float4 front = crtLayer(pixel, artwork, controls, flow, u, a, true);
        if (flow.formation.x > 0) front = plasmaCore(front,pixel.xy,flow,u);
        if (flow.prism.w > 0) front = refractEmitter(front,pixel.xy,flow,u);
        if (flow.event.w > 0) front = exposeCluster(front,pixel.xy,flow,u);
        // Beyond the last departure, skip all reads of the absorbed screen.
        if (front.a == 1 || (flow.grid.z >= 11 && flow.field.w == 1 && flow.region.z == 0
            && flow.keep.z <= flow.keep.x && flow.limits.x == flow.limits.w)) return front;
        return front + (1-front.a)*crtLayer(pixel, scene, controls, flow, u, a, false);
    }
    return crtLayer(pixel, scene, controls, flow, u, a, false);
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
        if ((s.info.x & (1u<<14)) != 0) {
            d = length(in.point-in.line.xy)-stroke*.5f/(1-in.line.z);
            color.a *= in.line.w;
            b = float4(0);
        } else if ((s.info.x & (1u<<15)) != 0) {
            float2 tail = in.line.xy - s.style.x * s.border.xy;
            d = segment(in.point, in.line.xy, tail) - stroke*.5f;
            color.a *= in.line.w;
            b = float4(0);
        } else {
            d = segment(in.point,in.line.xy,in.line.zw)-stroke*.5f;
            if (color.a == 0) color = b;
        }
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

// One or two steps of the glass pyramid. A step takes the mean of four pixels with one linear sample.
fragment float4 shrinkScene(float4 pixel [[position]], texture2d<float> larger [[texture(0)]],
                            constant uint &steps [[buffer(0)]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    uint2 full = uint2(larger.get_width(), larger.get_height());
    float2 next = float2(max(full >> 1, 1u));
    if (steps == 1) return larger.sample(linear, pixel.xy / next);
    // The second step reads four pixels of the first one. For odd sizes their weights differ.
    float2 middle = pixel.xy / float2(max(full >> 2, 1u)) * next - .5f, low = floor(middle), part = middle - low;
    float4 sum = 0;
    for (uint i = 0; i < 4; ++i) {
        float2 high = float2(i & 1, i >> 1), share = mix(1 - part, part, high);
        sum += share.x * share.y * larger.sample(linear, (clamp(low + high, 0.f, next - 1) + .5f) / next);
    }
    return sum;
}

// A part of a level, up to 4 levels below the source, which holds the picture or a part of another level (`GlassPatch`).
// It reads the pixels that the steps above read one after the other.
struct Shrink { uint2 size; uint level, from; float2 back, shift; float4 box; };
fragment float4 shrinkPatch(float4 pixel [[position]], texture2d<float> source [[texture(0)]],
                            constant Shrink &to [[buffer(0)]]) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float2 at[8], share[8], size = float2(max(to.size >> to.level, 1u));
    at[0] = pixel.xy + to.back;
    share[0] = 1;
    uint count = 1;
    for (uint level = to.level; level > to.from; --level) {
        float2 next = float2(max(to.size >> (level - 1), 1u));
        if (level - 1 == to.from) {
            for (uint i = 0; i < count; ++i) at[i] *= next / size;
            break;
        }
        for (uint i = count; i-- > 0;) {
            float2 middle = at[i] / size * next - .5f, low = floor(middle), part = middle - low;
            at[2*i+1] = min(low + 1, next - 1) + .5f;
            share[2*i+1] = share[i] * part;
            at[2*i] = max(low, 0.f) + .5f;
            share[2*i] = share[i] * (1 - part);
        }
        count *= 2;
        size = next;
    }
    float4 sum = 0;
    for (uint y = 0; y < count; ++y) {
        for (uint x = 0; x < count; ++x) {
            sum += share[x].x * share[y].y * source.sample(linear, clamp(float2(at[x].x, at[y].y) + to.shift, to.box.xy, to.box.zw));
        }
    }
    return sum;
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
float4 glassTent(texture2d<float> picture, float2 uv, float2 step, float lod) {
    constexpr sampler pyramid(address::clamp_to_edge, filter::linear, mip_filter::linear);
    float4 sum = 0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float weight = (x == 0 ? .5f : .25f) * (y == 0 ? .5f : .25f);
            sum += weight * picture.sample(pyramid, uv + float2(x,y) * step, level(lod));
        }
    }
    return sum;
}
// The same for a level of which `levels` holds a part.
float4 glassTent(texture2d<float> levels, constant float4 *part, float2 uv, float2 step) {
    constexpr sampler linear(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 middle = uv * part[0].xy + part[0].zw;
    step *= part[0].xy;
    float4 sum = 0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float weight = (x == 0 ? .5f : .25f) * (y == 0 ? .5f : .25f);
            sum += weight * levels.sample(linear, clamp(middle + float2(x,y) * step, part[1].xy, part[1].zw));
        }
    }
    return sum;
}
float4 glassBlur(texture2d<float> scene, texture2d<float> levels, constant float4 *copies, bool isPatch,
                 float2 uv, float2 texel, float sigmaPixels) {
    float lod = log2(max(1.f, 1.2f * sigmaPixels)), first = copies[0].x;
    float2 step = texel * (1.1f * sigmaPixels);
    if (isPatch) {
        // Here the first entry is the last level of the scene.
        lod = min(lod, first);
        uint level = clamp(uint(lod), 1u, 5u);
        return mix(glassTent(levels, copies + 2*level, uv, step), glassTent(levels, copies + 2*level + 2, uv, step), saturate(lod - level));
    }
    if (first > 0 && lod >= 1) return glassTent(levels, uv, step, lod - first);
    // Below level 1 the scene itself is a part of the mix.
    float4 sharp = glassTent(scene, uv, step, 0);
    return first > 0 ? mix(sharp, glassTent(levels, uv, step, 0), lod) : sharp;
}

float4 glassFace(texture2d<float> scene, texture2d<float> levels, constant float4 *copies, bool isPatch, float2 uv, float2 texel,
                 uint profile, bool dark, float side, float px) {
    float4 face;
    float gain, bias;
    if (profile == 2 || profile == 4) {
        float sigma = profile == 2 ? clamp(side * .19f, 9.3f, 18.7f) : 1.35f;
        face = glassBlur(scene, levels, copies, isPatch, uv, texel, sigma / px);
        // The clear UIKit probe was unchanged between light and dark.
        gain = profile == 2 ? (dark ? .71f : .68f) : .948f;
        bias = profile == 2 ? (dark ? .098f : .277f) : .128f;
    } else {
        // Regular retains some fine contrast even at its broadest diffusion.
        bool mobile = profile == 3;
        float4 fine = glassBlur(scene, levels, copies, isPatch, uv, texel, (mobile ? 5.9f : 4.f) / px);
        float sigma = mobile ? 16.05f : (dark ? 10.f : min(13.5f, 10 + .025f * side));
        float4 broad = glassBlur(scene, levels, copies, isPatch, uv, texel, sigma / px);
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
float4 glassColor(Vertex in, device const Instance *items, constant Uniforms &base, constant Presentation &anim,
                  constant Space *spaces, constant SpatialLayer *layers, float4 pointer, device const float4 *contours,
                  constant float4 *copies, bool isPatch, texture2d<float> scene, texture2d<float> levels) {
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
    // The picture is one pixel when nothing lies behind the glass.
    float4 original = scene.read(min(uint2(in.position.xy), uint2(scene.get_width(), scene.get_height()) - 1));
    float4 blurred;
    if (windowGlass) {
        blurred = s.params.z > 0 ? glassBlur(scene, levels, copies, isPatch, uv, texel, s.params.z / px)
                                 : scene.sample(linearSampler, uv, level(0));
    } else if (profile != 0) {
        blurred = glassFace(scene, levels, copies, isPatch, uv, texel, profile, dark, side, px);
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

// `copies[0].x` is the first level that `levels` holds, or 0 when it holds none.
fragment float4 glassFragment(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                              constant Uniforms &base [[buffer(2)]], constant Presentation &anim [[buffer(3)]],
                              constant Space *spaces [[buffer(4)]], constant SpatialLayer *layers [[buffer(5)]],
                              constant float4 &pointer [[buffer(6)]], device const float4 *contours [[buffer(7)]],
                              constant float4 *copies [[buffer(8)]],
                              texture2d<float> scene [[texture(0)]], texture2d<float> levels [[texture(1)]]) {
    return glassColor(in, items, base, anim, spaces, layers, pointer, contours, copies, false, scene, levels);
}
// Glass on a small panel: `levels` holds only parts of the levels, as `copies` tells (`GlassPatch.table`).
fragment float4 glassPatch(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                           constant Uniforms &base [[buffer(2)]], constant Presentation &anim [[buffer(3)]],
                           constant Space *spaces [[buffer(4)]], constant SpatialLayer *layers [[buffer(5)]],
                           constant float4 &pointer [[buffer(6)]], device const float4 *contours [[buffer(7)]],
                           constant float4 *copies [[buffer(8)]],
                           texture2d<float> scene [[texture(0)]], texture2d<float> levels [[texture(1)]]) {
    return glassColor(in, items, base, anim, spaces, layers, pointer, contours, copies, true, scene, levels);
}

struct Glyph { float4 frame, clip, color, uv; uint scrollGroup, intrinsicColor; };
static_assert(sizeof(Glyph) == 80, "Glyph stride must match GlyphQuad");
struct GlyphVertex {
    uint intrinsicColor [[flat]];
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
    return {g.intrinsicColor,place(point * sp.scale + sp.translate,sp,u,layers),point,g.uv.xy+corner(v)*g.uv.zw,contentClip(g.clip,sp),color};
}
fragment float4 ink(GlyphVertex in [[stage_in]], texture2d<float> atlas [[texture(0)]],
                    constant Uniforms &base [[buffer(2)]],
                      constant Presentation &anim [[buffer(3)]]) {
    Uniforms u = envelope(base,anim);
    if (outside(in.point,in.clip)) discard_fragment();
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    float4 texel = atlas.sample(linearSampler,in.uv);
    return phosphor(premul(in.color) * (in.intrinsicColor ? texel : float4(texel.r)), u);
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

// Two interleaved fields of broken, vertically moving pixels. Follow the
// projection of the visible fragments, not triangle edges or individual UVs.
float3 reliefKey(float2 cell) {
    float3 p = fract(float3(cell.xyx) * float3(.1031f, .1030f, .0973f));
    p += dot(p, p.yzx + 33.33f);
    return fract((p.xxy + p.yzz) * p.zyx);
}

// x: broken blocks, y: bright leading pixels, z: low-intensity fibre.
float3 reliefPackets(float2 p, float pixel, float pitch, float span, float time, int pattern) {
    float x = p.x / pitch;
    float column = floor(x);
    float3 lane = reliefKey(float2(column, 7.f + pitch));
    // A group shares a direction. Adjacent groups can pass in opposite directions.
    float group = floor((column + 1.85f*lane.z) / 3.7f);
    float signY = pattern == 1 ? 1.f : pattern == 2 ? -1.f :
                  (reliefKey(float2(group, 2.71f)).x < .5f ? -1.f : 1.f);
    // Whole cells per second keep the packet identity at the 256 s clock wrap.
    float speed = floor((9.f + 9.f*lane.x)/span + .5f);
    float y = p.y*signY/span - speed*time + lane.y*41.f;
    float cycle = 256.f*speed;
    float2 id = float2(column, floor(y) - cycle*floor(y/cycle));
    float3 key = reliefKey(id);
    float offset = .5f + .22f*(lane.y-.5f) + .25f*(key.y-.5f);
    float dx = abs(fract(x)-offset);
    float w = .08f + .23f*key.z;
    float aa = min(.48f, pixel*.47f/pitch);
    float stroke = 1.f - smoothstep(w-aa,w+aa,dx);
    float s = fract(y);
    float end = .7f + .28f*key.y;
    float start = end - .07f - .70f*key.x*key.x;
    float ay = min(.24f, pixel*.49f/span);
    float segment = smoothstep(start-ay,start+ay,s) * (1.f-smoothstep(end-ay,end+ay,s));
    float cap = smoothstep(end-.16f-ay,end-.16f+ay,s);
    float pulse = smoothstep(.29f,.86f,key.y);
    float grain = fract(floor(s*8.f)*.61803f + key.z);
    float mark = segment * stroke;
    float fibre = (1.f-smoothstep(.04f,.1f+aa,dx)) * key.x;
    return float3(mark*(.36f+.64f*grain)*(.34f+.66f*key.y), mark*pulse*cap, fibre);
}

// Five bits per scanline. 0–9 A–F, ㄱ through ㅎ, ㅏ through ㅣ.
constant uchar reliefLetters[40][7] = {
    {14,17,19,21,25,17,14}, {4,12,4,4,4,4,14},
    {14,17,1,2,4,8,31}, {30,1,1,14,1,1,30},
    {2,6,10,18,31,2,2}, {31,16,16,30,1,1,30},
    {6,8,16,30,17,17,14}, {31,1,2,4,8,8,8},
    {14,17,17,14,17,17,14}, {14,17,17,15,1,2,12},
    {14,17,17,31,17,17,17}, {30,17,17,30,17,17,30},
    {14,17,16,16,16,17,14}, {30,17,17,17,17,17,30},
    {31,16,16,30,16,16,31}, {31,16,16,30,16,16,16},
    {0,31,1,1,1,1,0}, {0,16,16,16,16,31,0},
    {0,31,16,16,16,31,0}, {0,31,1,31,16,31,0},
    {0,31,17,17,17,31,0}, {0,17,17,31,17,31,0},
    {0,4,4,4,10,17,0}, {0,14,17,17,17,14,0},
    {0,31,4,4,10,17,0}, {4,0,31,4,10,17,0},
    {0,31,1,31,1,1,0}, {0,31,16,31,16,31,0},
    {0,31,10,10,10,31,0}, {4,31,0,14,17,17,14},
    {8,8,8,15,8,8,8}, {8,8,15,8,15,8,8},
    {2,2,2,30,2,2,2}, {2,2,30,2,30,2,2},
    {0,0,4,4,4,31,0}, {0,0,10,10,10,31,0},
    {0,31,4,4,4,0,0}, {0,31,10,10,10,0,0},
    {0,0,0,31,0,0,0}, {4,4,4,4,4,4,4}
};

static uint reliefBits(uint seed) {
    seed ^= seed >> 16;
    seed *= 0x7feb352du;
    seed ^= seed >> 15;
    seed *= 0x846ca68bu;
    return seed ^ (seed >> 16);
}

static float reliefRand(uint seed) {
    return float(reliefBits(seed) >> 8) * (1.0f / 16777216.0f);
}

// Screen-space streamlines. Neighbours share the slow bends. Each glyph
// samples the curve once at its centre, keeping the type upright.
static float reliefBend(float x, float y) {
    return 6.5f * sin(0.098f*y + 0.05f*x + 0.39f*sin(0.05f*y))
         +  2.3f * sin(0.23f*y - 0.10f*x)
         +  0.95f * sin(0.45f*y + 0.13f*x);
}

// Invert the lane bend at the candidate cell centre. Only neighbouring
// columns can overlap this pixel. The type stays upright as its centre moves.
static bool glyphMark(float2 point, float density, float seconds, int pattern, float cellPixels,
                      float3 tremor, thread uint &cell, thread float2 &offset) {
    if (density <= 0) return false;
    float guess = point.x / 7.f;
    int closest = int(floor((point.x-reliefBend(guess,point.y/9.f))/7.f));
    for (int k = -1; k <= 1; ++k) {
        int column = closest + k;
        uint lane = uint(column);
        float sign = pattern == 1 || (pattern == 3 && (lane & 1u) == 0) ? 1.f : -1.f;
        int period = int(round(256.f*(4.2f + 2.6f*reliefRand(lane+712))));
        float travel = sign*(seconds*(float(period)/256.f) + 8.f*reliefRand(lane+310));
        int row = int(floor(point.y/9.f - travel));
        float v = float(row) + .5f + travel;
        float x = 7.f*(float(column)+.5f) + reliefBend(float(column), v);
        uint seed = lane*234781u + uint((row % period + period) % period)*31337u;
        float2 center = float2(x,9.f*v);
        if (tremor.x > 0 && reliefRand(seed+71) < tremor.x) {
            float axis = 3.14159265f*reliefRand(seed+96);
            float cycles = round(215.f+480.f*reliefRand(seed+64));
            float phase = 6.2831853f*(reliefRand(seed+203)+cycles*tremor.z/256.f);
            center += float2(cos(axis),sin(axis))*(.72f*tremor.y*sin(phase));
        }
        int2 pixel = int2(floor(point-center+float2(2.5f,3.5f)));
        if (any(pixel < 0) || pixel.x >= 5 || pixel.y >= 7) continue;
        if (reliefRand(seed+88) >= min(.94f,density)) continue;
        uint tick = uint(floor(seconds*1.25f + reliefRand(seed+37)));
        uint symbol = (reliefBits(seed+33)%40 + 17*tick)%40;
        // At panel scale a single output pixel spans multiple strokes.
        // Keep coverage binary and sample the actual letter, even at 1x.
        uint strokes = reliefLetters[symbol][pixel.y];
        if (cellPixels < 3.f) {
            strokes |= uint(reliefLetters[symbol][max(pixel.y-1,0)])
                     | uint(reliefLetters[symbol][min(pixel.y+1,6)]);
            strokes |= (strokes << 1) | (strokes >> 1);
        }
        if ((strokes & (16u >> pixel.x)) != 0) {
            cell = seed;
            offset = (point - float2(x, 9.f*v)) / float2(2.5f, 3.5f);
            return true;
        }
    }
    return false;
}

// Only change radiance inside an existing stroke. Neither the silhouette nor
// the transparent space between strokes depends on the clock. Integer cycles
// per clock wrap keep each cell's envelope continuous at 256 seconds.
static float3 glyphGlint(float3 rgb, uint cell, float2 offset, float seconds, float activity, float intensity) {
    if (reliefRand(cell + 907u) >= activity || intensity <= 0.f) return rgb;
    float rate = 29.f + floor(34.f * reliefRand(cell + 443u));
    float phase = fract(seconds * (rate / 256.f) + reliefRand(cell + 113u));
    float pulse = 1.f - smoothstep(0.f, .095f, abs(phase - .5f));
    if (pulse <= 0.f) return rgb;
    // A few strokes quiver optically as the highlight changes sides. At
    // subpixel sizes even those strokes retain the exact same binary mask.
    uint style = reliefBits(cell + 271u) % 3u;
    float weight = 1.f;
    if (style == 1u) weight = .68f + .32f * offset.x * sin(phase * 84.f);
    if (style == 2u) weight = .55f + .45f * cos(phase * 51.f + offset.y * 3.f);
    float3 hot = saturate(rgb * 1.38f + .13f + rgb.gbr * .38f);
    return mix(rgb, hot, pulse * weight * intensity);
}

float3 reliefInk(float3 rgb, float3 world, float3 normal, float weight, float2 center,
                 float unit, float amount, int pattern, float time, bool particlesOnly, float coverage) {
    float2 uv = (world.xy-center) / unit;
    // Use one projected stencil through all layers of a cutout. Otherwise
    // the next triangle (or a strand behind the face) fills every hole.
    float z = particlesOnly ? 0.f : world.z/unit;
    float t = time * (2.f*M_PI_F/256.f);
    float pixel = max(.005f, (length(dfdx(uv))+length(dfdy(uv)))*.5f);
    // The lateral bends have different wavelengths. There is no horizontal
    // sweep: vertical displacement is carried by each packet's signed clock.
    float2 q = uv;
    q.x += .73f*sin(.12f*uv.y+.21f*uv.x+.08f*z + t*13.f)
         + .39f*sin(.32f*uv.y-.28f*uv.x-.04f*z - t*17.f)
         + .14f*sin(.81f*uv.y+.57f*uv.x + t*29.f);
    if (particlesOnly) {
        // Add side branches at two scales without changing the vertical sign.
        q.x += .58f*sin(.27f*uv.x + .25f*uv.y + t*9.f)
             + .26f*sin(.49f*uv.x - .54f*uv.y + t*23.f);
    } else {
        q.x += .07f*z + .14f*normal.x;
    }
    q.y += 1.4f*sin(.24f*uv.x + .05f*z) + .19f*z;
    float3 main = reliefPackets(q,pixel,.82f,2.f,time,pattern);
    float2 fineUV = uv + float2(.15f*z-q.x*.12f, .3f*z);
    if (particlesOnly) fineUV.x += .74f*(uv.x - q.x);
    float3 fine = reliefPackets(fineUV,pixel,.41f,1.f,time,pattern);
    float3 field = main + fine*.55f;
    float facing = abs(normal.z);
    float value = saturate(weight) * (.42f+.58f*amount) * (.57f+.43f*facing);
    float strength = field.x + .93f*field.y + .21f*field.z;
    float3 hue = rgb/max(.04f, max(rgb.r,max(rgb.g,rgb.b)));
    float3 core = mix(hue,float3(1.f),.18f);
    if (particlesOnly) {
        // Reject the gaps before writing depth. A transparent black pixel
        // in an opaque pass would still hide layers behind the mesh.
        float erosion = 1.f-saturate(coverage);
        if (coverage <= 0.f || weight <= 0.f || strength < .043f + 3.f*erosion*erosion) {
            discard_fragment();
        }
        float light = .32f + .78f*saturate(strength);
        return light*(rgb*.78f + hue*value*.89f) + core*field.y*value*.58f;
    }
    float3 plate = rgb * mix(1.f,.12f+.56f*field.x+.24f*field.z,saturate(weight*2.4f));
    float3 result = plate + value * (hue*strength + core*field.y*.68f);
    return mix(rgb,result,saturate(amount*4.f));
}

// MARK: - 3D meshes (Pass 1: opaque, depth write) and 3D lines (Pass 2: depth-tested, no write)

struct Vertex3D {
    float4 positionEmissive; // xyz position, w emissive
    float4 normal;           // xyz normal, w unlit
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
    float4 params;  // debug depth, near (glyphs: surface opacity or -1), far, opacity
    float4 ink;     // center.xy, world unit, amount
    float4 inkMode; // pattern, animated, particles only, overlay. Anchored: activity, animated, intensity, 2
};
static_assert(sizeof(MeshUniforms) == 192, "MeshUniforms stride must match the Swift MeshUniforms");
struct MeshVertex {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float4 color;
    float emissive;
    float unlit;
    float prismReception;
    float depth;
};
struct ApproachOffsets { float3 primary; float3 secondary; };
vertex MeshVertex mesh3DVertex(uint v [[vertex_id]], device const Vertex3D *vertices [[buffer(0)]],
                               constant Uniforms &base [[buffer(1)]], constant Presentation &a [[buffer(3)]],
                               constant ParticleControls &flow [[buffer(8)]],
                               device const ApproachOffsets *offsets [[buffer(9)]],
                               constant MeshUniforms &m [[buffer(6)]]) {
    Uniforms u = envelope(base, a);
    Vertex3D vx = vertices[v];
    float4 local = float4(vx.positionEmissive.xyz, 1);
    if (flow.fold.x > 0 && flow.orbit.x > 0) {
        // The geometry already carries the authored projection. Additional
        // travel is measured along its depth axis, identically in both passes.
        float depthRank = saturate(vx.positionEmissive.z*150.f*length(m.model[0].xyz)/flow.fold.x/18.f);
        float near = smoothstep(.48f,.89f,depthRank);
        float t = flow.fold.y;
        bool authored = flow.approachCount != 0;
        if (v < flow.approachCount && any(flow.approach > 0)) {
            ApproachOffsets delta = offsets[v];
            float3 shift = delta.primary*flow.approach.x + delta.secondary*flow.approach.y;
            if (all(isfinite(shift))) local.xyz += shift;
        }
        float emergence = smoothstep(.43f,.74f,t+.094f*near);
        // Authored motion replaces the second depth push. Let the rest of
        // the surface emerge behind it without accelerating the near plane.
        if (authored) emergence = mix(emergence,1.f-.62f*flow.approach.x,near);
        float offer = authored ? 1.f : smoothstep(.878f,.968f,t);
        float retreat = smoothstep(-1.55f,-.10f,flow.orbit.z);
        float recession = (1-emergence)*.39f + (1-offer)*near*.19f + retreat*(.45f-.15f*near);
        local.xy /= 1+recession;
        local.y += (1-offer)*near*1.32f - retreat*3.8f;
    }
    float4 clip = m.mvp * local;
    float depth = clip.w;
    clip.xy *= u.scale;
    return {clip, (m.model * local).xyz, (m.model * float4(vx.normal.xyz, 0)).xyz, vx.color,
            vx.positionEmissive.w, step(.5f,vx.normal.w), float(vx.normal.w >= 0 && vx.normal.w <= 1), depth};
}
// Recolor only marks that survived the glyph cutout. The tapered strands
// have no velocity: only their exposure varies, with a still plateau and
// a long release. No color is written into the gaps between strokes.
float3 surfaceAfterglow(float3 pigment, float2 point, constant ParticleControls &flow, float pixel) {
    float4 spot = flow.afterglow;
    float2 p = (point-spot.xy)/spot.z;
    if (abs(p.y) >= 1 || abs(p.x) >= .42f) return pigment;
    float age = spot.w;
    float exposure = smoothstep(0.f,.94f,age)*(1-smoothstep(1.38f,3.2f,age));
    // Keep the light on the surface outside the magnified emitter. This
    // matters on small hosts where a shoulder can overlap the glass.
    if (flow.prism.w > 0) {
        float2 d = abs(point-flow.field.xy);
        float extent = flow.lens.x*flow.lens.y;
        exposure *= smoothstep(1.05f*extent,1.25f*extent,max(d.x,d.y));
    }
    float taper = 1-smoothstep(.12f,1.f,abs(p.y));
    float width = max(.021f, .92f*pixel/spot.z);
    float spine = exp(-sq(p.x/(width*(.45f+.74f*taper))));
    float sliver = exp(-sq((p.x+.056f)/width))*(1-smoothstep(.12f,.59f,abs(p.y-.22f)));
    float side = exp(-sq((p.x-.089f)/width))*(1-smoothstep(.08f,.44f,abs(p.y+.28f)));
    float frost = taper*(.52f*exp(-sq(p.x/.16f)) + .34f*sliver + .25f*side);
    float3 cool = mix(float3(.73f,.31f,.68f),float3(.45f,.78f,.95f),saturate(frost*1.43f));
    float3 dye = mix(pigment,cool,saturate(frost*1.48f));
    float silver = saturate(spine*(1-smoothstep(.56f,1.f,abs(p.y))) + .24f*sliver);
    dye = mix(dye,float3(.91f,.96f,1),silver);
    return mix(pigment,dye,exposure*flow.style.y);
}

fragment float4 mesh3DFragment(MeshVertex in [[stage_in]], constant Uniforms &base [[buffer(2)]],
                               constant ParticleControls &flow [[buffer(8)]],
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
    } else if (in.unlit > .5f) {
        rgb = in.color.rgb;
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
    if (m.inkMode.w > 0) {
        float2 point = (in.position.xy*u.pixel-m.ink.xy)*(7.f/max(.01f,m.ink.z));
        bool surface = m.params.y >= 0;
        float density = saturate(in.emissive)*(surface ? 1.f : saturate(in.color.a))*m.ink.w*m.params.w;
        bool assembling = flow.orbit.x > 0 && flow.lens.w > 0;
        float time = assembling ? flow.orbit.y*256.f : u.clock;
        bool anchored = m.inkMode.w >= 2.f;
        float3 tremor = 0;
        if (m.inkMode.w == 3.f && m.inkMode.y > 0) {
            float gain = assembling ? smoothstep(21.9f,22.f,flow.grid.z) : 1.f;
            // Hold the donor cells steady while the point pass carries them.
            if (flow.event.w > 0 && distance(in.position.xy*u.pixel,flow.convergence.xy) < flow.convergence.z+1)
                gain *= 1-smoothstep(0.f,.09f,flow.event.x)*(1-smoothstep(1.52f,1.6f,flow.event.x));
            tremor = float3(m.inkMode.x,m.inkMode.z*gain,time);
        }
        uint cell = 0;
        float2 offset = 0;
        // Sparse rising lanes only beyond the supplied height. Quantized
        // displacement loops on the orbit clock. The central grid stays put.
        float2 offsetPt = in.position.xy*u.pixel-m.ink.xy;
        float optics = assembling ? flow.prism.w*assemblyLight(flow) : 0;
        float2 plane = 1;
        if (flow.fold.x > 0) {
            float depth = saturate(in.world.z*150.f/flow.fold.x/18.f);
            float release = smoothstep(-1.55f,-.07f,flow.orbit.z);
            float near = smoothstep(.48f,.89f,depth);
            float forward = smoothstep(.45f,.49f,flow.fold.y);
            float arrive = smoothstep(.56f,.72f,flow.fold.y+.035f*depth);
            float exposed = mix(arrive,forward,near)*(1-smoothstep(.25f+.65f*near,.48f+.52f*near,release));
            if (flow.crossing.y>0) {
                plane = crossingAt(in.world.z,flow);
                if (plane.x<=0) discard_fragment();
                // Initially only fragmented groups register. Keep each group
                // fixed in screen coordinates when the update clock stalls.
                float2 tile = floor(offsetPt/max(2.f*u.pixel,flow.grid.x));
                float rank = crtHash(tile+float2(14,27));
                if (rank> .51f+.49f*plane.y) discard_fragment();
                density *= .67f+.33f*plane.y;
            } else {
                if (exposed<=0) discard_fragment();
                density *= exposed;
            }
            float withdraw = 1-smoothstep(.025f,.92f,flow.fold.z+length(offsetPt)/flow.fold.x-.075f);
            float side = flow.pointer.w > 0 ? clamp((flow.pointer.x-flow.field.x)/max(1.f,flow.prism.x*2),-1.f,1.f) : 0.f;
            float response = near*flow.fold.w*(.52f+.33f*side*sign(offsetPt.x));
            optics *= withdraw*(1+response);
        }
        if (optics > 0 && m.inkMode.y > 0 && flow.prism.z > 0) {
            float lane = crtHash(float2(floor(offsetPt.x/1.62f),84.f));
            float lift = smoothstep(1.f,1.37f,-offsetPt.y/flow.prism.z);
            if (lane < .42f && lift > 0) {
                float phase = fract(time/256.f*(38.f+floor(lane*95.f))+lane*54.f);
                float drift = lift*optics;
                point.y += drift*phase*162.f;
                density *= 1-drift*(1-smoothstep(0,.15f,phase)*(1-smoothstep(.84f,1.f,phase)));
            }
        }
        float seconds = !anchored && m.inkMode.y > 0 ? time : 0.f;
        int pattern = anchored ? 3 : int(m.inkMode.x);
        if (!glyphMark(point, density, seconds, pattern, m.ink.z/u.pixel, tremor, cell, offset)) {
            if (!surface || in.color.a <= 0 || m.params.y <= 0) discard_fragment();
            // Reconstruct a short falloff from adjacent strokes on this
            // visible triangle. No rear samples or screen-space blur pass.
            float weight = .65f;
            float step = 7.f*u.pixel/m.ink.z;
            for (int k = 0; k < 4; ++k) {
                float2 delta = (k < 2 ? float2(step,0) : float2(0,step)) * ((k & 1) ? -1.f : 1.f);
                if (glyphMark(point+delta,density,seconds,pattern,m.ink.z/u.pixel,tremor,cell,offset))
                    weight += .0875f;
            }
            float alpha = saturate(in.color.a * m.params.y * m.params.w * m.ink.w * weight);
            float3 tint = in.color.rgb;
            if (flow.fold.x > 0) {
                alpha *= smoothstep(.50f,.77f,flow.fold.y)*(1-smoothstep(-1.51f,-.56f,flow.orbit.z));
                tint = mix(flow.ambient.rgb,tint,saturate(optics));
            }
            return float4(saturate(tint),1) * (alpha * u.alpha * plane.x * plane.y);
        }
        float3 color = in.color.rgb;
        if (assembling && flow.emission.a > 0) {
            float reflectance = assemblyLight(flow)*(.80f+.20f*orbitPulse(flow.orbit.y));
            if (flow.fold.x > 0) reflectance = saturate(optics*(.91f+.09f*orbitPulse(flow.orbit.y)));
            color = mix(flow.ambient.rgb,color,reflectance);
            if (optics > 0 && in.prismReception > 0) {
                // Intersect two moving sheets of light with the relief. Work
                // on covered strokes only. No glass or fog between particles.
                float3 rel = float3(offsetPt,in.world.z*.28f)/max(1.f,flow.prism.x*flow.lens.y);
                float3 ray = prismLocal(rel,flow,u.clock);
                float scan = .5f+.5f*cos(offsetPt.y*3.08f);
                float3 lines = abs(fract(ray*.48f)-.5f);
                float web = 1-smoothstep(.015f,.102f,min(lines.x,lines.y));
                float atten = 1-smoothstep(1.55f,7.f,length(rel));
                float pulse = orbitPulse(flow.orbit.y);
                float interference = web*atten*(.18f+.82f*scan)*(.34f+.66f*pulse);
                float3 hue = float3(.06f,.76f,1.f);
                float spark = smoothstep(.63f,.93f,color.b)*(.24f+.69f*pulse);
                // Occasional channel split at the interface with the emitter.
                // A few cells catch it at a time, without shifting coverage.
                float gate = smoothstep(.8f,1.13f,length(rel))*(1-smoothstep(1.25f,2.1f,length(rel)));
                float glint = fract(time*1.25f+reliefRand(cell+125u));
                float split = gate*smoothstep(.6f,1.18f,flow.event.x)*(1-smoothstep(1.32f,1.52f,flow.event.x))*(1-smoothstep(0,.14f,glint));
                float3 sparkColor = (cell & 1u) == 0u ? hue : float3(1,.06f,.26f);
                float gain = optics*in.prismReception;
                color = saturate(color + gain*(interference*hue+spark*float3(.32f,.32f,.25f)+split*sparkColor));
                color.b = saturate(color.b+.12f*scan*gain);
            }
        }
        if (m.inkMode.w == 2.f && m.inkMode.y > 0) {
            color = glyphGlint(color, cell, offset, time, m.inkMode.x, m.inkMode.z);
        }
        if (assembling && anchored && m.inkMode.y > 0 && flow.afterglow.z > 0) {
            color = surfaceAfterglow(color, in.position.xy*u.pixel, flow, u.pixel);
        }
        return float4(color,1) * (u.alpha*plane.x);
    }
    if (m.params.x == 0 && m.inkMode.x > 0 && (in.emissive > 0 || m.inkMode.z > 0)) {
        rgb = reliefInk(rgb, in.world, n, in.emissive, m.ink.xy, m.ink.z, m.ink.w,
                        int(m.inkMode.x), m.inkMode.y > 0 ? u.clock : 0.f, m.inkMode.z > 0, in.color.a);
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

// MARK: - Ordered point-cloud transitions

struct MorphPair { float4 source, target; };
struct MorphUniforms {
    float4 frame, clip, phase, split, motion, gather, color, accent, geometry, options;
};
struct MorphVertex {
    float4 position [[position]];
    float2 point, uv;
    float4 color, clip;
    float edge;
};

vertex MorphVertex morphVertex(uint v [[vertex_id]], uint i [[instance_id]],
        device const MorphPair *pairs [[buffer(0)]], constant Uniforms &base [[buffer(1)]],
        constant Presentation &a [[buffer(3)]], constant Space *spaces [[buffer(4)]],
        constant SpatialLayer *layers [[buffer(5)]], constant MorphUniforms &m [[buffer(6)]]) {
    Uniforms u = envelope(base,a);
    Space sp = spaces[uint(m.geometry.w)];
    MorphPair pair = pairs[i];
    bool reverse = m.phase.w > 0;
    float4 src = reverse ? pair.target : pair.source;
    float4 dst = reverse ? pair.source : pair.target;
    float2 start = src.xy*m.geometry.x, end = dst.xy*m.geometry.x;
    float2 span = m.frame.zw * float2(.43f,.39f) * m.options.y;
    float s = m.phase.x, t = m.phase.y, g = m.phase.z;
    float j = pair.source.w, k = pair.target.w, tau = 6.2831853f;
    float angle = tau*j;
    float2 ray = float2(cos(angle), sin(angle));
    float2 p = start;
    float airborne = 0;
    if (s > 0) {
        // One continuous flight curve runs underneath both endpoint blends.
        float theta = tau*(t*m.options.x + j + .11f*k);
        float r = .56f + .29f*k + .095f*sin(3*theta - 4*tau*t*m.options.x);
        float2 orbit = r*float2(cos(theta),sin(theta));
        float swirl = theta + tau*(.75f*k + t);
        float2 vortex = (.045f + .89f*abs(2*t-1)*abs(2*t-1)*sqrt(k))*float2(cos(swirl),sin(swirl));
        float2 wave = float2(2*j-1, .55f*sin(tau*(1.5f*j-2*t)) + .42f*(k-.5f));
        float2 freeFlight = .91f*float2(sin(angle + tau*(.5f+k)*t), cos(tau*(k + (.5f+j)*t)));
        float2 flight = m.motion.x*orbit + m.motion.y*vortex + m.motion.z*wave + m.motion.w*freeFlight;

        float delay = m.options.z;
        float sweep = saturate(.5f + start.x/m.frame.z);
        float release = dot(m.split.xyz, float3(smoothstep(delay*src.z, delay*src.z+1-delay, s),
                                                  smoothstep(0.f,1.f,s),
                                                  smoothstep(delay*sweep, delay*sweep+1-delay, s)));
        float2 kick = m.split.y*ray*(.45f+.5f*k) + m.split.z*float2(.72f, .36f*sin(angle+5*s));
        p = mix(start, span*flight, release) + span*kick*(4*release*(1-release));

        float settle = smoothstep(0.f,1.f,g);
        float trace = smoothstep(delay*dst.z, delay*dst.z+1-delay,g);
        float arrival = mix(settle,trace,m.gather.x);
        // A damped overshoot with zero displacement and slope at both ends.
        float spring = m.gather.z*m.options.w*6*g*g*(1-g)*(1-g)*sin(2*tau*g);
        p = mix(p,end,arrival+spring);
        airborne = release*(1-arrival);
    }
    float4 color = mix(m.color,m.accent,smoothstep(.25f,.95f,k)*(.18f+.82f*airborne));
    color.a *= saturate(m.geometry.z)*(1-airborne*(.18f+.32f*j));
    float px = u.pixel/max(sp.scale,1e-6f);
    float radius = max(.5f*px, m.geometry.y*(1-airborne*(.16f+.39f*j)));
    float2 uv = (2*corner(v)-1)*(radius+.5f*px);
    float2 point = m.frame.xy + .5f*m.frame.zw + p + uv;
    return {place(point*sp.scale+sp.translate,sp,u,layers),point,uv/radius,
            phosphor(premul(color),u),contentClip(m.clip,sp),.5f*px/radius};
}

fragment float4 morphFragment(MorphVertex in [[stage_in]]) {
    if (outside(in.point,in.clip)) discard_fragment();
    return in.color*(1-smoothstep(1-in.edge,1+in.edge,length(in.uv)));
}
