#ifndef WI_SNOW_SURFACE_HF
#define WI_SNOW_SURFACE_HF

#include "globals.hlsli"
#include "ShaderInterop_SnowRendering.h"
#include "ShaderInterop_CDLODTerrain.h"

// ============================================================================
// SNOW COVER — shared header for snowSurfaceVS / snowSurfacePS / snowSurfacePrepassPS (socrep).
// The layer is the terrain's CDLOD patch geometry lifted by a constant depth. The t0/t1
// bindings (node buffer + heightmap) are declared in the VS ONLY — the PS never touches the
// geometry, and declaring unused SRVs there would put them in its reflected root signature.
// ============================================================================

// ============================================================================
// NOISE HELPERS (procedural fallback + world-space masks)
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
// SNOW PARAMS WRAPPER (scalars only — the clipmap arrays are read straight from the CB)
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
    float  detailTiling;
    float  detailFadeStart;
    float  detailFadeEnd;
    float  albedoScale;
    float  normalStrength;
    float  antiTileStrength;
    float  detailFarDist;
    float  clearMinLift;
    uint   clearLevelCount;
    uint   clearMarchSteps;
    float  clearMaxMarch;
    float  clearDebug;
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
    albedoTexelDim,
    detailTiling,
    detailFadeStart,
    detailFadeEnd,
    albedoScale,
    normalStrength,
    antiTileStrength,
    detailFarDist,
    clearMinLift,
    clearLevelCount,
    clearMarchSteps,
    clearMaxMarch,
    clearDebug
};

// ============================================================================
// PIXEL SHADER INPUT
// ============================================================================

struct SnowPSInput
{
    // `centroid` (= linear_noperspective_centroid for SV_Position): required by the validator for a
    // PS that writes conservative depth (SV_DepthLessEqual). Without MSAA it is the pixel centre.
    centroid float4 pos : SV_POSITION;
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
// instead of the bare ground below it; the main pass then draws only where the prepass set the
// snow stencil bit (2026-10-19; before that: depth_func GREATER_EQUAL against that depth). A
// pixel accepted by one pass and rejected by the other is a hole (or a patch of depth with
// nothing drawn on it), so the decision has to live in exactly ONE place.
//
// The mask is BINARY, not an alpha. Partial coverage is expressed as world-space PATCHES with a
// crisp iso-curve boundary (like a shoreline), not as translucency and not as a screen-door dither.
// ============================================================================

struct SnowMask
{
    bool  present;      // false = no snow on this pixel (caller must discard)
    float detailFade;   // 1 near the camera -> 0 past kSnowDetailFar; leashes every world-space
                        // high-frequency term (patch noise, slope noise, glitter)
    float coverage;     // slope-masked coverage 0..1, for the bleach/tint amount
};

// Distance past which world-space detail is dropped (their features fall under a pixel).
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

    // Cheap rejects FIRST (socrep 2026-10-19). They used to run after the 8 octaves of noise
    // below, so every pixel of shell over the sea bed or a stream paid for the whole patch field
    // before being thrown away — in BOTH snow passes. Same result, only the order moved: any
    // reject returns present = false, and nothing reads coverage/detailFade of a rejected pixel.

    // ── Ocean exclusion (gated on the ocean EXISTING) ──────────────────────────────────
    [branch]
    if (snow.oceanActive > 0.5 && worldPos.y < snow.oceanLevelY + 0.02)
        return m;

    // ── Dynamic-water exclusion ────────────────────────────────────────────────────────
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

    // ── Slope mask ─────────────────────────────────────────────────────────────────────
    float slope     = 1.0 - saturate(N_geom.y);
    float slopeMask = 1.0 - smoothstep(snow.snowSlopeStart, snow.snowSlopeEnd, slope);

    // Break the mathematically clean slope iso-line with world-space noise (only REMOVES snow).
    float edgeNoise = snow_fbm(worldPos.xz * 0.05, 3) * 0.5 + 0.5; // 0..1
    slopeMask = saturate(slopeMask
        - (1.0 - edgeNoise) * 0.25 * smoothstep(0.0, 1.0, slope) * m.detailFade);

    float cov = saturate(snow.snowCoverage * slopeMask);
    m.coverage = cov;

    // ── Partial coverage = WORLD-SPACE PATCHES ─────────────────────────────────────────
    float patch = saturate(snow_fbm(worldPos.xz * 0.025, 3) * 0.75
                         + snow_fbm(worldPos.xz * 0.11,  2) * 0.25);
    patch = lerp(0.5, patch, m.detailFade);  // far field: flat, no sub-pixel detail to alias

    if (patch > cov * 1.2 - 0.1)
        return m;

    m.present = true;
    return m;
}

// ============================================================================
// ROAD-CLEARANCE FIELD (socrep 2026-10-07)
// ----------------------------------------------------------------------------
// F(xz) = snow really left at xz in COVERAGE units (1 = untouched). Rasterised on the CPU's
// request by SnowClearanceField (snowClearanceVS/PS) into camera-centred clipmap levels.
// The true snow surface is   y = ground + maxDepth * min(F, coverage),
// i.e. D(xz) = maxDepth * max(coverage - F, 0) metres BELOW the drawn shell top.
// ============================================================================

struct SnowFieldSel
{
    int   level;      // finest level containing the point (-1 = none → untouched snow)
    int   levelNext;  // next coarser level for the crossfade band (-1 = none)
    float blend;      // 0 = level only, 1 = levelNext only
};

inline SnowFieldSel SnowFieldSelect(float2 xz)
{
    SnowFieldSel s;
    s.level = -1; s.levelNext = -1; s.blend = 0.0;
    [loop]
    for (uint l = 0; l < snow.clearLevelCount; ++l)
    {
        const float4 L = clearLevel[l];
        const float2 uv = (xz - L.xy) * L.z;
        const float marginUV = 4.0 * L.w * L.z;
        if (all(uv > marginUV) && all(uv < 1.0 - marginUV))
        {
            s.level = (int)l;
            [branch]
            if (l + 1 < snow.clearLevelCount)
            {
                // Distance to the nearest border of this level (uv units) → crossfade over the
                // outer 12 %, so the finer and the coarser trough meet without a visible ring.
                const float edge = min(min(uv.x, uv.y), min(1.0 - uv.x, 1.0 - uv.y)) - marginUV;
                s.blend     = 1.0 - saturate(edge / 0.12);
                s.levelNext = (int)l + 1;
            }
            return s;
        }
    }
    return s;
}

inline float SnowFieldSampleLevel(int l, float2 xz)
{
    const int tex = clearLevelTex[l];
    [branch]
    if (tex < 0)
        return 1.0;
    const float4 L = clearLevel[l];
    const float2 uv = (xz - L.xy) * L.z;
    return bindless_textures_float[descriptor_index(tex)].SampleLevel(sampler_linear_clamp, uv, 0);
}

inline float SnowFieldValue(SnowFieldSel s, float2 xz)
{
    [branch]
    if (s.level < 0)
        return 1.0;
    float f = SnowFieldSampleLevel(s.level, xz);
    [branch]
    if (s.blend > 0.001 && s.levelNext >= 0)
        f = lerp(f, SnowFieldSampleLevel(s.levelNext, xz), s.blend);
    return f;
}

// Depth (m) of the true snow surface below the drawn shell top at xz.
inline float SnowTroughDepth(SnowFieldSel s, float2 xz)
{
    const float f = SnowFieldValue(s, xz);
    return snow.snowDepthMeters * max(snow.snowCoverage - f, 0.0);
}

// ============================================================================
// SURFACE RESOLVE — where the view ray REALLY meets the snow (shared by both passes)
// ----------------------------------------------------------------------------
// The shell is rasterised at full height. Where the field says a trough lies below it, the ray
// is marched down from the shell point along the view direction, against the tangent plane of
// the shell (the top surface varies smoothly at the scale of a road) minus D(xz), until it meets
// a wall or the floor. That point is shaded and its depth written (SV_DepthLessEqual: always
// at or behind the rasterised shell, so early depth rejection still works).
//
// Outcomes:
//   * no trough under the entry point            → the shell top itself (t = 0);
//   * the ray meets a wall / a refilled floor    → shaded there, normal from the field gradient;
//   * the snow left there is thinner than
//     clearMinLift (a cleared road, a wall foot) → DISCARD: the road ribbon / ground shows.
//     That is also what keeps the snow away from the road surface — no coplanar snow over
//     asphalt, so nothing to z-fight with.
// ============================================================================

struct SnowSurfaceHit
{
    bool     present;   // false → caller discards
    float3   P;         // shaded point
    float3   N;         // geometric normal there (top normal, or the wall normal)
    float    t;         // metres marched along the view ray (0 = the shell top)
    float    trough;    // 0 on untouched snow .. 1 at the bottom of a fully cleared trough
    SnowMask mask;
};

inline SnowSurfaceHit SnowResolveSurface(float3 P0, float3 N0, float3 camPos)
{
    SnowSurfaceHit h;
    h.present = false;
    h.P       = P0;
    h.N       = N0;
    h.t       = 0.0;
    h.trough  = 0.0;
    h.mask    = SnowEvaluateCoverage(P0, N0, length(camPos - P0));
    if (!h.mask.present)
        return h;

    [branch]
    if (snow.clearLevelCount == 0)
    {
        h.present = true;
        return h;
    }

    const SnowFieldSel sel = SnowFieldSelect(P0.xz);
    const float D0 = SnowTroughDepth(sel, P0.xz);
    [branch]
    if (D0 <= 0.002)
    {
        h.present = true;          // untouched snow: the shell top IS the surface
        return h;
    }

    const float L  = snow.snowDepthMeters * saturate(snow.snowCoverage);
    const float3 d = normalize(P0 - camPos);
    const float ny = max(N0.y, 0.05);
    // Metres of depth below the shell's tangent plane gained per metre along the ray.
    const float rate = -dot(N0, d) / ny;
    [branch]
    if (rate <= 1e-4 || L <= 1e-4)
        return h;                  // grazing the shell from below its plane: nothing to show

    const float tMax  = min(L / rate, max(snow.clearMaxMarch, 1.0));
    const float texel = clearLevel[max(sel.level, 0)].w;
    const float horiz = tMax * length(d.xz);
    const uint  steps = clamp((uint)ceil(horiz / max(0.75 * texel, 0.05)), 2u, max(snow.clearMarchSteps, 2u));
    const float dt    = tMax / (float)steps;

    float tLo = 0.0, tHi = -1.0;
    [loop]
    for (uint i = 1; i <= steps; ++i)
    {
        const float  t = dt * (float)i;
        const float3 P = P0 + d * t;
        if (rate * t >= SnowTroughDepth(sel, P.xz)) { tHi = t; break; }
        tLo = t;
    }
    [branch]
    if (tHi < 0.0)
    {
        // The ray ran out inside the trough: looking along a long cleared stretch — its floor.
        h.trough = 1.0;
        return h;
    }
    [unroll]
    for (int k = 0; k < 5; ++k)
    {
        const float  tm = 0.5 * (tLo + tHi);
        const float3 P  = P0 + d * tm;
        if (rate * tm >= SnowTroughDepth(sel, P.xz)) tHi = tm; else tLo = tm;
    }

    const float3 Ph = P0 + d * tHi;
    const float  Dh = SnowTroughDepth(sel, Ph.xz);
    h.trough = saturate(Dh / max(L, 1e-3));
    // Snow height above the ground at the hit. Thinner than the threshold = a cleared floor or the
    // foot of a wall → the road / ground below shows through. The threshold never exceeds half the
    // current depth, or a thin first cover (L < 2 x clearMinLift) would lose its trough walls too.
    if (L - Dh < min(max(snow.clearMinLift, 0.0), 0.5 * L))
        return h;

    // Wall (or refilled floor) normal: y_surface = y_top(xz) - D(xz), with
    // grad(y_top) = -N0.xz / N0.y  →  n ∝ (N0.x/N0.y + dD/dx, 1, N0.z/N0.y + dD/dz).
    const float g   = max(texel, 0.05);
    const float dDx = (SnowTroughDepth(sel, Ph.xz + float2(g, 0)) - SnowTroughDepth(sel, Ph.xz - float2(g, 0))) / (2.0 * g);
    const float dDz = (SnowTroughDepth(sel, Ph.xz + float2(0, g)) - SnowTroughDepth(sel, Ph.xz - float2(0, g))) / (2.0 * g);
    h.N = normalize(float3(N0.x / ny + dDx, 1.0, N0.z / ny + dDz));
    h.P = Ph;
    h.t = tHi;
    h.present = true;
    return h;
}

// Device depth the Z-PREPASS writes for a resolved hit. t = 0 keeps the rasterised depth; a
// marched hit is projected. Clamped to the rasterised value: the output must honour
// SV_DepthLessEqual. (Since 2026-10-19 only the prepass writes depth: the colour pass is gated
// by the snow stencil bit and tests the shell's own depth — see snowSurfacePS.hlsl.)
inline float SnowHitDepth(SnowSurfaceHit h, float rasterDepth)
{
    [branch]
    if (h.t <= 0.0)
        return rasterDepth;
    const float4 c = mul(GetCamera().view_projection, float4(h.P, 1.0));
    const float z = c.z / max(c.w, 1e-6);
    return min(z, rasterDepth);
}

#endif // WI_SNOW_SURFACE_HF
