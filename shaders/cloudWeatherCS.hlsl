// ============================================================================
// CLOUD WEATHER-MAP COMPUTE SHADER  (pipeline stage: COMPUTE)
// Bakes a low-res 2D weather map sampled by the cloud raymarch PS:
//   R = coverage field (0..1)   — how much cloud is present at this column
//   G = cloud type (0..1)       — cumulus..stratus, from the target type
//   B = low-frequency variation — large cloud masses / breaks
//   A = raw base noise          — spare detail channel
// Stateless: regenerated each (throttled) update, advected by wind+time, so the
// sky slowly evolves and responds to weather without ping-pong buffers.
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Clouds.h"

PUSHCONSTANT(push, CloudWeatherPushConstants);

RWTexture2D<float4> weatherOut : register(u0);

// --- cheap hash-based 2D value noise ---------------------------------------
float hash21(float2 p)
{
    p = frac(p * float2(123.34, 345.45));
    p += dot(p, p + 34.345);
    return frac(p.x * p.y);
}

float valueNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    f = f * f * (3.0 - 2.0 * f); // smoothstep interpolation
    float a = hash21(i + float2(0, 0));
    float b = hash21(i + float2(1, 0));
    float c = hash21(i + float2(0, 1));
    float d = hash21(i + float2(1, 1));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

float fbm(float2 p)
{
    float sum = 0.0;
    float amp = 0.5;
    float freq = 1.0;
    [unroll]
    for (int i = 0; i < 5; ++i)
    {
        sum += amp * valueNoise(p * freq);
        freq *= 2.0;
        amp *= 0.5;
    }
    return sum; // ~[0,1]
}

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    if (DTid.x >= push.gridWidth || DTid.y >= push.gridHeight)
        return;

    float2 uv = (float2(DTid.xy) + 0.5) / float2(push.gridWidth, push.gridHeight);

    // Advect the noise field along wind. Scroll speed is independent of world
    // scale so clouds drift at a consistent visual pace.
    float2 wind = float2(push.windX, push.windZ) * push.windSpeed * push.time;

    // Two noise scales: large masses (low freq) + medium structure.
    float2 p = uv * 4.0;
    float large = fbm(p * 0.6 - wind * 0.5);
    float medium = fbm(p * 1.8 + wind);

    float base = lerp(large, medium, 0.45);

    // Coverage shaping: as targetCoverage rises, more of the field crosses the
    // threshold. At coverage 0 -> empty sky, at coverage 1 -> solid overcast.
    float threshold = 1.0 - push.targetCoverage;
    float softness = lerp(0.18, 0.05, push.targetType); // stratus has harder, flatter edges
    float coverage = smoothstep(threshold - softness, threshold + softness, base);

    // Overcast bias: stratus fills the gaps so the sky reads as solid grey.
    coverage = lerp(coverage, max(coverage, push.targetCoverage), push.targetType * 0.6);

    weatherOut[DTid.xy] = float4(saturate(coverage), push.targetType, large, base);
}
