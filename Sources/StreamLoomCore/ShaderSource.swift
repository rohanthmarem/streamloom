enum ShaderSource {
    static let thumbnailWidth = 64
    static let thumbnailHeight = 36

    static let pipeline = #"""
#include <metal_stdlib>
using namespace metal;

struct RepairUniforms {
    float4 params0;
    float4 params1;
};

struct GradeUniforms {
    float3x3 rec709ToP3;
    float3x3 p3ToLMS;
    float3x3 lmsToP3;
    float3x3 lmsToLab;
    float3x3 labToLMS;
    float4 luminance;
    float4 params0;
    float4 params1;
};

struct FinishUniforms {
    float3x3 rec709ToP3;
    float4 params0;
    float4 params1;
};

struct BlendUniforms {
    float4 params0;
};

constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);

inline float luma709(float3 c) {
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

inline float srgbToLinear(float v) {
    float a = fabs(v);
    float linear = a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4);
    return v < 0 ? -linear : linear;
}

inline float linearToSrgb(float v) {
    float a = fabs(v);
    float encoded = a <= 0.0031308 ? a * 12.92 : 1.055 * pow(a, 1.0 / 2.4) - 0.055;
    return v < 0 ? -encoded : encoded;
}

inline float3 srgbToLinear3(float3 c) {
    return float3(srgbToLinear(c.r), srgbToLinear(c.g), srgbToLinear(c.b));
}

inline float3 linearToSrgb3(float3 c) {
    return float3(linearToSrgb(c.r), linearToSrgb(c.g), linearToSrgb(c.b));
}

inline uint pcgHash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline float hash2(uint2 p, uint seed) {
    uint h = pcgHash(p.x ^ pcgHash(p.y ^ pcgHash(seed)));
    return float(h & 0x00ffffffu) / 16777216.0;
}

inline float cubeRoot(float v) {
    return sign(v) * pow(fabs(v), 1.0 / 3.0);
}

inline float3 oklabFromLinearP3(float3 rgb, constant GradeUniforms& u) {
    float3 lms = u.p3ToLMS * rgb;
    float3 root = float3(cubeRoot(lms.x), cubeRoot(lms.y), cubeRoot(lms.z));
    return u.lmsToLab * root;
}

inline float3 linearP3FromOklab(float3 lab, constant GradeUniforms& u) {
    float3 root = u.labToLMS * lab;
    return u.lmsToP3 * (root * root * root);
}

inline float3 lchFromLab(float3 lab) {
    float chroma = sqrt(lab.y * lab.y + lab.z * lab.z);
    float hue = atan2(lab.z, lab.y) * 57.29577951308232;
    if (hue < 0) { hue += 360.0; }
    return float3(lab.x, chroma, hue);
}

inline float3 labFromLch(float3 lch) {
    float radians = lch.z * 0.017453292519943295;
    return float3(lch.x, lch.y * cos(radians), lch.y * sin(radians));
}

inline float hueWindow(float hue, float center, float halfWidth, float feather) {
    float delta = fmod(fabs(hue - center), 360.0);
    if (delta > 180.0) { delta = 360.0 - delta; }
    return 1.0 - smoothstep(halfWidth, halfWidth + feather, delta);
}

inline float skinMask(float3 lch) {
    float hue = hueWindow(lch.z, 52.0, 20.0, 16.0);
    float chromaGate = smoothstep(0.015, 0.04, lch.y) * (1.0 - smoothstep(0.17, 0.24, lch.y));
    float lightnessGate = smoothstep(0.18, 0.32, lch.x) * (1.0 - smoothstep(0.93, 0.99, lch.x));
    return hue * chromaGate * lightnessGate;
}

inline float turfMask(float3 lch) {
    return hueWindow(lch.z, 138.0, 22.0, 18.0) * smoothstep(0.03, 0.08, lch.y);
}

inline float vibranceGain(float chroma, float vibrance, float skin, float protection) {
    float level = min(chroma / 0.26, 1.0);
    float muted = (1.0 - level) * (1.0 - level);
    return 1.0 + vibrance * muted * (1.0 - skin * protection);
}

inline float softKnee(float value, float knee, float limit) {
    if (value <= knee) { return value; }
    float span = limit - knee;
    float excess = value - knee;
    return knee + span * excess / (span + excess);
}

inline float turfRolloff(float original, float boosted, float weight) {
    float boost = max(boosted - original, 0.0);
    float saturationGuard = smoothstep(0.06, 0.18, original);
    float limited = boost * (1.0 - weight * saturationGuard);
    float ceiling = max(original, softKnee(original + limited, 0.2, 0.32));
    return min(original + limited, ceiling);
}

inline float shadowRecovery(float lightness, float amount) {
    float shoulder = 1.0 - lightness;
    return lightness + amount * lightness * shoulder * shoulder * shoulder * shoulder * 1.6;
}

inline float microContrast(float lightness, float localMean, float amount) {
    float detail = lightness - localMean;
    float midtone = 4.0 * lightness * (1.0 - lightness);
    float bounded = detail / (1.0 + fabs(detail) * 8.0);
    return max(lightness + amount * bounded * midtone, 0.0);
}

inline bool insideUnitGamut(float3 rgb) {
    return min(rgb.r, min(rgb.g, rgb.b)) >= -1e-4 && max(rgb.r, max(rgb.g, rgb.b)) <= 1.0 + 1e-4;
}

inline float gamutFitScale(float lightness, float2 ab, constant GradeUniforms& u) {
    if (insideUnitGamut(linearP3FromOklab(float3(lightness, ab), u))) { return 1.0; }
    float low = 0.0;
    float high = 1.0;
    for (int i = 0; i < 8; i++) {
        float mid = (low + high) * 0.5;
        if (insideUnitGamut(linearP3FromOklab(float3(lightness, ab * mid), u))) { low = mid; } else { high = mid; }
    }
    return low;
}

inline float itmoMap(float y, float protection, constant GradeUniforms& u) {
    float threshold = u.params1.y;
    if (y <= threshold) { return y; }
    float x = min((y - threshold) / (1.0 - threshold), 1.0);
    float lift = (u.params1.z - 1.0) * (1.0 - clamp(protection, 0.0, 1.0));
    return y + lift * pow(x, u.params1.w);
}

inline float4 gradePixel(float3 linear709, float localMean, bool useLocalMean, constant GradeUniforms& u) {
    float3 p3 = u.rec709ToP3 * clamp(linear709, 0.0, 1.0);
    float3 lab = oklabFromLinearP3(p3, u);
    float3 lch = lchFromLab(lab);
    float skin = skinMask(lch);
    float gain = vibranceGain(lch.y, u.params0.x, skin, u.params0.y);
    float chroma = lch.y * gain;
    float turf = turfMask(lch) * u.params0.z;
    if (turf > 0.0) {
        chroma = turfRolloff(lch.y, chroma, turf);
    }
    float lightness = shadowRecovery(lch.x, u.params0.w * (1.0 - skin * 0.5));
    if (useLocalMean) {
        lightness = microContrast(lightness, localMean, u.params1.x * (1.0 - skin * u.params0.y));
    }
    lightness = min(lightness, 1.0);
    float2 ab = lch.y > 1e-6 ? lab.yz * (chroma / lch.y) : float2(0.0);
    ab *= gamutFitScale(lightness, ab, u);
    float3 graded = clamp(linearP3FromOklab(float3(lightness, ab), u), 0.0, 1.0);
    float y = dot(graded, u.luminance.xyz);
    float gainHDR = y > 1e-5 ? itmoMap(y, skin * u.params0.y, u) / y : 1.0;
    return float4(graded * gainHDR, skin);
}

kernel void analyze_luma_thumbnail(texture2d<float, access::sample> source [[texture(0)]],
                                   device float* thumbnail [[buffer(0)]],
                                   constant uint2& gridSize [[buffer(1)]],
                                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= gridSize.x || gid.y >= gridSize.y) { return; }
    float2 cell = 1.0 / float2(gridSize);
    float total = 0.0;
    for (int sy = 0; sy < 4; sy++) {
        for (int sx = 0; sx < 4; sx++) {
            float2 uv = (float2(gid) + (float2(sx, sy) + 0.5) / 4.0) * cell;
            total += luma709(source.sample(linearClamp, uv).rgb);
        }
    }
    thumbnail[gid.y * gridSize.x + gid.x] = total / 16.0;
}

inline float3 readClamped(texture2d<float, access::read> tex, int2 p) {
    int2 limit = int2(tex.get_width(), tex.get_height()) - 1;
    return tex.read(uint2(clamp(p, int2(0), limit))).rgb;
}

inline float3 deblockAxis(texture2d<float, access::read> source, int2 position, int2 axis, float strength) {
    int coordinate = axis.x != 0 ? position.x : position.y;
    int limit = axis.x != 0 ? int(source.get_width()) : int(source.get_height());
    int phase = coordinate & 7;
    int boundary;
    int distance;
    float side;
    if (phase < 2) {
        boundary = coordinate - phase;
        distance = phase;
        side = 1.0;
    } else if (phase > 5) {
        boundary = coordinate + (8 - phase);
        distance = 7 - phase;
        side = -1.0;
    } else {
        return float3(0.0);
    }
    if (boundary < 2 || boundary > limit - 2) { return float3(0.0); }
    int2 across = position - axis * (coordinate - boundary);
    float3 p1 = readClamped(source, across - axis * 2);
    float3 p0 = readClamped(source, across - axis);
    float3 q0 = readClamped(source, across);
    float3 q1 = readClamped(source, across + axis);
    float lp1 = luma709(p1);
    float lp0 = luma709(p0);
    float lq0 = luma709(q0);
    float lq1 = luma709(q1);
    float stepSize = fabs(lp0 - lq0);
    float activity = max(fabs(lp1 - lp0), fabs(lq1 - lq0));
    bool macroblock = (boundary & 15) == 0;
    float alpha = (macroblock ? 0.075 : 0.055) * (0.5 + strength);
    float beta = 0.022 * (0.5 + strength);
    if (stepSize >= alpha || activity >= beta || stepSize < 0.0005) { return float3(0.0); }
    float confidence = 1.0 - smoothstep(alpha * 0.5, alpha, stepSize);
    float weight = (distance == 0 ? 0.375 : 0.125) * strength * confidence * (macroblock ? 1.15 : 1.0);
    return (q0 - p0) * weight * -side;
}

kernel void deblock(texture2d<float, access::read> source [[texture(0)]],
                    texture2d<float, access::write> destination [[texture(1)]],
                    constant RepairUniforms& u [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= destination.get_width() || gid.y >= destination.get_height()) { return; }
    int2 position = int2(gid);
    float3 color = source.read(gid).rgb;
    float strength = u.params0.x;
    if (strength > 0.0) {
        color += deblockAxis(source, position, int2(1, 0), strength);
        color += deblockAxis(source, position, int2(0, 1), strength);
    }
    destination.write(float4(color, 1.0), gid);
}

kernel void deband_linearize(texture2d<float, access::sample> source [[texture(0)]],
                             texture2d<float, access::write> destination [[texture(1)]],
                             constant RepairUniforms& u [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= destination.get_width() || gid.y >= destination.get_height()) { return; }
    float2 size = float2(source.get_width(), source.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float3 center = source.sample(linearClamp, uv).rgb;
    float3 result = center;
    float strength = u.params0.y;
    uint seed = uint(u.params0.w);
    if (strength > 0.0) {
        float radius = mix(4.0, 16.0, hash2(gid, seed)) * (0.5 + strength * 0.5);
        float angle = hash2(gid, seed + 977u) * 6.2831853;
        float2 offsetA = float2(cos(angle), sin(angle)) * radius;
        float2 offsetB = float2(-offsetA.y, offsetA.x);
        float3 a = source.sample(linearClamp, uv + offsetA / size).rgb;
        float3 b = source.sample(linearClamp, uv - offsetA / size).rgb;
        float3 c = source.sample(linearClamp, uv + offsetB / size).rgb;
        float3 d = source.sample(linearClamp, uv - offsetB / size).rgb;
        float3 spread = max(max(fabs(a - center), fabs(b - center)), max(fabs(c - center), fabs(d - center)));
        float maxSpread = max(spread.r, max(spread.g, spread.b));
        float threshold = mix(1.2, 3.5, strength) * u.params0.z;
        float blend = 1.0 - smoothstep(threshold * 0.6, threshold, maxSpread);
        result = mix(center, (a + b + c + d) * 0.25, blend);
    }
    float dither = (hash2(gid, seed + 4099u) + hash2(gid, seed + 7919u) - 1.0) * u.params1.z;
    result += float3(dither);
    destination.write(float4(srgbToLinear3(result), 1.0), gid);
}

kernel void linear_to_yuv420(texture2d<float, access::read> source [[texture(0)]],
                             texture2d<float, access::write> lumaPlane [[texture(1)]],
                             texture2d<float, access::write> chromaPlane [[texture(2)]],
                             constant uint2& frameSize [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    uint2 base = gid * 2;
    if (base.x >= frameSize.x || base.y >= frameSize.y) { return; }
    float3 sum = float3(0.0);
    int2 limit = int2(source.get_width(), source.get_height()) - 1;
    for (uint dy = 0; dy < 2; dy++) {
        for (uint dx = 0; dx < 2; dx++) {
            uint2 p = base + uint2(dx, dy);
            float3 rgb = linearToSrgb3(clamp(source.read(uint2(clamp(int2(p), int2(0), limit))).rgb, 0.0, 1.0));
            if (p.x < frameSize.x && p.y < frameSize.y) {
                lumaPlane.write(float4((16.0 + 219.0 * luma709(rgb)) / 255.0), p);
            }
            sum += rgb;
        }
    }
    float3 average = sum * 0.25;
    float y = luma709(average);
    float cb = (average.b - y) / 1.8556;
    float cr = (average.r - y) / 1.5748;
    chromaPlane.write(float4((128.0 + 224.0 * cb) / 255.0, (128.0 + 224.0 * cr) / 255.0, 0.0, 0.0), gid);
}

kernel void yuv420_to_linear(texture2d<float, access::read> lumaPlane [[texture(0)]],
                             texture2d<float, access::sample> chromaPlane [[texture(1)]],
                             texture2d<float, access::write> destination [[texture(2)]],
                             uint2 gid [[thread_position_in_grid]]) {
    uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) { return; }
    float y = (lumaPlane.read(gid).r * 255.0 - 16.0) / 219.0;
    float2 chromaUV = (float2(gid / 2) + 0.5) / float2(chromaPlane.get_width(), chromaPlane.get_height());
    float2 chroma = chromaPlane.sample(linearClamp, chromaUV).rg;
    float cb = (chroma.x * 255.0 - 128.0) / 224.0;
    float cr = (chroma.y * 255.0 - 128.0) / 224.0;
    float3 rgb = float3(y + 1.5748 * cr, y - 0.1873 * cb - 0.4681 * cr, y + 1.8556 * cb);
    destination.write(float4(srgbToLinear3(clamp(rgb, 0.0, 1.0)), 1.0), gid);
}

kernel void yuv420_guided_to_linear(texture2d<float, access::read> lumaPlane [[texture(0)]],
                                    texture2d<float, access::sample> chromaPlane [[texture(1)]],
                                    texture2d<float, access::sample> referenceLuma [[texture(2)]],
                                    texture2d<float, access::sample> referenceChroma [[texture(3)]],
                                    texture2d<float, access::write> destination [[texture(4)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) { return; }
    float2 uv = (float2(gid) + 0.5) / float2(size);
    float2 chromaUV = (float2(gid / 2) + 0.5) / float2(chromaPlane.get_width(), chromaPlane.get_height());
    float2 enhancedChroma = chromaPlane.sample(linearClamp, chromaUV).rg;
    float2 sourceChroma = referenceChroma.sample(linearClamp, uv).rg;
    float drift = length(enhancedChroma - sourceChroma) * 255.0;
    float fallback = smoothstep(4.0, 9.0, drift);
    float lumaValue = mix(lumaPlane.read(gid).r, referenceLuma.sample(linearClamp, uv).r, fallback);
    float2 chroma = mix(enhancedChroma, sourceChroma, fallback);
    float y = (lumaValue * 255.0 - 16.0) / 219.0;
    float cb = (chroma.x * 255.0 - 128.0) / 224.0;
    float cr = (chroma.y * 255.0 - 128.0) / 224.0;
    float3 rgb = float3(y + 1.5748 * cr, y - 0.1873 * cb - 0.4681 * cr, y + 1.8556 * cb);
    destination.write(float4(srgbToLinear3(clamp(rgb, 0.0, 1.0)), 1.0), gid);
}

kernel void hud_protect(texture2d<float, access::sample> interpolated [[texture(0)]],
                        texture2d<float, access::sample> anchor [[texture(1)]],
                        texture2d<float, access::sample> staticMask [[texture(2)]],
                        texture2d<float, access::write> destination [[texture(3)]],
                        constant BlendUniforms& u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) { return; }
    float2 uv = (float2(gid) + 0.5) / float2(size);
    float protection = clamp(staticMask.sample(linearClamp, uv).r * u.params0.x, 0.0, 1.0);
    float3 moving = interpolated.sample(linearClamp, uv).rgb;
    float3 still = anchor.sample(linearClamp, uv).rgb;
    destination.write(float4(mix(moving, still, protection), 1.0), gid);
}

kernel void grade(texture2d<float, access::sample> source [[texture(0)]],
                  texture2d<float, access::write> destination [[texture(1)]],
                  constant GradeUniforms& u [[buffer(0)]],
                  uint2 gid [[thread_position_in_grid]]) {
    uint2 size = uint2(destination.get_width(), destination.get_height());
    if (gid.x >= size.x || gid.y >= size.y) { return; }
    float2 texel = 1.0 / float2(source.get_width(), source.get_height());
    float2 uv = (float2(gid) + 0.5) / float2(size);
    float3 center = source.sample(linearClamp, uv).rgb;
    float radius = u.luminance.w;
    float meanY = 0.0;
    for (int i = 0; i < 8; i++) {
        float angle = float(i) * 0.7853981634;
        float2 offset = float2(cos(angle), sin(angle)) * radius * texel;
        float3 tap = clamp(u.rec709ToP3 * clamp(source.sample(linearClamp, uv + offset).rgb, 0.0, 1.0), 0.0, 1.0);
        meanY += dot(tap, u.luminance.xyz);
    }
    float localMean = cubeRoot(meanY / 8.0) * 0.9995;
    destination.write(gradePixel(center, localMean, u.params1.x > 0.0, u), gid);
}

inline float valueNoise(float2 p, uint seed) {
    float2 cell = floor(p);
    float2 f = p - cell;
    uint2 c = uint2(int2(cell) + int2(65536));
    float a = hash2(c, seed);
    float b = hash2(c + uint2(1, 0), seed);
    float c2 = hash2(c + uint2(0, 1), seed);
    float d = hash2(c + uint2(1, 1), seed);
    float2 w = f * f * (3.0 - 2.0 * f);
    return mix(mix(a, b, w.x), mix(c2, d, w.x), w.y);
}

kernel void finish(texture2d<float, access::sample> graded [[texture(0)]],
                   texture2d<float, access::sample> before [[texture(1)]],
                   texture2d<float, access::write> destination [[texture(2)]],
                   constant FinishUniforms& u [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    float2 outSize = float2(destination.get_width(), destination.get_height());
    if (float(gid.x) >= outSize.x || float(gid.y) >= outSize.y) { return; }
    float2 uv = (float2(gid) + 0.5) / outSize;
    float wipe = u.params0.w;
    if (wipe >= 0.0) {
        float dividerX = wipe * outSize.x;
        if (fabs(float(gid.x) + 0.5 - dividerX) < 1.5 && wipe > 0.0 && wipe < 1.0) {
            destination.write(float4(0.85, 0.85, 0.85, 1.0), gid);
            return;
        }
        if (float(gid.x) + 0.5 < dividerX) {
            float3 raw = srgbToLinear3(before.sample(linearClamp, uv).rgb);
            destination.write(float4(clamp(u.rec709ToP3 * raw, 0.0, 1.0), 1.0), gid);
            return;
        }
    }
    float2 texel = 1.0 / float2(graded.get_width(), graded.get_height());
    float3 e = graded.sample(linearClamp, uv).rgb;
    float3 result = e;
    float sharpness = u.params0.x;
    if (sharpness > 0.0) {
        float3 b = graded.sample(linearClamp, uv + float2(0.0, -texel.y)).rgb;
        float3 d = graded.sample(linearClamp, uv + float2(-texel.x, 0.0)).rgb;
        float3 f = graded.sample(linearClamp, uv + float2(texel.x, 0.0)).rgb;
        float3 h = graded.sample(linearClamp, uv + float2(0.0, texel.y)).rgb;
        float3 mn = min(e, min(min(b, d), min(f, h)));
        float3 mx = max(e, max(max(b, d), max(f, h)));
        float norm = max(max(mx.r, max(mx.g, mx.b)), 1.0);
        float3 nmn = mn / norm;
        float3 nmx = mx / norm;
        float3 amp = sqrt(clamp(min(nmn, 2.0 - nmx) / max(nmx, float3(1e-5)), 0.0, 1.0));
        float3 w = amp * (-1.0 / mix(8.0, 5.0, clamp(sharpness, 0.0, 1.0)));
        float3 sharp = ((e + (b + d + f + h) * w) / norm) / (1.0 + 4.0 * w);
        result = clamp(sharp * norm, mn, mx);
    }
    float grain = u.params0.y;
    if (grain > 0.0) {
        float y = dot(result, float3(0.2289746, 0.6917385, 0.0792869));
        float perceptual = pow(clamp(y, 0.0, 1.0), 1.0 / 3.0);
        float weight = smoothstep(0.0, 0.16, perceptual) * pow(1.0 - min(perceptual, 1.0), 0.75);
        float2 grainCoordinate = float2(gid) / 1.35;
        uint seed = uint(u.params0.z);
        float n = (valueNoise(grainCoordinate, seed) + valueNoise(grainCoordinate * 1.93 + 17.0, seed + 31u)) - 1.0;
        result *= 1.0 + grain * 0.6 * n * weight;
    }
    destination.write(float4(max(result, 0.0), 1.0), gid);
}

kernel void encode_display(texture2d<float, access::read> source [[texture(0)]],
                           texture2d<float, access::write> destination [[texture(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= destination.get_width() || gid.y >= destination.get_height()) { return; }
    float3 c = clamp(source.read(gid).rgb, 0.0, 1.0);
    destination.write(float4(linearToSrgb3(c), 1.0), gid);
}

kernel void probe_oklab_roundtrip(device const float4* input [[buffer(0)]],
                                  device float4* lab [[buffer(1)]],
                                  device float4* roundTrip [[buffer(2)]],
                                  constant GradeUniforms& u [[buffer(3)]],
                                  uint gid [[thread_position_in_grid]]) {
    float3 p3 = input[gid].rgb;
    float3 l = oklabFromLinearP3(p3, u);
    float3 lch = lchFromLab(l);
    lab[gid] = float4(l, skinMask(lch));
    roundTrip[gid] = float4(linearP3FromOklab(labFromLch(lch), u), 0.0);
}

kernel void probe_grade(device const float4* input [[buffer(0)]],
                        device float4* output [[buffer(1)]],
                        constant GradeUniforms& u [[buffer(2)]],
                        uint gid [[thread_position_in_grid]]) {
    output[gid] = gradePixel(input[gid].rgb, 0.0, false, u);
}
"""#
}
