// The same spherical projection, advection and relief shading run in a
// Direct3D pixel shader and a Metal compute kernel. All input maps are UNORM.
#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
#define BLEND mix
#define FRACT fract
#define TEX(t,uv) t.sample(terrainSampler, uv, level(0.0f))
#else
#define BLEND lerp
#define FRACT frac
#define TEX(t,uv) t.SampleLevel(terrainSampler, uv, 0.0f)
#endif

struct Settings {
    float4 camera;   // sin(latitude), cos(latitude), centre longitude, inverse radius
    float4 view;     // width, height, progress, max displacement in radians
    float4 gridA;    // texel spacing and offset of first node
    float4 gridB;
    float4 climate;  // molten, snowball, vegetation, recent geography
    float4 surface;  // early crust, southern snow, dry interior, recent polar snow
    float4 motion;   // ice masks A/B, cooling, transition to solid crust
};

float limit01(float x) { return clamp(x, 0.0f, 1.0f); }
float3 band(float3 a, float3 b, float x) { return BLEND(a, b, limit01(x)); }
float sq(float n) { return n*n; }
float grain(float2 p) {
    float3 n = FRACT(float3(p.x, p.y, p.x) * float3(0.1031f, 0.11369f, 0.13787f));
    n += dot(n, n.yzx + 19.19f);
    return FRACT((n.x+n.y)*n.z);
}

// Keep detail attached to the moving surface. Interpolate a small noise
// lattice, including across the date line. Independent subpixel hashes
// shimmer during slow pans, especially near the limb of the globe.
float surfaceDetail(float2 uv) {
    float2 samplePoint = uv*float2(540,270);
    float2 p = floor(samplePoint);
    float2 f = FRACT(samplePoint);
    f = f*f*(3.0f-2.0f*f);
    float left = p.x >= 540.0f ? p.x-540.0f : p.x;
    float right = left >= 539.0f ? 0.0f : left+1.0f;
    float row = BLEND(grain(float2(left,p.y)), grain(float2(right,p.y)), f.x);
    float nextRow = BLEND(grain(float2(left,p.y+1)), grain(float2(right,p.y+1)), f.x);
    return BLEND(row,nextRow,f.y) - 0.5f;
}

float3 skyColor(float2 pixel, float distanceFromRim, float magma) {
    float halo = 1.0f/(1.0f + 17.0f*distanceFromRim);
    float3 base = float3(6, 15, 29);
    base += BLEND(float3(14,77,146), float3(227,65,6), magma)*sq(halo);
    base += BLEND(float3(24,81,79), float3(120,95,27), magma)*limit01(1.0f-distanceFromRim*130.0f);
    float star = grain(floor(pixel));
    return base + float3(140,180,220)*limit01((star-0.9986f)*620.0f);
}

// East and north span the tangent plane at the actual surface location.
// Follow a great circle to each source time, then sample elevation there.
float3 advance(float3 n, float3 velocity, float fraction) {
    float speed = length(velocity);
    float arc = speed*fraction;
    return n*cos(arc) + velocity*(sin(arc)/max(speed, 0.000001f));
}

float2 sphericalUV(float3 n) {
    return float2(0.5f + atan2(n.y, n.x) * 0.1591549431f,
                  0.5f - asin(clamp(n.z, -1.0f, 1.0f)) * 0.3183098862f);
}

float2 lookupUV(float2 globeUV, float4 grid) {
    return float2(globeUV.x + grid.z, globeUV.y*(1.0f-2.0f*grid.w) + grid.w);
}

float patchWeight(float2 ll, float2 location, float2 extent) {
    float2 d = (ll-location)/extent;
    return (1.0f-dot(d,d))*1.8f;
}

float aridity(float2 ll, float altitude, Settings s) {
    float lon = ll.x * 0.01745329252f;
    float lat = ll.y * 0.01745329252f;
    float a = sin(3.0f*lon + 8.0f*lat) + 0.7f*sin(7.0f*lon - 9.0f*lat);
    float b = sin(13.0f*lon + 17.0f*lat) + 0.6f*sin(23.0f*lon - 19.0f*lat);
    float belt = abs(ll.y + a*4.8f + b*2.4f + (altitude-0.28f)*13.0f);
    float dry = (1.0f - abs(belt-26.0f)*0.05f)*s.surface.z + b*0.08f + (altitude-0.25f)*0.55f;
    float today = max(patchWeight(ll,float2(-111,34),float2(16,14)),
                      patchWeight(ll,float2(-70,-24),float2(7,14)));
    today = max(today, patchWeight(ll,float2(134,-25),float2(24,15)));
    today = max(today, patchWeight(ll,float2(18,-23),float2(12,10)));
    today = max(today, patchWeight(ll,float2(12,23),float2(40,14)));
    today = max(today, patchWeight(ll,float2(48,25),float2(24,12)));
    today = max(today, patchWeight(ll,float2(82,42),float2(36,12)));
    return BLEND(limit01(dry), limit01(today), s.climate.w);
}

float3 lavaColor(float heat, float slope, float sun, float rim) {
    float3 rock = band(float3(33,28,44),float3(112,62,49),heat*2.0f);
    rock *= (0.36f+0.91f*sun)*(1.0f+slope);
    float3 fire = band(float3(154,22,9),float3(255,82,10),(heat-0.36f)*3.2f);
    fire = band(fire,float3(255,174,38),(heat-0.65f)*4.5f);
    fire = band(fire,float3(255,247,175),(heat-0.83f)*6.0f);
    float3 tint = band(rock, fire, (heat-0.26f)*4.0f) + float3(157,34,1)*sq(rim);
    return band(tint,float3(255,188,73),sq(sq(rim)));
}

float3 terrainColor(float2 ll, float3 eye, float altitude, float slope, float ice,
                    float heat, float noiseValue, Settings s) {
    float sun = max(0.0f, dot(eye,float3(-0.46f,0.51f,0.76f)));
    float rim = 1.0f-eye.z;
    float3 magma = lavaColor(heat+0.043f*noiseValue, slope, sun, rim);
    if (s.climate.x >= 1.0f) return magma;

    float h = abs(altitude)/128.0f;
    float land = smoothstep(-1.15f,1.15f,altitude);
    float3 lowland = band(float3(41,143,102),float3(153,178,105),h*1.35f);
    lowland = band(lowland,float3(222,168,103),aridity(ll, h, s));
    lowland = band(lowland,float3(184,144,107),(h-0.32f)*2.0f);
    float3 barren = band(float3(223,184,125),float3(147,77,51),h*2.0f);
    barren = BLEND(barren,band(float3(92,63,63),float3(215,117,62),h*2.4f),s.surface.x);
    float3 rock = BLEND(barren,lowland,s.climate.z);
    float polar = (abs(ll.y)-66.0f)*0.1f+h*0.65f;
    if (ll.y > 60.0f && ll.x > -62.0f && ll.x < -23.0f) polar += 0.46f;
    if (ll.y < -63.0f) polar += 0.70f;
    float snow = max(limit01(polar)*s.surface.w,limit01((-ll.y-65.0f)*0.11f+h*0.66f)*s.surface.y);
    rock = band(rock,float3(229,246,249),max(snow,(h-0.69f)*4.0f));
    rock *= 1.0f + clamp(slope*1.18f,-0.38f,0.48f) + noiseValue*0.14f;

    float3 sea = band(float3(49,194,190),float3(15,103,166),h*2.7f);
    sea = band(sea,float3(8,42,99),(h-0.32f)*2.1f);
    sea = BLEND(sea, float3(10,73,82), s.surface.x*0.31f);
    sea *= 1.0f + slope*0.62f + noiseValue*0.04f;
    float glint = max(0.0f,dot(eye,float3(-0.35f,0.32f,0.88f)));
    sea += float3(29,50,44)*sq(sq(sq(sq(sq(glint)))));
    float3 color = BLEND(sea,rock,land);
    float3 frost = BLEND(float3(158,210,237),float3(240,250,255),land);
    float amount = BLEND(limit01((abs(ll.y)+6.0f)*0.045f+h*0.48f),0.88f,land);
    color = BLEND(color,frost*(1.0f+slope*0.65f+noiseValue*0.07f),s.climate.y*amount);
    color = BLEND(color,float3(218,241,250)*(1.0f+0.67f*slope+noiseValue*0.04f),ice);
    float2 spacing = float2(30,15);
    float2 lineDist = abs(ll-round(ll/spacing)*spacing);
    float lineWidth = max(0.22f, 65.0f*s.camera.w);
    float grid = limit01(1.0f-min(lineDist.x,lineDist.y)/lineWidth);
    color = band(color,float3(161,232,245),0.17f*grid*limit01(eye.z*6.0f));
    color *= 0.42f+0.69f*sun;
    color += float3(8,42,75)*sq(rim);
    color = band(color,float3(117,222,255),sq(sq(rim))*(0.60f+0.4f*sun));
    float cooling = s.climate.x + (heat-0.5f)*s.motion.z*0.64f;
    return band(color,magma,cooling);
}

#ifdef __METAL_VERSION__
kernel void drawGlobe(texture2d<float> first [[texture(0)]],
                      texture2d<float> last [[texture(1)]],
                      texture2d<float> flow [[texture(2)]],
                      texture2d<float,access::write> result [[texture(3)]],
                      constant Settings &args [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= result.get_width() || gid.y >= result.get_height()) return;
    constexpr sampler terrainSampler(coord::normalized, s_address::repeat,
                                     t_address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid)+0.5f) / float2(result.get_width(),result.get_height());
    Settings s = args;
#else
Texture2D first : register(t0);
Texture2D last : register(t1);
Texture2D flow : register(t2);
SamplerState terrainSampler : register(s1);
cbuffer Params : register(b1) { Settings args; };
float4 psMain(float4 position: SV_POSITION, float4 tint: COLOR, float2 uv: TEXCOORD0) : SV_TARGET {
    Settings s = args;
#endif
    float2 pixel = uv*s.view.xy;
    float2 p = (pixel-s.view.xy*0.5f)*float2(1,-1)*s.camera.w;
    float d2 = dot(p,p);
    float3 color;
    if (d2 > 1.0f) {
        color = skyColor(pixel, sqrt(d2)-1.0f, s.climate.x);
    } else {
        float z = sqrt(max(0.0f,1.0f-d2));
        float forward = z*s.camera.y-p.y*s.camera.x;
        float latitude = asin(clamp(p.y*s.camera.y+z*s.camera.x,-1.0f,1.0f));
        float longitude = s.camera.z + atan2(p.x,forward);
        float2 geo = float2(FRACT(0.5f+longitude*0.1591549431f),0.5f-latitude*0.3183098862f);
        float2 a = geo, b = geo;
        float f = s.view.z;
        float2 field = TEX(flow,geo).rg*255.0f-128.0f;
        if (s.view.w > 0.0f && f > 0.0f) {
            float ca = cos(latitude), sa = sin(latitude);
            float co = cos(longitude), so = sin(longitude);
            float3 n = float3(ca*co,ca*so,sa);
            float3 east = float3(-so,co,0);
            float3 north = float3(-sa*co,-sa*so,ca);
            float3 tangent = (east*field.x+north*field.y)*(s.view.w/127.0f);
            a = sphericalUV(advance(n,tangent,-f));
            b = sphericalUV(advance(n,tangent,1.0f-f));
        }
        float textureValue = BLEND(surfaceDetail(a),surfaceDetail(b),f);
        textureValue *= smoothstep(0.0f,0.5f,z)*smoothstep(0.0f,0.33f,cos(latitude));
        a = lookupUV(a,s.gridA);
        b = lookupUV(b,s.gridB);
        float2 dx = float2(s.gridA.x,0);
        float2 dy = float2(0,s.gridA.y);
        float hA = TEX(first,a).r;
        float sA = (TEX(first,a+dx).r-TEX(first,a-dx).r) + (TEX(first,a+dy).r-TEX(first,a-dy).r);
        dx.x = s.gridB.x;
        dy.y = s.gridB.y;
        float hB = TEX(last,b).r;
        float sB = (TEX(last,b+dx).r-TEX(last,b-dx).r) + (TEX(last,b+dy).r-TEX(last,b-dy).r);
        float elevation = BLEND(hA,hB,f);
        float heat = BLEND(hA,hB,f);
        if (s.motion.w > 0.0f) { elevation = hB; heat = hA; }
        float slope = clamp(BLEND(sA,sB,f)*1.53f,-0.36f,0.49f);
        float ice = 0.0f;
        if (s.motion.x + s.motion.y > 0.0f) {
            float edge = BLEND(field.x,field.y,f);
            if (s.motion.x < 0.5f) edge = field.y;
            if (s.motion.y < 0.5f) edge = field.x;
            ice = smoothstep(-2.0f,2.0f,edge)*BLEND(s.motion.x,s.motion.y,f);
        }
        float2 ll = (geo-0.5f)*float2(360,-180);
        color = terrainColor(ll,float3(p,z),elevation*255.0f-127.5f,slope,ice,heat,textureValue,s);
    }
    float4 rgba = float4(clamp(color/255.0f,0.0f,1.0f),1.0f);
#ifdef __METAL_VERSION__
    result.write(rgba,gid);
#else
    return rgba*tint;
#endif
}
