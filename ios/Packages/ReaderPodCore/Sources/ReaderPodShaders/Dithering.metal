#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Exact Bayer ordered dithering matrices from @paper-design/shaders (dithering.ts)
constant int BAYER_2X2[4] = { 0, 2, 3, 1 };

constant int BAYER_4X4[16] = {
     0,  8,  2, 10,
    12,  4, 14,  6,
     3, 11,  1,  9,
    15,  7, 13,  5
};

constant int BAYER_8X8[64] = {
     0, 32,  8, 40,  2, 34, 10, 42,
    48, 16, 56, 24, 50, 18, 58, 26,
    12, 44,  4, 36, 14, 46,  6, 38,
    60, 28, 52, 20, 62, 30, 54, 22,
     3, 35, 11, 43,  1, 33,  9, 41,
    51, 19, 59, 27, 49, 17, 57, 25,
    15, 47,  7, 39, 13, 45,  5, 37,
    63, 31, 55, 23, 61, 29, 53, 21
};

constant float TWO_PI_F = 6.28318530718;

static float hash11(float p) {
    p = fract(p * 0.3183099) + 0.1;
    p *= p + 19.19;
    return fract(p * (p + p));
}

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float3 mod289(float3 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
static float2 mod289(float2 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
static float3 permute(float3 x) { return mod289(((x * 34.0) + 1.0) * x); }

// 2D Simplex Noise matching @paper-design/shaders
static float snoise(float2 v) {
    const float4 C = float4(0.211324865405187, 0.366025403784439, -0.577350269189626, 0.024390243902439);
    float2 i = floor(v + dot(v, C.yy));
    float2 x0 = v - i + dot(i, C.xx);
    float2 i1 = (x0.x > x0.y) ? float2(1.0, 0.0) : float2(0.0, 1.0);
    float4 x12 = x0.xyxy + C.xxzz;
    x12.xy -= i1;
    i = mod289(i);
    float3 p = permute(permute(i.y + float3(0.0, i1.y, 1.0)) + i.x + float3(0.0, i1.x, 1.0));
    float3 m = max(0.5 - float3(dot(x0, x0), dot(x12.xy, x12.xy), dot(x12.zw, x12.zw)), 0.0);
    m = m * m;
    m = m * m;
    float3 x = 2.0 * fract(p * C.www) - 1.0;
    float3 h = abs(x) - 0.5;
    float3 ox = floor(x + 0.5);
    float3 a0 = x - ox;
    m *= 1.79284291400159 - 0.85373472095314 * (a0 * a0 + h * h);
    float3 g;
    g.x = a0.x * x0.x + h.x * x0.y;
    g.yz = a0.yz * x12.xz + h.yz * x12.yw;
    return 130.0 * dot(m, g);
}

static float getSimplexNoise(float2 uv, float t) {
    float noise = 0.5 * snoise(uv - float2(0.0, 0.3 * t));
    noise += 0.5 * snoise(2.0 * uv + float2(0.0, 0.32 * t));
    return noise;
}

static float getBayerValue(float2 uv, int size) {
    int2 pos = int2(fract(uv / float(size)) * float(size));
    pos = clamp(pos, int2(0), int2(size - 1));
    int index = pos.y * size + pos.x;
    if (size == 2) {
        return float(BAYER_2X2[index]) / 4.0;
    } else if (size == 4) {
        return float(BAYER_4X4[index]) / 16.0;
    } else if (size == 8) {
        return float(BAYER_8X8[index]) / 64.0;
    }
    return 0.0;
}

/// 1:1 Native Metal port of @paper-design/shaders `dithering` (https://shaders.paper.design/dithering)
/// Shapes: 1=simplex, 2=warp, 3=dots, 4=wave, 5=ripple, 6=swirl, 7=sphere
/// Types:  1=random, 2=2x2 Bayer, 3=4x4 Bayer, 4=8x8 Bayer
[[ stitchable ]] half4 paperDithering(
    float2 position,
    [[maybe_unused]] half4 currentColor,
    float2 size,
    float time,
    float pixelSize,
    float scale,
    float shapeType,
    float ditherType,
    half4 colorBack,
    half4 colorFront
) {
    float t = 0.5 * time;
    float2 res = max(size, float2(1.0));
    float pxSize = max(pixelSize, 1.0);

    // Flip Y to match WebGL coordinate convention (bottom-up)
    float2 fragCoord = float2(position.x, res.y - position.y);
    float2 pxSizeUV = (fragCoord - 0.5 * res) / pxSize;
    float2 canvasPixelizedUV = (floor(pxSizeUV) + 0.5) * pxSize;
    float2 normalizedUV = canvasPixelizedUV / res;
    float2 ditheringNoiseUV = canvasPixelizedUV;

    float safeScale = max(scale, 0.05);
    float2 shapeUV = normalizedUV;

    if (shapeType > 3.5) {
        float minDim = min(res.x, res.y);
        float2 objectWorldScale = res / max(minDim, 1.0);
        shapeUV *= objectWorldScale;
        shapeUV /= safeScale;
    } else {
        shapeUV = (canvasPixelizedUV / safeScale);
    }

    float shape = 0.0;
    if (shapeType < 1.5) {
        // 1: Simplex noise (calm, slow organic drift — exact @paper-design/shaders dithering.ts)
        shapeUV *= 0.0035;
        shape = 0.5 + 0.5 * getSimplexNoise(shapeUV, t);
        shape = smoothstep(0.32, 0.92, shape);
    } else if (shapeType < 2.5) {
        // 2: Warp (exact @paper-design/shaders dithering.ts frequency)
        shapeUV *= 0.003;
        for (float i = 1.0; i < 6.0; i += 1.0) {
            shapeUV.x += 0.6 / i * cos(i * 2.5 * shapeUV.y + t);
            shapeUV.y += 0.6 / i * cos(i * 1.5 * shapeUV.x + t);
        }
        shape = 0.15 / max(0.001, abs(sin(t - shapeUV.y - shapeUV.x)));
        shape = smoothstep(0.02, 1.0, shape);
    } else if (shapeType < 3.5) {
        // 3: Dots
        shapeUV *= 0.08;
        float stripeIdx = floor(2.0 * shapeUV.x / TWO_PI_F);
        float rnd = hash11(stripeIdx * 10.0);
        rnd = sign(rnd - 0.5) * pow(0.1 + abs(rnd), 0.4);
        shape = sin(shapeUV.x) * cos(shapeUV.y - 5.0 * rnd * t);
        shape = pow(abs(shape), 6.0);
    } else if (shapeType < 4.5) {
        // 4: Sine wave
        shapeUV *= 4.0;
        float wave = cos(0.5 * shapeUV.x - 2.0 * t) * sin(1.5 * shapeUV.x + t) * (0.75 + 0.25 * cos(3.0 * t));
        shape = 1.0 - smoothstep(-1.0, 1.0, shapeUV.y + wave);
    } else if (shapeType < 5.5) {
        // 5: Ripple
        float dist = length(shapeUV);
        shape = sin(pow(dist, 1.7) * 7.0 - 3.0 * t) * 0.5 + 0.5;
    } else if (shapeType < 6.5) {
        // 6: Swirl
        float l = length(shapeUV);
        float angle = 6.0 * atan2(shapeUV.y, shapeUV.x) + 4.0 * t;
        float twist = 1.2;
        float offset = 1.0 / pow(max(l, 1e-6), twist) + angle / TWO_PI_F;
        float mid = smoothstep(0.0, 1.0, pow(l, twist));
        shape = mix(0.0, fract(offset), mid);
    } else {
        // 7: Sphere (default showcase on shaders.paper.design/dithering)
        shapeUV *= 2.0;
        float d = 1.0 - pow(length(shapeUV), 2.0);
        float3 pos = float3(shapeUV, sqrt(max(0.0, d)));
        float3 lightPos = normalize(float3(cos(1.5 * t), 0.8, sin(1.25 * t)));
        shape = 0.5 + 0.5 * dot(lightPos, pos);
        shape *= step(0.0, d);
    }

    int dType = int(floor(ditherType));
    float dithering = 0.0;
    if (dType == 1) {
        dithering = step(hash21(ditheringNoiseUV), shape);
    } else if (dType == 2) {
        dithering = getBayerValue(pxSizeUV, 2);
    } else if (dType == 3) {
        dithering = getBayerValue(pxSizeUV, 4);
    } else {
        dithering = getBayerValue(pxSizeUV, 8);
    }

    dithering -= 0.5;
    float resMask = step(0.5, shape + dithering);

    // SwiftUI `.color(...)` arguments arrive premultiplied in Metal.
    // Composite `colorFront` over `colorBack` cleanly without double-multiplying alpha.
    half3 fgOverBg = colorFront.rgb + colorBack.rgb * (half(1.0) - colorFront.a);
    half3 outRgb = mix(colorBack.rgb, fgOverBg, half(resMask));
    return half4(outRgb, half(1.0));
}

/// Horizontal-only Liquid Glass capsule lens with real RGB chromatic dispersion on left/right caps
/// and mathematically zero vertical (top/bottom) refraction.
[[ stitchable ]] half4 horizontalGlassLens(
    float2 position,
    SwiftUI::Layer layer,
    float2 center,
    float2 halfSize,
    float strength,
    float isDarkMode
) {
    if (strength <= 0.001) {
        return layer.sample(position);
    }

    float2 p = position - center;
    float r = halfSize.y;
    float straightHalf = max(halfSize.x - r, 0.0);
    float2 q = float2(max(abs(p.x) - straightHalf, 0.0), abs(p.y));
    float dist = length(q) - r;

    if (dist >= 0.75) {
        return layer.sample(position);
    }

    float aa = smoothstep(0.75, -0.75, dist);

    // Horizontal-only edge bevel factor (0 in flat center, ramps smoothly to 1 at left/right caps)
    float nx = clamp(p.x / max(halfSize.x, 1.0), -1.0, 1.0);
    float edge = smoothstep(0.28, 0.98, abs(nx));
    float curve = edge * edge;
    float dir = (nx >= 0.0) ? 1.0 : -1.0;

    // Horizontal-only optical bend + RGB chromatic prism dispersion (Y displacement strictly 0.0)
    float bendX = -dir * curve * 11.5 * strength * aa;
    float disp = curve * 4.8 * strength * aa;

    half4 sampleR = layer.sample(float2(position.x + bendX + disp, position.y));
    half4 sampleG = layer.sample(float2(position.x + bendX, position.y));
    half4 sampleB = layer.sample(float2(position.x + bendX - disp, position.y));

    half alpha = max(sampleR.a, max(sampleG.a, sampleB.a));
    half3 rgb = half3(sampleR.r, sampleG.g, sampleB.b);

    // Clean borderless translucent lens interior (zero artificial rim stroke)
    half darkFactor = half(clamp(isDarkMode, 0.0, 1.0));
    half3 darkBody = half3(0.14h, 0.14h, 0.16h) * half(0.38 * strength * aa);
    half3 lightBody = half3(0.0h, 0.0h, 0.0h) * half(0.06 * strength * aa);
    half3 glassBody = mix(lightBody, darkBody, darkFactor);

    half3 outRGB = rgb + glassBody * (1.0h - alpha);
    half baseGlassAlpha = half(mix(0.07, 0.34, clamp(isDarkMode, 0.0, 1.0)) * strength * aa);
    half outAlpha = max(alpha, baseGlassAlpha);
    return half4(outRGB, outAlpha);
}

// MARK: - @paper-design/shaders Liquid Metal (Molten Silver Chrome)

static float liquidMetalColorChanges(
    float c1,
    float c2,
    float stripeP,
    float3 w,
    float blur,
    float bump
) {
    float ch = mix(c2, c1, smoothstep(0.0, 2.0 * blur, stripeP));
    float border = w.x;
    ch = mix(ch, c2, smoothstep(border, border + 2.0 * blur, stripeP));

    border = w.x + 0.4 * (1.0 - bump) * w.y;
    ch = mix(ch, c1, smoothstep(border, border + 2.0 * blur, stripeP));

    border = w.x + 0.5 * (1.0 - bump) * w.y;
    ch = mix(ch, c2, smoothstep(border, border + 2.0 * blur, stripeP));

    border = w.x + w.y;
    ch = mix(ch, c1, smoothstep(border, border + 2.0 * blur, stripeP));

    float gradientT = (stripeP - w.x - w.y) / max(w.z, 0.001);
    float gradient = mix(c1, c2, smoothstep(0.0, 1.0, gradientT));
    ch = mix(ch, gradient, smoothstep(border, border + 0.5 * blur, stripeP));
    return ch;
}

/// GPU-native port of `@paper-design/shaders` `liquid-metal.ts` tuned for molten brushed silver/chrome
/// with subtle iridescent dispersion (`shiftRed` / `shiftBlue`).
[[ stitchable ]] half4 liquidMetalChrome(
    float2 position,
    [[maybe_unused]] half4 currentColor,
    float2 size,
    float time
) {
    float2 res = max(size, float2(1.0, 1.0));
    float2 uv = position / res;
    float t = 0.28 * (time + 2.8);

    // Rotate UV for diagonal chrome sweep
    float2 centered = uv - 0.5;
    float angle = 0.52; // ~30 deg diagonal sweep
    float cosA = cos(angle);
    float sinA = sin(angle);
    float2 rotUV = float2(
        centered.x * cosA - centered.y * sinA,
        centered.x * sinA + centered.y * cosA
    ) + 0.5;

    // Soft capsule edge bevel
    float2 mask = min(uv, 1.0 - uv);
    float maskX = pow(smoothstep(0.0, 0.22, mask.x), 0.35);
    float maskY = pow(smoothstep(0.0, 0.32, mask.y), 0.35);
    float edge = clamp(1.0 - maskX * maskY, 0.0, 1.0);

    float diagBLtoTR = rotUV.x - rotUV.y;
    float diagTLtoBR = rotUV.x + rotUV.y;

    float3 color1 = float3(0.98, 0.99, 1.0);
    float3 color2 = float3(0.14, 0.15, 0.18 + 0.08 * smoothstep(0.6, 1.3, diagTLtoBR));

    float dist = length(centered + float2(0.0, 0.2 * diagBLtoTR));
    float bump = clamp(1.0 - pow(1.6 * dist, 1.2), 0.15, 1.0);

    float cycleWidth = 2.4;
    float thin1Ratio = 0.12 / cycleWidth * (1.0 - 0.4 * bump);
    float thin2Ratio = 0.07 / cycleWidth * (1.0 + 0.4 * bump);
    float wideRatio = max(0.05, 1.0 - thin1Ratio - thin2Ratio);
    float3 w = float3(cycleWidth * thin1Ratio, cycleWidth * thin2Ratio, wideRatio);

    float noise = getSimplexNoise(uv * 2.4, t * 0.65) * 0.5;
    edge += (1.0 - edge) * 0.12 * noise;

    float direction = rotUV.x + diagBLtoTR - 1.4 * noise * diagBLtoTR * edge * (1.0 - edge);
    direction *= (0.25 + (1.05 - edge) * bump);
    direction *= cycleWidth;
    direction -= t;

    float dispBase = clamp(1.0 - bump, 0.0, 1.0);
    float dispR = (dispBase - 0.25 * diagBLtoTR) * 0.016;
    float dispB = (dispBase * 1.25 - 0.2 * edge) * 0.016;

    float blur = 0.025;
    float r = liquidMetalColorChanges(color1.r, color2.r, fract(direction + dispR), w, blur, bump);
    float g = liquidMetalColorChanges(color1.g, color2.g, fract(direction), w, blur, bump);
    float b = liquidMetalColorChanges(color1.b, color2.b, fract(direction - dispB), w, blur, bump);

    // Lift shadows slightly so silver reads as liquid platinum, never muddy black
    float3 chrome = mix(float3(0.32, 0.34, 0.38), float3(r, g, b), 0.88);
    return half4(half3(chrome), 1.0h);
}

// ============================================================================
// ElevenReader-Style Atmospheric Bokeh & Nebula Voice Orb Shader
// Soft out-of-focus photographic light-field clouds with deep tonal base,
// organic FBM domain warp, off-center Gaussian bokeh blooms, and subtle grain.
// Rendered statically at a deterministic per-voice seed (zero white wedges).
// ============================================================================

static float orbFBM(float2 p, float seed) {
    float v = 0.0;
    float amp = 0.55;
    float2 shift = float2(seed * 2.31, -seed * 1.73);
    for (int i = 0; i < 4; i++) {
        v += amp * (0.5 + 0.5 * getSimplexNoise(p + shift, seed * 0.41 + float(i) * 1.37));
        p = p * 2.03 + float2(1.7, -1.2);
        amp *= 0.5;
    }
    return clamp(v, 0.0, 1.0);
}

static float2 orbSeedPoint(float seed, float idx) {
    float a = fract(sin(seed * 73.1 + idx * 19.7) * 43758.5453) * 6.2831853;
    float r = 0.18 + 0.46 * fract(sin(seed * 41.3 + idx * 37.9) * 24634.6345);
    return float2(cos(a) * r, sin(a) * r);
}

[[ stitchable ]] half4 elevenLabsOrb(
    float2 position,
    half4 color,
    float2 resolution,
    float seed,
    half4 primaryColor,
    half4 secondaryColor,
    half4 accentColor
) {
    float2 uv = position / max(resolution, float2(1.0, 1.0));
    float2 p = (uv - 0.5) * 2.0;
    float r = length(p);
    if (r > 1.0) {
        return half4(0.0h, 0.0h, 0.0h, 0.0h);
    }

    float3 c1 = float3(primaryColor.rgb);
    float3 c2 = float3(secondaryColor.rgb);
    float3 c3 = float3(accentColor.rgb);

    // Smooth organic domain warp for dreamy out-of-focus bokeh flow
    float2 warp = float2(
        orbFBM(p * 1.35 + float2(seed * 1.1, 0.4), seed),
        orbFBM(p * 1.35 + float2(-0.6, seed * 1.7), seed + 3.1)
    ) - 0.5;
    float2 wp = p + warp * 0.55;

    // Deep atmospheric base (rich shadow tone — never washed-out white)
    float3 deepBase = mix(c1 * 0.28, c2 * 0.22, orbFBM(wp * 1.2, seed + 1.4));
    float3 col = deepBase;

    // Primary organic cloud bloom
    float2 p1 = orbSeedPoint(seed, 1.0);
    float b1 = exp(-dot(wp - p1, wp - p1) * 1.55);
    col = mix(col, c1, clamp(b1 * 0.92, 0.0, 1.0));

    // Secondary contrasting bokeh cloud
    float2 p2 = orbSeedPoint(seed, 2.0);
    float b2 = exp(-dot(wp - p2, wp - p2) * 1.75);
    col = mix(col, c2, clamp(b2 * 0.88, 0.0, 1.0));

    // Third luminous warm/iridescent highlight bloom (ElevenReader signature glow)
    float2 p3 = orbSeedPoint(seed, 3.0);
    float b3 = exp(-dot(wp - p3, wp - p3) * 2.45);
    col = mix(col, c3, clamp(b3 * 0.84, 0.0, 1.0));

    // Fourth subtle dark depth pocket for rich photographic contrast
    float2 p4 = orbSeedPoint(seed, 4.0);
    float b4 = exp(-dot(wp - p4, wp - p4) * 2.1);
    col = mix(col, deepBase * 0.65, clamp(b4 * 0.52, 0.0, 1.0));

    // Fine organic atmospheric modulation
    float mist = orbFBM(wp * 2.4, seed + 5.7);
    col = mix(col, col * (0.86 + 0.28 * mist), 0.5);

    // Soft spherical edge shading (gentle dark vignette like real lens bokeh)
    float vignette = smoothstep(1.04, 0.28, r);
    col *= (0.72 + 0.30 * vignette);

    // Subtle analog film grain so gradients feel photographic, not synthetic
    float grain = (hash21(position * 0.75 + seed * 13.0) - 0.5) * 0.03;
    col = clamp(col + grain, 0.0, 1.0);

    float edgeAlpha = 1.0 - smoothstep(0.95, 1.0, r);
    return half4(half3(col), half(edgeAlpha));
}
