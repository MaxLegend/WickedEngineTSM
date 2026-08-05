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

#endif // WI_TERRAIN_FBM_HF
