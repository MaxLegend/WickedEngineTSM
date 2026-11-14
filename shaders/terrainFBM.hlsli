#ifndef WI_TERRAIN_FBM_HF
#define WI_TERRAIN_FBM_HF
// ============================================================================
// Shared terrain gradient-noise / FBM helpers.
//
// Lives in its own header so BOTH consumers can pull the exact same functions without
// dragging a constant buffer along:
//   - terrainCDLOD_PS.hlsl        (via ShaderInterop_TerrainDecal.h) — decal masks, macro tint,
//                                  detail-layer dual-frequency mask
//   - terrainVirtualTextureUpdateCS*.hlsl — the VT bake's dual-frequency mask, which MUST be
//                                  bit-identical to the PS one or the near (detail) and far (VT)
//                                  fields would dissolve the tiling with two different masks and
//                                  the crossfade would show a doubled pattern.
// (It used to live inside ShaderInterop_TerrainDecal.h next to TerrainDecalCB; including that
// header from the bake CS would have declared an unbound CB on slot 9.)
// ============================================================================

// --- Gradient vector hash: returns a UNIT float2 ---
// Normalizing is critical: raw hashed vectors have lengths in [0, sqrt(2)], so spots
// inherited an uneven, blotchy amplitude (some cells barely contributed). Unit-length
// gradients give every cell equal weight → smooth, evenly distributed decal patches.
float2 TerrainDecal_GradVec(float2 p)
{
    // SMALL hash constants (Dave Hoskins style). The previous large constants (443/397/491)
    // made frac(p * C) quantize once the cell coordinate p grew large (far from origin): the
    // product overflowed float32's fractional mantissa → blocky "hard-cut" noise that crawled
    // with the camera at the map edges. With constants < 1, frac() stays precise at ANY p, and
    // the only remaining magnitude (the dot/offset term below) is coordinate-INDEPENDENT.
    float3 p3 = frac(float3(p.xyx) * float3(0.1031f, 0.1030f, 0.0973f));
    p3 += dot(p3, p3.zyx + 31.32f);
    // Use the hash as an angle → exactly unit length, no division/degenerate cases.
    float a = frac((p3.x + p3.y) * p3.z) * 6.2831853f; // [0, 2π)
    return float2(cos(a), sin(a));
}

// --- Gradient noise: range [-0.7, +0.7], no grid-alignment artifacts ---
float TerrainDecal_GradNoise(float2 p, float s)
{
    p += s * 0.017f;
    float2 i = floor(p);
    float2 f = frac(p);
    // Quintic smoothstep — C2 continuity, no derivative kinks at cell boundaries
    float2 u = f * f * f * (10.0f + f * (f * 6.0f - 15.0f));

    float n00 = dot(TerrainDecal_GradVec(i),               f              );
    float n10 = dot(TerrainDecal_GradVec(i + float2(1,0)), f - float2(1,0));
    float n01 = dot(TerrainDecal_GradVec(i + float2(0,1)), f - float2(0,1));
    float n11 = dot(TerrainDecal_GradVec(i + float2(1,1)), f - float2(1,1));
    return lerp(lerp(n00, n10, u.x), lerp(n01, n11, u.x), u.y);
}

// --- FBM: remaps gradient noise to [0,1] ---
// Gradient FBM output ≈ Gaussian around 0.5, most values in [0.15, 0.85]
// threshold=0.55 → ~40% terrain covered; 0.45 → ~60%; 0.40 → ~70%
float TerrainDecal_FBM(float2 p, float s, uint oct)
{
    float v = 0.0f, a = 0.5f, freq = 1.0f;
    for (uint i = 0; i < oct; i++)
    {
        v += a * TerrainDecal_GradNoise(p * freq, s + float(i) * 17.31f);
        freq *= 2.0f;
        a    *= 0.5f;
    }
    // Remap: gradient FBM range ≈ [-0.875, +0.875] for 4 octaves → [0, 1]
    return saturate(v * 0.5714f + 0.5f); // 0.5714 ≈ 1/1.75
}

// ============================================================================
// ANTI-TILING C — dual-frequency mix, SHARED CONTRACT (detail layer + VT bake)
// Sample the material a second time at a non-harmonic scale and lerp by a low-frequency
// mask, so the obvious base repeat dissolves. Both consumers must use the same ratio and
// the same mask or the scale/pattern would shift as the detail layer crossfades into the VT.
//   kTerrainDualFreqRatio — second sample's UV scale (0.41 = non-integer ratio → the two
//                           periods never re-align into a bigger visible period)
//   TerrainDualFreqMix()  — blend weight in [0.25, 0.75] from a ~33 m FBM field over
//                           CENTERED world XZ (small coordinates → stable hash precision)
// ============================================================================
static const float kTerrainDualFreqRatio = 0.41f;

float TerrainDualFreqMix(float2 worldXZ)
{
    return 0.25f + 0.5f * TerrainDecal_FBM(worldXZ * 0.03f, 7.0f, 3);
}

// ============================================================================
// ANTI-TILING A2 — medium-scale macro variation, SHARED CONTRACT (VT bake + PS)
//
// Fills the 45..360 m band nothing else covers. At distance the material
// repeat (~10 m) mip-averages into a constant and the classic macro tint
// blobs are 600/1400 m (a whole strategy-view hillside sits inside one), so
// open grass reads as a single flat colour and the relief stops reading.
// Every earlier attempt at this band used THRESHOLDED patches (decal masks,
// dry zones) — discrete islands with edges that read as stickers/camouflage
// and were turned off. A2 is CONTINUOUS multiplicative variation: no
// thresholds, no edges, just a gentle brightness drift plus a subtle
// dry/lush hue drift — uneven growth, still the same ground.
//
// Band-limiting (the part that keeps it shimmer-free): each octave fades out
// when its wavelength drops under ~3 output samples (footprintM), the same
// analytic-AA idea as the decal masks. The VT bake passes its page texel
// size, the PS passes the screen pixel's world footprint — the SAME physical
// quantity both sides, so the detail-layer crossfade never shows a pattern
// shift and coarse far pages never alias.
//
// Callers add the per-map groundZoneOffset to worldXZ (this header stays
// CB-free, like the rest of the contracts above).
// ============================================================================

// One gradient-noise octave, amplitude-faded by the sampling footprint.
// att = 0 at <= 3 samples per wavelength, 1 at >= 4 (linear ramp between).
float TerrainMacroGradFaded(float2 worldXZ, float wavelength, float footprintM, float seed)
{
    const float att = saturate(wavelength / (3.0f * footprintM) - 1.0f);
    [branch]
    if (att <= 0.0f)
        return 0.0f;
    return att * TerrainDecal_GradNoise(worldXZ / wavelength, seed);
}

// Returns a colour multiplier around (1,1,1):
//   brightness — 4 octaves at 360/180/90/45 m, peak swing ~±0.30, RMS ~±0.12
//                (2026-11-13: first version peaked at ±0.15 and read as "barely
//                there" from the strategy camera — amplitudes roughly doubled)
//   hue        — 2 octaves at ~170 m, ±4 % between a dry-yellowish and a
//                lush-green pole (never reaches a pole: the mix is clamped
//                into [0.15, 0.85] by the noise's own range)
half3 TerrainMacroMidTint(float2 worldXZ, float footprintM)
{
    footprintM = max(footprintM, 1e-3f);

    const float dB =
        TerrainMacroGradFaded(worldXZ, 360.0f, footprintM, 29.7f) * 0.180f +
        TerrainMacroGradFaded(worldXZ, 180.0f, footprintM, 43.5f) * 0.125f +
        TerrainMacroGradFaded(worldXZ,  90.0f, footprintM, 57.9f) * 0.085f +
        TerrainMacroGradFaded(worldXZ,  45.0f, footprintM, 71.3f) * 0.055f;

    const float hue =
        TerrainMacroGradFaded(worldXZ, 170.0f, footprintM, 61.3f) * 0.7f +
        TerrainMacroGradFaded(worldXZ,  85.0f, footprintM, 67.1f) * 0.3f;

    const half3 dryPole  = half3(1.060h, 1.020h, 0.880h);
    const half3 lushPole = half3(0.955h, 1.030h, 1.035h);
    const half3 hueTint  = lerp(lushPole, dryPole, (half)saturate(hue * 0.5f + 0.5f));

    return hueTint * (1.0h + (half)dB);
}

#endif // WI_TERRAIN_FBM_HF
