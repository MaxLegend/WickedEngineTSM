#ifndef WI_TERRAIN_GROUND_ZONES_HF
#define WI_TERRAIN_GROUND_ZONES_HF
// ============================================================================
// GROUND ZONES (socrep 2026-11-03) — what makes ground read as real ground from a 150-200 m
// drone view is not the grass blades (they are sub-pixel there) but MID-SCALE structure:
//   * meadow zones with SHARP, meandering edges at 10..100 m — mown lawn next to unmown dry
//     grass (DRY: a hue/brightness shift of the grass slot only);
//   * worn bare patches (BARE: weight moved from grass into the biome's soil slot);
//   * litter / darker soil under tree canopies (FLOOR: weight moved into the biome's litter
//     slot, from a CPU-rasterized canopy coverage map).
// Evaluated per VT texel in the bake (terrainVirtualTextureUpdateCS) and per pixel in the near
// detail layer (terrainCDLOD_PS) — both MUST call the same functions with the same inputs or the
// detail->VT crossfade would show two different zone layouts.
// Requires: terrainFBM.hlsli, CDLODTerrainCB (groundZone* fields), bindless textures.
// ============================================================================
#include "terrainFBM.hlsli"

struct GroundZones
{
    float dry;     // 0..1 dry-grass tint amount on the grass slot
    float bare;    // 0..1 share of the grass moved into the soil slot
    float floor;   // 0..1 share of open ground moved into the litter slot (canopy)
    float forest;  // 0..1 share of the grass drawn with the special DIRT (podzol) inside a forest zone
};

// FBM is ~N(0.5, 0.12); threshold for a requested area share via the logistic quantile.
float GZ_ThresholdFor(float coverage)
{
    const float c = clamp(coverage, 0.002f, 0.998f);
    return 0.5f + 0.12f * log((1.0f - c) / c) / 1.702f;
}

// Domain-warped, thresholded FBM: 1 inside the zone, 0 outside, crossing over ~edgeM metres.
// The warp bends the iso-line into meanders; 4 octaves keep it ragged down to ~scale/16.
float GZ_ZoneMask(float2 worldXZ, float scaleM, float coverage, float edgeM, float seed)
{
    [branch]
    if (coverage <= 0.0f || scaleM <= 0.0f)
        return 0.0f;
    float2 p = worldXZ / scaleM;
    const float2 warp = float2(TerrainDecal_FBM(p * 0.6f, seed + 3.1f, 2),
                               TerrainDecal_FBM(p * 0.6f, seed + 9.7f, 2)) - 0.5f;
    p += warp * groundWarp;
    const float n = TerrainDecal_FBM(p, seed, 4);
    // |grad n| of the remapped 4-octave FBM is ~0.35 per noise unit = 0.35/scale per metre, so a
    // half-width of edgeM/2 metres is (edgeM/2)*0.35/scale in noise units.
    const float e = max(0.5f * edgeM * 0.35f / scaleM, 1e-4f);
    const float t = GZ_ThresholdFor(coverage);
    return smoothstep(t - e, t + e, n);
}

// World Y from the CDLOD heightmap — the same mapping as the VT bake's TP_SampleHeightUV and the
// terrain VS, so the bake and the detail layer see one relief.
float GZ_Height(float2 terrainUV)
{
    Texture2D heightTex = bindless_textures[descriptor_index(heightmapIndex)];
    return lerp(heightMin, heightMax, heightTex.SampleLevel(sampler_linear_clamp, saturate(terrainUV), 0).r);
}

// RELIEF BIAS of the dry-zone coverage (dimensionless, added to groundDryCoverage): real meadows
// dry out on CONVEX ground (knolls, ridges — water runs off) and on slopes FACING the sun, and stay
// lush in hollows and on shaded slopes. Measured over groundReliefRadius metres so single heightmap
// steps do not speckle it. The zone EDGE stays the sharp noise iso-line; only where the iso-line
// sits moves with the relief.
float GZ_ReliefDryBias(float2 terrainUV)
{
    [branch]
    if (heightmapIndex < 0 || groundReliefRadius <= 0.0f)
        return 0.0f;
    const float  R  = groundReliefRadius;
    const float2 du = R / float2(terrainWorldSizeX, terrainWorldSizeZ);
    const float hC = GZ_Height(terrainUV);
    const float hE = GZ_Height(terrainUV + float2(du.x, 0.0f));
    const float hW = GZ_Height(terrainUV - float2(du.x, 0.0f));
    const float hN = GZ_Height(terrainUV + float2(0.0f, du.y));
    const float hS = GZ_Height(terrainUV - float2(0.0f, du.y));
    const float  convex = hC - 0.25f * (hE + hW + hN + hS);              // m, > 0 on a knoll/ridge
    const float2 grad   = float2(hE - hW, hN - hS) / (2.0f * R);         // (dh/dx, dh/dz)
    // A slope faces where it descends to (-grad); its tangent toward the sun = sunniness.
    const float  facing = dot(-grad, float2(groundSunnyDirX, groundSunnyDirZ));
    return groundConvexGain * (convex / R) + groundSunGain * facing;
}

GroundZones GZ_Evaluate(float2 worldXZ, float2 terrainUV)
{
    GroundZones z;
    z.dry = 0.0f; z.bare = 0.0f; z.floor = 0.0f; z.forest = 0.0f;
    [branch]
    if (groundZonesEnabled == 0)
        return z;
    const float2 p = worldXZ + float2(groundZoneOffsetX, groundZoneOffsetZ);
    const float dryCov = saturate(groundDryCoverage + GZ_ReliefDryBias(terrainUV));
    z.dry  = GZ_ZoneMask(p, groundDryScale,  dryCov,             groundDryEdge,  41.0f) * groundDryStrength;
    z.bare = GZ_ZoneMask(p, groundBareScale, groundBareCoverage, groundBareEdge, 83.0f) * groundBareStrength;
    [branch]
    if (groundCanopyDesc >= 0)
    {
        Texture2D canopy = bindless_textures[descriptor_index(groundCanopyDesc)];
        z.floor = canopy.SampleLevel(sampler_linear_clamp, terrainUV, 0).r * groundCanopyStrength;
    }
    // FOREST FLOOR: the forest-zone mask is the crown density blurred over tens of metres on the
    // CPU (TreesSystem -> SurfaceTerrain::SetForestDensity), so it covers the ground BETWEEN the
    // trees of a stand, not only under the crowns. A world-space FBM breaks it into uneven podzol.
    [branch]
    if (groundForestDesc >= 0 && groundForestStrength > 0.0f)
    {
        Texture2D forestTex = bindless_textures[descriptor_index(groundForestDesc)];
        const float m = forestTex.SampleLevel(sampler_linear_clamp, terrainUV, 0).r;
        [branch]
        if (m > 0.0f)
        {
            const float n = TerrainDecal_FBM(p / max(groundForestNoiseScale, 1.0f), 127.0f, 3);
            const float breakup = 1.0f - saturate(groundForestNoiseAmount) * (1.0f - smoothstep(0.38f, 0.62f, n));
            z.forest = saturate(m * breakup * groundForestStrength);
        }
    }
    // A worn patch under a canopy reads as litter, not as a second bare spot.
    z.bare *= 1.0f - saturate(z.floor);
    return z;
}

// Material buffer slots of the 3 real zone materials (after 32 grid + 3 paint-only specials).
// Order = float4 components of zoneMat below: x = dry grass, y = trampled earth, z = litter,
// w = forest-floor podzol, which REUSES the paint-only special DIRT (slot 32 + SPECIAL_DIRT).
static const uint GZ_ZONE_MATERIAL_BASE = 35u;
static const uint GZ_FOREST_DIRT_SLOT   = 33u;
static const uint GZ_ZONE_WEIGHT_COUNT  = 4u;

uint GZ_ZoneMaterialSlot(uint zi)
{
    return zi < 3u ? GZ_ZONE_MATERIAL_BASE + zi : GZ_FOREST_DIRT_SLOT;
}

// Re-distributes one biome's 8 surface weights (order: base, base_var, slope, slope_var, low,
// low_var, high, high_var). Only the FLAT grass share (base + base_var) is touched.
// REAL ZONE MATERIALS: groundDryMat/BareMat/FloorMat[biome] (0..1, CPU sets 0 when the texture
// did not load or the biome is a desert) is the share of each zone drawn with its own texture.
// That share leaves the 8 slots and is returned in zoneMat (weights relative to this biome); the
// rest keeps the legacy slot-reuse / tint path, so `z` comes back scaled to that remainder (pass
// it to GZ_AlbedoTint). sum(w) + sum(zoneMat) is preserved.
void GZ_ApplyWeights(inout float w[8], uint biome, inout GroundZones z, out float4 zoneMat)
{
    zoneMat = 0.0f;
    [branch]
    if (groundZonesEnabled == 0)
        return;
    // Open ground: the noise-driven base/base_var split made 100 m brown blotches of litter on
    // meadows; keep only part of it there — the canopy decides where litter really is.
    const float moved = w[1] * (1.0f - saturate(groundOpenVariantScale));
    w[1] -= moved;
    w[0] += moved;

    // Real materials first: litter (both grass slots), then trampled and dry (the grass slot).
    const float sDry = saturate(groundDryMat[biome]), sBare = saturate(groundBareMat[biome]),
                sFloor = saturate(groundFloorMat[biome]);
    const float fM = saturate(z.floor) * sFloor;
    [unroll]
    for (uint t = 0; t < 2; ++t)
    {
        const float m = w[t] * fM;
        w[t] -= m;
        zoneMat.z += m;
    }
    // Forest-floor podzol: from what the litter left of the grass (closed-canopy litter is applied
    // first and stays exactly as before). Weight MOVES out of the grass = drawn over it, not tinted.
    const float fd = saturate(z.forest);
    [unroll]
    for (uint u = 0; u < 2; ++u)
    {
        const float m = w[u] * fd;
        w[u] -= m;
        zoneMat.w += m;
    }
    const float bM = w[0] * saturate(z.bare) * sBare;
    w[0] -= bM;
    zoneMat.y += bM;
    const float dM = w[0] * saturate(z.dry) * sDry;
    w[0] -= dM;
    zoneMat.x += dM;
    z.floor *= 1.0f - sFloor;
    z.bare  *= 1.0f - sBare;
    z.dry   *= 1.0f - sDry;

    const uint floorSlot = (uint)groundFloorSlot[biome];
    const uint bareSlot  = (uint)groundBareSlot[biome];

    // Forest floor: grass (and its variant, unless that IS the floor) -> floor slot.
    const float f = saturate(z.floor);
    [unroll]
    for (uint s = 0; s < 2; ++s)
    {
        [branch]
        if (s == floorSlot) continue;
        const float m = w[s] * f;
        w[s] -= m;
        w[floorSlot] += m;
    }
    // Bare patches: grass -> soil slot.
    [branch]
    if (bareSlot != 0)
    {
        const float m = w[0] * saturate(z.bare);
        w[0] -= m;
        w[bareSlot] += m;
    }
}

// Albedo multiplier for one (biome, slot) contribution: dry tint on the grass slot, darkening
// of the litter slot under the canopy.
float3 GZ_AlbedoTint(uint biome, uint slot, GroundZones z)
{
    float3 t = 1.0f;
    [branch]
    if (groundZonesEnabled == 0)
        return t;
    if (slot == 0)
        t *= lerp(1.0f.xxx, groundDryTint[biome].rgb, saturate(z.dry));
    if (slot == (uint)groundFloorSlot[biome])
        t *= lerp(1.0f, groundFloorDarken[biome], saturate(z.floor));
    return t;
}

#endif // WI_TERRAIN_GROUND_ZONES_HF
