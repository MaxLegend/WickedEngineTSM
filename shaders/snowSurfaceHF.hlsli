#ifndef WI_SNOW_SURFACE_HF
#define WI_SNOW_SURFACE_HF

#include "globals.hlsli"
#include "ShaderInterop_SnowRendering.h"
#include "ShaderInterop_CDLODTerrain.h"

// ============================================================================
// SNOW COVER — shared header for snowSurfaceVS / snowSurfacePS (socrep).
// The layer is the terrain's CDLOD patch geometry lifted by a constant depth. The t0/t1
// bindings (node buffer + heightmap) are declared in the VS ONLY — the PS never touches the
// geometry, and declaring unused SRVs there would put them in its reflected root signature.
// ============================================================================

// ============================================================================
// NOISE HELPERS (procedural fallback when no snow material textures are bound)
// ============================================================================

inline float snow_hash(float2 p)
{
    p = frac(p * float2(127.1, 311.7));
    p += dot(p, p + 19.19);
    return frac(p.x * p.y);
}

inline float snow_gradientNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);

    float a = snow_hash(i + float2(0, 0));
    float b = snow_hash(i + float2(1, 0));
    float c = snow_hash(i + float2(0, 1));
    float d = snow_hash(i + float2(1, 1));

    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

inline float snow_fbm(float2 p, int octaves)
{
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 1.0;

    [unroll]
    for (int i = 0; i < octaves; i++)
    {
        value += amplitude * snow_gradientNoise(p * frequency);
        amplitude *= 0.5;
        frequency *= 2.0;
    }
    return value;
}

// ============================================================================
// SNOW PARAMS WRAPPER
// ============================================================================

struct SnowParams
{
    float4 snowTint;
    float  snowCoverage;
    float  snowDepthMeters;
    float  snowSlopeStart;
    float  snowSlopeEnd;
    float  textureTiling;
    float  maxBrightness;
    float  specularPower;
    float  sparkleStrength;
    int    albedoTextureIndex;
    int    normalTextureIndex;
    int    surfaceMapTextureIndex;
    int    displacementTextureIndex;
    float  oceanActive;
    float  oceanLevelY;
    int    waterFlowTextureIndex;
    float  waterMinDepth;
    float2 waterWorldMin;
    float2 waterWorldSize;
    uint   biomeType;
    float  checkerTexels;
    float  albedoTexelDim;
};

static const SnowParams snow = {
    snowTint,
    snowCoverage,
    snowDepthMeters,
    snowSlopeStart,
    snowSlopeEnd,
    textureTiling,
    maxBrightness,
    specularPower,
    sparkleStrength,
    albedoTextureIndex,
    normalTextureIndex,
    surfaceMapTextureIndex,
    displacementTextureIndex,
    oceanActive,
    oceanLevelY,
    waterFlowTextureIndex,
    waterMinDepth,
    waterWorldMin,
    waterWorldSize,
    biomeType,
    checkerTexels,
    albedoTexelDim
};

// ============================================================================
// PIXEL SHADER INPUT
// ============================================================================

struct SnowPSInput
{
    float4 pos      : SV_POSITION;
    float3 worldPos : TEXCOORD0;   // lifted (snow surface) position
    float2 uv       : TEXCOORD1;   // [0,1] across the whole terrain XZ
    float3 normal   : NORMAL;
    float  clip     : SV_ClipDistance; // planar-reflection clip, same contract as terrainCDLOD_VS

    inline float3 GetViewVector() { return GetCamera().position - worldPos; }
    inline float3 GetViewDir()    { return normalize(GetViewVector()); }
    inline float  GetDistance()   { return length(GetViewVector()); }
};

// ============================================================================
// COVERAGE MASK — the single source of truth for "is there snow on this pixel"
// ----------------------------------------------------------------------------
// SHARED by snowSurfacePrepassPS (depth-only) and snowSurfacePS (shading). The snow layer takes
// part in the Z-prepass so screen-space AO / SSGI / SSR / contact shadows see the snow SURFACE
// instead of the bare ground 5 metres below it; the main pass then draws with
// depth_func GREATER_EQUAL against that depth. A pixel accepted by one pass and rejected by the
// other is a hole (or a patch of depth with nothing drawn on it), so the decision has to live in
// exactly ONE place — here.
//
// The mask is BINARY, not an alpha. Snow is opaque: it hides what is under it, receives AO and
// lighting, and writes depth. Partial coverage is expressed as world-space PATCHES with a crisp
// iso-curve boundary (like a shoreline), not as translucency and not as a screen-door dither.
// ============================================================================

struct SnowMask
{
    bool  present;      // false = no snow on this pixel (caller must discard)
    float detailFade;   // 1 near the camera -> 0 past kSnowDetailFar; leashes every world-space
                        // high-frequency term (patch noise, slope noise, normal map, specular)
    float coverage;     // slope-masked coverage 0..1, for the bleach/tint amount
};

// Distance past which world-space detail is dropped. Every term it gates is a function of world
// XZ, so beyond a few hundred metres their features fall under a pixel and turn into shimmer —
// which is what kept the far hills boiling in the first version.
static const float kSnowDetailFar = 1100.0;

inline SnowMask SnowEvaluateCoverage(float3 worldPos, float3 N_geom, float dist)
{
    SnowMask m;
    m.present    = false;
    m.detailFade = saturate(1.0 - dist / kSnowDetailFar);
    m.coverage   = 0.0;

    [branch]
    if (snow.snowCoverage <= 0.001)
        return m;

    // ── Slope mask ─────────────────────────────────────────────────────────────────────
    // Snow does not stick to cliffs. slope = 1 - N.y: 0 flat, 1 vertical. This is the ONE
    // spatial variation the simplified model keeps, and a function of the surface normal alone.
    float slope     = 1.0 - saturate(N_geom.y);
    float slopeMask = 1.0 - smoothstep(snow.snowSlopeStart, snow.snowSlopeEnd, slope);

    // Break the mathematically clean slope iso-line with world-space noise so the snow line on a
    // ridge is not a perfect curve. The noise only ever REMOVES snow near the threshold.
    float edgeNoise = snow_fbm(worldPos.xz * 0.05, 3) * 0.5 + 0.5; // 0..1
    slopeMask = saturate(slopeMask
        - (1.0 - edgeNoise) * 0.25 * smoothstep(0.0, 1.0, slope) * m.detailFade);

    float cov = saturate(snow.snowCoverage * slopeMask);
    m.coverage = cov;

    // ── Partial coverage = WORLD-SPACE PATCHES ─────────────────────────────────────────
    // As the cover thins, snow retreats into hollows and shaded patches. Two FBM octaves
    // (~40 m shapes, ~9 m broken edge) give the patch field; the cut is a plain threshold, so
    // the boundary is a world-space curve that stays put when the camera moves.
    float patch = saturate(snow_fbm(worldPos.xz * 0.025, 3) * 0.75
                         + snow_fbm(worldPos.xz * 0.11,  2) * 0.25);
    patch = lerp(0.5, patch, m.detailFade);  // far field: flat, no sub-pixel detail to alias

    // cov = 0 -> threshold above every patch value -> nothing; cov = 1 -> below all -> everything.
    if (patch > cov * 1.2 - 0.1)
        return m;

    // ── Ocean exclusion ────────────────────────────────────────────────────────────────
    // Anything at or below the sea surface is water, not ground. Gated on the ocean EXISTING:
    // on a map without one, oceanLevelY is still a valid number (0) and an unconditional test
    // would erase the snow from every square metre of ground below y=0.
    [branch]
    if (snow.oceanActive > 0.5 && worldPos.y < snow.oceanLevelY + 0.02)
        return m;

    // ── Dynamic-water exclusion ────────────────────────────────────────────────────────
    // One bilinear tap of the water simulation's flow texture (.x = per-cell depth,
    // R16G16B16A16_FLOAT — the same slot waterSurfaceVS reads). Rivers, lakes and puddles keep
    // their own surface; snow stops at their edge.
    // The UV is a plain world->[0,1] map of the water grid, i.e. half a cell off from the
    // texel-centre convention the water shaders use. Deliberate: at ~1 m cells that is half a
    // metre on a shoreline whose exact position is already fuzzy, and correcting it would mean
    // carrying the grid dimensions into this CB for nothing.
    [branch]
    if (snow.waterFlowTextureIndex >= 0)
    {
        float2 wuv = (worldPos.xz - snow.waterWorldMin) / max(snow.waterWorldSize, 1.0);
        [branch]
        if (all(wuv >= 0.0) && all(wuv <= 1.0))
        {
            float waterDepth = (float)bindless_textures_half4[descriptor_index(snow.waterFlowTextureIndex)]
                .SampleLevel(sampler_linear_clamp, wuv, 0).x;
            if (waterDepth > max(snow.waterMinDepth, 0.001))
                return m;
        }
    }

    m.present = true;
    return m;
}

// Convenience wrapper for the depth-only prepass, which needs nothing but the yes/no.
inline bool SnowCoverageMask(float3 worldPos, float3 N_geom, float dist)
{
    return SnowEvaluateCoverage(worldPos, N_geom, dist).present;
}

#endif // WI_SNOW_SURFACE_HF
