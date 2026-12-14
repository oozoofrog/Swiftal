import Metal
import SwiftalCore

// Each field has the same 16-byte alignment and stride in Swift and Metal.
struct Instance {
    var frame: SIMD4<Float>
    var clip: SIMD4<Float>
    var fill: SIMD4<Float>
    var border: SIMD4<Float>
    var style: SIMD4<Float>
    var params: SIMD4<Float>
    var info: SIMD4<UInt32>

    init(_ p: RenderPrimitive) {
        frame = p.frame.vector
        clip = p.clipRect.vector
        fill = p.fill.simd
        border = p.borderColor.simd
        style = .init(p.cornerRadius, p.borderWidth, p.glowRadius, p.opacity)
        params = .init(p.param0, p.param1, p.param2, p.param3)
        info = .init(p.kind.rawValue, 0, 0, 0)
    }
}

extension Rect2D {
    var vector: SIMD4<Float> { .init(x, y, width, height) }
}

struct SwiftalShaders {
    let shapes, text, spark: MTLRenderPipelineState

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: Self.source, options: nil)
        func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        shapes = try pipeline("shapeVertex", "shape")
        text = try pipeline("glyphVertex", "ink")
        spark = try pipeline("shapeVertex", "wave")
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Instance {
        float4 frame, clip, fill, border, style, params;
        uint4 info;
    };
    struct Uniforms {
        float2 viewport;
        float pixel, flash;
        float2 scale;
        float brightness, alpha;
    };
    struct Vertex {
        float4 position [[position]];
        float2 point;
        uint index [[flat]];
        float pixel [[flat]];
    };
    float2 corner(uint v) { return float2(v & 1, v >> 1); }
    float4 project(float2 p, constant Uniforms &u) {
        // Scale in clip space, where the viewport center is the origin.
        float2 ndc = p / u.viewport * float2(2,-2) + float2(-1,1);
        return float4(ndc * u.scale, 0, 1);
    }
    float4 phosphor(float4 color, constant Uniforms &u) {
        color.rgb = min(color.rgb * u.brightness + u.flash * color.a, float3(color.a));
        return color * u.alpha;
    }
    bool outside(float2 p, float4 rect) {
        return any(p < rect.xy) || any(p >= rect.xy + rect.zw);
    }
    vertex Vertex shapeVertex(uint v [[vertex_id]], uint i [[instance_id]],
                       device const Instance *items [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
        Instance s = items[i];
        float2 lo = s.frame.xy, hi = lo + s.frame.zw;
        float pad = u.pixel + 3 * max(0.f,s.style.z);
        if (s.info.x == 4) {
            lo = min(s.params.xy, s.params.zw);
            hi = max(s.params.xy, s.params.zw);
            pad += s.style.y * .5;
        }
        if (s.info.x == 6) pad = 0;
        float2 p = mix(lo-pad,hi+pad,corner(v));
        return {project(p,u),p,i,u.pixel};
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
    fragment float4 shape(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                          constant Uniforms &u [[buffer(2)]]) {
        Instance s = items[in.index];
        if (outside(in.point,s.clip)) discard_fragment();
        float2 size = s.frame.zw*.5f, p = in.point-s.frame.xy-size;
        float2 q = abs(p)-size;
        float radius = min(size.x,size.y);
        float r = clamp(s.style.x,0.f,max(radius,0.f)), stroke = max(0.f,s.style.y);
        float d = box(q+r)-r;
        float4 color = s.fill, b = s.border, a = s.params;
        float px = in.pixel;
        switch (s.info.x) {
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
            d = segment(in.point,a.xy,a.zw)-stroke*.5f;
            if (color.a == 0) color = b;
            stroke = 0;
            break;
        case 5:
            color.a *= saturate(a.y);
            break;
        }
        float outer = coverage(d,px);
        float inner = coverage(d+stroke,px);
        float4 body = premul(color)*inner + premul(b)*(outer-inner);
        if (s.info.x == 5) {
            float2 uv = p/max(size,px);
            float rim = saturate(.5f-.38f*(uv.x+uv.y))*saturate(a.x)*exp(-abs(d+px)*.6f/px);
            body = mix(body,float4(outer),rim);
        }
        float4 light = stroke > 0 && b.a > 0 ? b : color;
        return phosphor((body + premul(light)*halo(d,s.style.z)*(1-outer))*saturate(s.style.w), u);
    }

    struct Glyph { float4 frame, clip, color, uv; };
    struct GlyphVertex {
        float4 position [[position]];
        float2 point, uv;
        float4 clip [[flat]], color [[flat]];
    };
    vertex GlyphVertex glyphVertex(uint v [[vertex_id]], uint i [[instance_id]],
                                   device const Glyph *items [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
        Glyph g = items[i];
        float2 point = g.frame.xy+corner(v)*g.frame.zw;
        return {project(point,u),point,g.uv.xy+corner(v)*g.uv.zw,g.clip,g.color};
    }
    fragment float4 ink(GlyphVertex in [[stage_in]], texture2d<float> atlas [[texture(0)]],
                        constant Uniforms &u [[buffer(2)]]) {
        if (outside(in.point,in.clip)) discard_fragment();
        constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
        return phosphor(premul(in.color)*atlas.sample(linearSampler,in.uv).r, u);
    }

    fragment float4 wave(Vertex in [[stage_in]], device const Instance *items [[buffer(0)]],
                         device const float *values [[buffer(1)]],
                         constant Uniforms &u [[buffer(2)]]) {
        Instance s = items[in.index];
        if (outside(in.point,s.clip)) discard_fragment();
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
    """
}
