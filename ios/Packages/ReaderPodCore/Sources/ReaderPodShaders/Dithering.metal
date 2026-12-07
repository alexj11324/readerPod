#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// 4x4 Bayer ordered dithering matrix (normalized 0..1)
constant float BAYER_4X4[16] = {
     0.0/16.0,  8.0/16.0,  2.0/16.0, 10.0/16.0,
    12.0/16.0,  4.0/16.0, 14.0/16.0,  6.0/16.0,
     3.0/16.0, 11.0/16.0,  1.0/16.0,  9.0/16.0,
    15.0/16.0,  7.0/16.0, 13.0/16.0,  5.0/16.0
};

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float valueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static float fbm(float2 p) {
    float v = 0.0;
    float amp = 0.5;
    for (int i = 0; i < 4; i++) {
        v += amp * valueNoise(p);
        p *= 2.02;
        amp *= 0.5;
    }
    return v;
}

/// Procedural animated Bayer 4x4 dithering shader inspired by shaders.paper.design/dithering
/// Designed for ReaderPod Onboarding & Pro surfaces (native 120fps Metal GPU).
[[ stitchable ]] half4 proceduralDithering(
    float2 position,
    half4 currentColor,
    float2 size,
    float time,
    float pixelSize,
    half4 colorBack,
    half4 colorFront
) {
    float cell = max(pixelSize, 1.0);
    float2 quantized = floor(position / cell);
    float2 uv = (quantized * cell) / max(size, float2(1.0));

    // Organic warped field (smooth, restrained editorial motion)
    float2 warped = uv * 2.6;
    warped.x += 0.35 * sin(uv.y * 3.2 + time * 0.45);
    warped.y += 0.35 * cos(uv.x * 3.2 - time * 0.35);
    float field = fbm(warped + float2(time * 0.12, -time * 0.08));

    // Gentle radial vignette so centered typography remains crisp
    float dist = length(uv - float2(0.5, 0.45));
    float lum = clamp(field * 1.15 - dist * 0.45, 0.0, 1.0);

    int bx = int(quantized.x) & 3;
    int by = int(quantized.y) & 3;
    float threshold = BAYER_4X4[by * 4 + bx];

    return lum > threshold ? colorFront : colorBack;
}
