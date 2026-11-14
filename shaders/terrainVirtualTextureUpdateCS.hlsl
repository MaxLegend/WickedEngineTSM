#include "globals.hlsli"
#include "BlockCompress.hlsli"
#include "ColorSpaceUtility.hlsli"
#include "ShaderInterop_CDLODTerrain.h"
#include "terrainFBM.hlsli"   // anti-tiling C: kTerrainDualFreqRatio + TerrainDualFreqMix (shared with the PS)
#include "terrainBlendmapFilter.hlsli"   // B-spline blendmap weights (shared with the PS detail layer)
#include "terrainGroundZones.hlsli"      // dry/bare/canopy-floor zones (shared with the PS detail layer)
// Overlay bake (CB vtOverlaysBaked, socrep perf 2026-09-24): SurfaceTerrain binds its own copies
// of these two CBs (b9 decals, b10 ore) on the bake command list; read only when the flag is set.
#include "ShaderInterop_TerrainDecal.h"
#include "ShaderInterop_CDLODOre.h"

#define BLENDMAP_BASE_LAYERS 4         // base, slope, low, high
#define BLENDMAP_VARIANT_LAYERS 4      // варианты
#define BLENDMAP_BIOME_LAYERS 4        // биомы

// ============================================================================
// SURFACE MAP ALPHA = HEIGHT (displacement), not reflectance
//
// The surface atlas is BC3: RGB = (AO, roughness, metalness) and a separate 8-bit alpha block.
// terrainCDLOD_PS never read the alpha (it only uses .r/.g/.b), while reflectance was written
// there — so the one channel with its own high-quality BC block was dead weight.
// It now carries the BLENDED displacement of all materials in the texel, which is what lets the
// PS raymarch parallax against the VT itself (VT_POM) instead of only inside the detail layer:
// with the detail layer off, POM used to disappear entirely.
// Default when a material has no displacement map: 1.0 = "surface at full height" → depth
// (1 - height) = 0 → the march exits immediately and POM is a no-op. Never seed it with 0.
// ============================================================================


PUSHCONSTANT(push, TerrainVirtualTexturePush);

#if !defined(UPDATE_NORMALMAP) && !defined(UPDATE_SURFACEMAP) && !defined(UPDATE_EMISSIVEMAP)
#define UPDATE_BASECOLORMAP
#endif

static const uint2 block_offsets[16] =
{
	uint2(0, 0), uint2(1, 0), uint2(2, 0), uint2(3, 0),
	uint2(0, 1), uint2(1, 1), uint2(2, 1), uint2(3, 1),
	uint2(0, 2), uint2(1, 2), uint2(2, 2), uint2(3, 2),
	uint2(0, 3), uint2(1, 3), uint2(2, 3), uint2(3, 3),
};

float ComputeMaterialLOD(float2 texDim, float resolution_rcp)
{
    // LOD per DDS repetition, not total coverage: one repetition of the wrapped material
    // spans only (1 repetition / vtMaterialTilingScale) of the output tile's texels, so the
    // minification ratio must fold that in — resolution_rcp alone is texels-per-WHOLE-terrain,
    // not texels-per-repetition. Without this factor the bake picks a far-too-sharp source mip
    // at any residency LOD below the finest, effectively point-sampling one repetition instead
    // of averaging the many that actually land on each output texel (aliased, not blurred).
    return max(0.0f, log2(max(texDim.x, texDim.y) * vtMaterialTilingScale * resolution_rcp));
}

// Normal-map bump detail reads as surface texture through SHADING (diffuse/specular variance
// from the perturbed normal), which survives distance far better than raw albedo color variance
// does — the eye keeps picking up shading detail long after color has blurred to a flat tone.
// Bake the normal map noticeably sharper than the color map at the same residency LOD so shading
// detail doesn't die at the same distance the color blur becomes acceptable. Does not change the
// world-space tile size/frequency (would break the distance/scale cue) — only which source mip
// gets sampled for THIS map at a given LOD.
static const float NORMAL_LOD_SHARPEN_BIAS = 2.0f;
float ComputeNormalMaterialLOD(float2 texDim, float resolution_rcp)
{
    return max(0.0f, ComputeMaterialLOD(texDim, resolution_rcp) - NORMAL_LOD_SHARPEN_BIAS);
}

// ===== TRIPLANAR PROJECTION (VT bake) ================================================
// The legacy path projects every material top-down (uv2), which stretches texels on steep
// slopes. Triplanar projects along the 3 world axes and blends by the geometric normal.
// World Y + slope come from the CDLOD heightmap (CB.heightmapIndex), identical mapping to
// terrainCDLOD_VS::SampleHeight so the bake matches the rendered surface.

// World Y at a terrain-UV point (uv is [0,1] across the whole terrain, no y-flip).
float TP_SampleHeightUV(float2 terrainUV)
{
    Texture2D heightTex = bindless_textures[descriptor_index(heightmapIndex)];
    float h = heightTex.SampleLevel(sampler_linear_clamp, saturate(terrainUV), 0).r;
    return lerp(heightMin, heightMax, h);
}

// Geometric (macro) normal via heightmap finite differences — mirrors the VS normal so the
// triplanar weights follow the same slope the geometry is rendered with.
float3 TP_GeoNormal(float2 terrainUV)
{
    float s = xzScale;                                   // 1 heightmap texel in world units
    float2 duv = float2(s / terrainWorldSizeX, s / terrainWorldSizeZ);
    float hL = TP_SampleHeightUV(terrainUV - float2(duv.x, 0));
    float hR = TP_SampleHeightUV(terrainUV + float2(duv.x, 0));
    float hD = TP_SampleHeightUV(terrainUV - float2(0, duv.y));
    float hU = TP_SampleHeightUV(terrainUV + float2(0, duv.y));
    return normalize(float3(hL - hR, 2.0 * s, hD - hU));
}

// Per-axis blend weights from the geometric normal (normalized to sum 1).
float3 TP_BlendWeights(float3 n, float sharpness)
{
    float3 b = pow(abs(n), sharpness);
    return b / (b.x + b.y + b.z + 1e-5f);
}

// Triplanar sample: blends the 3 world-axis projections, skipping near-zero-weight axes.
// Flat ground → blend≈(0,1,0) → only the Y (top-down) projection runs → bit-identical to the
// planar path (uvY == legacy uv2) at the same cost.
half4 TP_Sample(Texture2D tex, float2 uvX, float2 uvY, float2 uvZ, float3 blend, float lod)
{
    half4 c = 0;
    [branch] if (blend.y > 0.001f) c += blend.y * tex.SampleLevel(sampler_linear_wrap, uvY, lod);
    [branch] if (blend.x > 0.001f) c += blend.x * tex.SampleLevel(sampler_linear_wrap, uvX, lod);
    [branch] if (blend.z > 0.001f) c += blend.z * tex.SampleLevel(sampler_linear_wrap, uvZ, lod);
    return c;
}

// ===== ANTI-TILING C (dual-frequency) — BAKE SIDE ====================================
// Mirrors the PS detail layer: sample the material a 2nd time at kTerrainDualFreqRatio and lerp
// by the same FBM mask, dissolving the visible base repeat. Baking it means the far field (VT
// only, detail layer faded or off) keeps the same broken-up look instead of falling back to the
// raw tile — previously the effect died exactly where the repeat is most obvious, on open ground.
//
// The 2nd sample's SOURCE MIP has to move with the scale: at ratio r one output texel covers r
// times fewer material repeats, so the correct mip is finer by log2(r) (negative). Skipping this
// would read an over-blurred mip and the mix would just wash the tile out instead of re-detailing.
// mixT is precomputed per texel by the caller (one FBM per texel, not per material).
half4 TP_SampleDualFreq(Texture2D tex, float2 uvX, float2 uvY, float2 uvZ, float3 blend,
                        float lod, float mixT)
{
    half4 c1 = TP_Sample(tex, uvX, uvY, uvZ, blend, lod);
    [branch]
    if (vtDualFreqEnabled == 0)
        return c1;

    const float r = kTerrainDualFreqRatio;
    const float lod2 = max(0.0f, lod + log2(r));
    half4 c2 = TP_Sample(tex, uvX * r, uvY * r, uvZ * r, blend, lod2);
    return lerp(c1, c2, (half)mixT);
}

// ===== OVERLAY BAKE (macro tint, decal layers, ore) =====================================
// Everything below mirrors terrainCDLOD_PS (TerrainMacroTint, the MICRO-DETAIL OVERLAY block,
// the ORE OVERLAY block) with the view-dependent parts replaced by their texel-space equivalents:
//   * fwidth / ddx of a noise field  -> finite difference over ONE OUTPUT TEXEL (h = texelWorld),
//     so a coarse residency LOD gets exactly the wide AA band a far pixel used to get;
//   * SampleGrad with screen gradients -> SampleLevel at the texel footprint's mip;
//   * the geometric normal / height / curvature gates -> the heightmap (TP_GeoNormal etc.).
// Not bakeable, dropped here and kept only in the PS near field: per-layer camera distance fades
// (distFadeEnd) and the ore parallax.

float2 Bake_WorldXZ(float2 uv)
{
    // Same frame as the VS (terrainUV = (worldXZ - terrainWorldMin) / size, no flip) — and the PS
    // decals key on input.worldPos.xz, i.e. exactly this.
    return terrainWorldMin + uv * float2(terrainWorldSizeX, terrainWorldSizeZ);
}

// == terrainCDLOD_PS TerrainMacroTint (LUT or inline FBM, same remap) + the A2 medium
// variation (TerrainMacroMidTint). The A2 footprint here is the PAGE TEXEL SIZE — the
// same metres-per-sample quantity the PS derives from its screen derivatives — so octaves
// too fine for a coarse far page are dropped at bake time and the far field can never
// alias or shimmer, whatever residency LOD a pixel ends up reading.
half3 Bake_MacroTint(float2 worldXZ, float2 uv, float texelWorld)
{
    float n1, n2;
    [branch]
    if (macroTintLUTIndex >= 0)
    {
        const float2 lut = bindless_textures[descriptor_index(macroTintLUTIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0).rg;
        n1 = lut.r;
        n2 = lut.g;
    }
    else
    {
        n1 = TerrainDecal_FBM(worldXZ * 0.0016f, 11.7f, 3);
        n2 = TerrainDecal_FBM(worldXZ * 0.0007f, 53.3f, 3);
    }
    float bright = lerp(0.72f, 1.28f, n1);
    half3 warm = half3(1.08h, 1.00h, 0.92h);
    half3 cool = half3(0.93h, 1.00h, 1.08h);
    // A2: continuous 45..360 m drift, same per-map zone-seed offset as the PS path.
    const half3 midTint = TerrainMacroMidTint(
        worldXZ + float2(groundZoneOffsetX, groundZoneOffsetZ), texelWorld);
    return (half3)bright * lerp(cool, warm, (half)n2) * midTint;
}

// The three shared decal fields at a world point, warp included (same seeds as the PS).
float3 Bake_DecalFields(float2 worldXZ, out float2 warpP)
{
    const float globalSeed = float(noiseSeed) * 0.0073f;
    warpP = worldXZ;
    [branch]
    if (decalWarpAmount > 0.001f)
    {
        const float2 wc = worldXZ * decalWarpFrequency;
        warpP += float2(TerrainDecal_GradNoise(wc, globalSeed + 11.3f),
                        TerrainDecal_GradNoise(wc, globalSeed + 71.7f)) * decalWarpAmount;
    }
    return float3(
        TerrainDecal_FBM(warpP * decalFreqMacro, globalSeed +  0.0f, noiseOctaves),
        TerrainDecal_FBM(warpP * decalFreqMid,   globalSeed + 23.9f, noiseOctaves),
        TerrainDecal_FBM(warpP * decalFreqFine,  globalSeed + 57.1f, noiseOctaves));
}

// One layer's mask source value (shared field / OWN / FLOW / INVERT) — PS logic.
float Bake_LayerNoise(TerrainDecalLayer layer, float3 fields, float2 warpP, float3 geoN)
{
    const float globalSeed = float(noiseSeed) * 0.0073f;
    const uint fieldIdx = (layer.flags >> TERRAIN_DECAL_FIELD_SHIFT) & TERRAIN_DECAL_FIELD_MASK;
    float n;
    [branch]
    if (fieldIdx == TERRAIN_DECAL_FIELD_OWN)
    {
        n = TerrainDecal_FBM(warpP * layer.noiseFrequency, globalSeed + layer.noiseSeedOffset, noiseOctaves);
    }
    else
    {
        const uint fi = min(fieldIdx, 2u);
        n = (fi == 0u) ? fields.x : ((fi == 1u) ? fields.y : fields.z);
    }
    [branch]
    if ((layer.flags & TERRAIN_DECAL_FLAG_FLOW) != 0u)
    {
        const float2 down = normalize(float2(geoN.x, geoN.z) + float2(1e-5f, 0.0f));
        const float2 side = float2(-down.y, down.x);
        const float2 fp = float2(dot(warpP, down), dot(warpP, side) * 6.0f);
        n = TerrainDecal_FBM(fp * decalFreqMid, globalSeed + layer.noiseSeedOffset, noiseOctaves);
    }
    if ((layer.flags & TERRAIN_DECAL_FLAG_INVERT) != 0u)
        n = 1.0f - n;
    return n;
}

// Applies the overlays to one texel of the map this permutation writes:
//   BASECOLOR: c.rgb = linear albedo      NORMAL: c.rg = tangent normal (0..1)
//   SURFACE:   c.r = AO, c.g = roughness  (same layout the PS reads)
void Bake_Overlays(float2 uv, float resolution_rcp, Texture2DArray blendmap, inout half4 c)
{
    const float2 worldXZ    = Bake_WorldXZ(uv);
    const float  texelWorld = max(terrainWorldSizeX * resolution_rcp, 1e-3f);  // metres per output texel
    const bool   atMacro    = (antiTilingMode == 1) || (antiTilingMode == 4);
    const bool   atDecals   = (antiTilingMode == 2) || (antiTilingMode == 4);

#ifdef UPDATE_BASECOLORMAP
    // Anti-tiling A — the PS applied it to the combined albedo right before the decals. Kept: the
    // textured decal layers replace the albedo and re-apply it to their own colour (PS parity).
    half3 macroTintAT = 1.0h;
    [branch]
    if (atMacro)
    {
        macroTintAT = (half3)Bake_MacroTint(worldXZ, uv, texelWorld);
        c.rgb *= macroTintAT;
    }
#endif

    // ---- Decal layers (anti-tiling B) ----
    [branch]
    if (atDecals && layerCount > 0)
    {
        const float h = texelWorld;
        float2 warp0, warpX, warpZ;
        const float3 f0 = Bake_DecalFields(worldXZ,                 warp0);
        const float3 fX = Bake_DecalFields(worldXZ + float2(h, 0),  warpX);
        const float3 fZ = Bake_DecalFields(worldXZ + float2(0, h),  warpZ);

        const float3 geoN      = (heightmapIndex >= 0) ? TP_GeoNormal(uv) : float3(0, 1, 0);
        const float  gateSlope = saturate(1.0f - geoN.y);
        const float  gateHeight = (heightmapIndex >= 0) ? TP_SampleHeightUV(uv) : 0.0f;
        const float  materialWorldTile = terrainWorldSizeX / max(vtMaterialTilingScale, 1.0f);
        float gateCurv = 0.0f;
        bool  curvReady = false;

        for (uint dl = 0; dl < layerCount; dl++)
        {
            TerrainDecalLayer layer = layers[dl];

            const float n0 = Bake_LayerNoise(layer, f0, warp0, geoN);
            const float nX = Bake_LayerNoise(layer, fX, warpX, geoN);
            const float nZ = Bake_LayerNoise(layer, fZ, warpZ, geoN);
            // Per-texel stand-ins for fwidth(noise) and the world gradient the PS took with ddx/ddy.
            const float  fw   = abs(nX - n0) + abs(nZ - n0);
            const float2 grad = float2(nX - n0, nZ - n0) / h;

            const float aaWidth = clamp(max(layer.noiseEdgeSoftness, fw), layer.noiseEdgeSoftness, 0.35f);
            float mask = smoothstep(layer.noiseThreshold - aaWidth, layer.noiseThreshold + aaWidth, n0) * layer.opacity;

            [branch]
            if (layer.slopeSoftness > 0.0f)
            {
                const float s = layer.slopeSoftness;
                mask *= smoothstep(layer.slopeMin - s, layer.slopeMin + s, gateSlope) *
                        (1.0f - smoothstep(layer.slopeMax - s, layer.slopeMax + s, gateSlope));
            }
            [branch]
            if (layer.heightSoftness > 0.0f)
            {
                const float s = layer.heightSoftness;
                mask *= smoothstep(layer.heightMin - s, layer.heightMin + s, gateHeight) *
                        (1.0f - smoothstep(layer.heightMax - s, layer.heightMax + s, gateHeight));
            }
            [branch]
            if (abs(layer.curvatureGate) > 0.001f && heightmapIndex >= 0)
            {
                [branch]
                if (!curvReady)
                {
                    curvReady = true;
                    // Same 24 m laplacian as the PS (SurfaceTerrain::TerrainRidgeConvexity convention).
                    const float kCurvStepM = 24.0f;
                    const float2 hstep = kCurvStepM / float2(max(terrainWorldSizeX, 1.0f), max(terrainWorldSizeZ, 1.0f));
                    Texture2D hmap = bindless_textures[descriptor_index(heightmapIndex)];
                    const float hC = hmap.SampleLevel(sampler_linear_clamp, uv, 0).r;
                    const float hL = hmap.SampleLevel(sampler_linear_clamp, uv - float2(hstep.x, 0), 0).r;
                    const float hR = hmap.SampleLevel(sampler_linear_clamp, uv + float2(hstep.x, 0), 0).r;
                    const float hD = hmap.SampleLevel(sampler_linear_clamp, uv - float2(0, hstep.y), 0).r;
                    const float hU = hmap.SampleLevel(sampler_linear_clamp, uv + float2(0, hstep.y), 0).r;
                    const float lap = (hC - (hL + hR + hD + hU) * 0.25f) * (heightMax - heightMin);
                    gateCurv = lap / kCurvStepM;
                }
                const float want = (layer.curvatureGate > 0.0f) ? gateCurv : -gateCurv;
                const float curvSel = smoothstep(0.004f, 0.030f, want);
                mask *= lerp(1.0f, curvSel, saturate(abs(layer.curvatureGate)));
            }

            [branch]
            if (mask < 0.003f)
                continue;
            const half hmask = (half)saturate(mask);
            const float invTile = 1.0f / max(materialWorldTile * layer.tileScale, 0.01f);
            const float2 decalUV = worldXZ * invTile;

#ifdef UPDATE_BASECOLORMAP
            [branch]
            if (layer.tintStrength > 0.001f)
                c.rgb = lerp(c.rgb, c.rgb * (half3)layer.tintColor, hmask * (half)layer.tintStrength);
            [branch]
            if (layer.albedoDesc >= 0)
            {
                Texture2D decalTex = bindless_textures[descriptor_index(layer.albedoDesc)];
                float2 dim; decalTex.GetDimensions(dim.x, dim.y);
                const float lod = max(0.0f, log2(max(dim.x, dim.y) * texelWorld * invTile));
                half3 decalColor = (half3)decalTex.SampleLevel(sampler_linear_wrap, decalUV, lod).rgb;
                // Anti-tiling C — the same dual-frequency contract as the ground materials
                // (TP_SampleDualFreq): 2nd sample at kTerrainDualFreqRatio, mip + log2(ratio).
                [branch]
                if (vtDualFreqEnabled != 0)
                {
                    const float r = kTerrainDualFreqRatio;
                    const half3 c2 = (half3)decalTex.SampleLevel(sampler_linear_wrap, decalUV * r,
                                                                 max(0.0f, lod + log2(r))).rgb;
                    decalColor = lerp(decalColor, c2, (half)TerrainDualFreqMix(worldXZ));
                }
                decalColor *= macroTintAT;   // anti-tiling A on the decal's own colour
                c.rgb = lerp(c.rgb, decalColor, hmask);
            }
#endif
#ifdef UPDATE_NORMALMAP
            [branch]
            if (layer.albedoDesc >= 0 || layer.normalDesc >= 0)
            {
                [branch]
                if (layer.normalDesc >= 0)
                {
                    Texture2D decalNrm = bindless_textures[descriptor_index(layer.normalDesc)];
                    float2 dim; decalNrm.GetDimensions(dim.x, dim.y);
                    const float lod = max(0.0f, log2(max(dim.x, dim.y) * texelWorld * invTile));
                    const half2 dn = (half2)decalNrm.SampleLevel(sampler_linear_wrap, decalUV, lod).rg;
                    c.rg = lerp(c.rg, dn, hmask * (half)max(layer.normalStrength, 0.0f));
                }
            }
            else if (layer.normalStrength > 0.001f)
            {
                // Texture-less relief: tilt along the field's world gradient (T ~ +X, B ~ -Z).
                const half2 bump = (half2)(grad * (layer.normalStrength * mask));
                c.rg = saturate(c.rg + bump * 0.5h);
            }
#endif
#ifdef UPDATE_SURFACEMAP
            [branch]
            if (abs(layer.roughnessDelta) > 0.001f)
                c.g = saturate(c.g + hmask * (half)layer.roughnessDelta);
            [branch]
            if (abs(layer.aoDelta) > 0.001f)
                c.r = saturate(c.r + hmask * (half)layer.aoDelta);
#endif
        }
    }

    // ---- Ore overlay ----
    [branch]
    if (oreLayerCount > 0)
    {
        // Raw MATERIAL_SLOPE weight (blendmap layer 1), as OreOverlay_SlopeWeight reads it in the PS.
        const float oreSlopeW = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 1), 0).r;
        for (uint oi = 0; oi < oreLayerCount; oi++)
        {
            OreOverlayLayer ore = oreLayers[oi];
            float presence = 0.0f;
            [branch]
            if (ore.maskTexIndex >= 0)
                presence = bindless_textures[descriptor_index(ore.maskTexIndex)].SampleLevel(sampler_linear_clamp, uv, 0).r;
            [branch]
            if (presence < 0.005f)
                continue;
            const float slopeGate = smoothstep(ore.slopeBias - ore.slopeSoftness, ore.slopeBias + ore.slopeSoftness, oreSlopeW);
            const float oreBlend = presence * slopeGate * ore.opacity;
            [branch]
            if (oreBlend < 0.005f)
                continue;
            const float  tile  = max(ore.worldTileSize, 0.01f);
            const float2 oreUV = uv * float2(terrainWorldSizeX, terrainWorldSizeZ) / tile;   // PS: terrainUV * size / tile

#ifdef UPDATE_BASECOLORMAP
            [branch]
            if (ore.albedoDesc >= 0)
            {
                Texture2D t = bindless_textures[descriptor_index(ore.albedoDesc)];
                float2 dim; t.GetDimensions(dim.x, dim.y);
                const float lod = max(0.0f, log2(max(dim.x, dim.y) * texelWorld / tile));
                c.rgb = lerp(c.rgb, (half3)t.SampleLevel(sampler_linear_wrap, oreUV, lod).rgb, (half)oreBlend);
            }
#endif
#ifdef UPDATE_NORMALMAP
            [branch]
            if (ore.normalDesc >= 0)
            {
                Texture2D t = bindless_textures[descriptor_index(ore.normalDesc)];
                float2 dim; t.GetDimensions(dim.x, dim.y);
                const float lod = max(0.0f, log2(max(dim.x, dim.y) * texelWorld / tile));
                c.rg = lerp(c.rg, (half2)t.SampleLevel(sampler_linear_wrap, oreUV, lod).rg, (half)(oreBlend * 0.5f));
            }
#endif
#ifdef UPDATE_SURFACEMAP
            [branch]
            if (ore.surfaceDesc >= 0)
            {
                Texture2D t = bindless_textures[descriptor_index(ore.surfaceDesc)];
                float2 dim; t.GetDimensions(dim.x, dim.y);
                const float lod = max(0.0f, log2(max(dim.x, dim.y) * texelWorld / tile));
                const half4 s = (half4)t.SampleLevel(sampler_linear_wrap, oreUV, lod);
                c.g = lerp(c.g, s.g, (half)oreBlend);   // roughness
                c.r = lerp(c.r, s.r, (half)oreBlend);   // AO
            }
#endif
        }
    }
}

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (DTid.x >= push.write_size || DTid.y >= push.write_size)
		return;

	Texture2DArray blendmap = bindless_textures2DArray[descriptor_index(push.blendmap_texture)];
	ByteAddressBuffer blendmap_buffer = bindless_buffers[descriptor_index(push.blendmap_buffer)];

#if defined(UPDATE_BASECOLORMAP) || defined(UPDATE_EMISSIVEMAP)
	RWTexture2D<uint2> output = bindless_rwtextures_uint2[descriptor_index(push.output_texture)];
#else
	RWTexture2D<uint4> output = bindless_rwtextures_uint4[descriptor_index(push.output_texture)];
#endif

#ifdef UPDATE_BASECOLORMAP
	float3 block_rgb[16];
#endif // UPDATE_BASECOLORMAP

#ifdef UPDATE_EMISSIVEMAP
	float3 block_rgb[16];
#endif // UPDATE_EMISSIVEMAP

#ifdef UPDATE_NORMALMAP
	float block_x[16];
	float block_y[16];
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
	float3 block_rgb[16];
	float block_a[16];
#endif // UPDATE_SURFACEMAP

	for (uint idx = 0; idx < 16; ++idx)
	{
		const uint2 block_offset = block_offsets[idx];
		const int2 pixel = push.offset + DTid.xy * 4 + block_offset;
		const float2 uv = (pixel.xy + 0.5f) * push.resolution_rcp;
		// Material UV: tile the DDS vtMaterialTilingScale times across the terrain.
		// uv is in [0..1] terrain space, uv2 drives DDS wrap sampling directly.
		const float2 uv2 = float2(uv.x, 1 - uv.y) * vtMaterialTilingScale;

		// ===== ANTI-TILING C mask (per texel) =====
		// Same field the PS detail layer uses: FBM over CENTERED world XZ. The bake works in
		// terrain UV, so rebuild world XZ exactly as the VS does (terrainUV = (worldXZ-min)/size)
		// — any mismatch would give the near and far fields two different masks.
		float dualFreqMix = 0.5f;
		[branch]
		if (vtDualFreqEnabled != 0)
		{
			float2 worldXZ = terrainWorldMin + uv * float2(terrainWorldSizeX, terrainWorldSizeZ);
			dualFreqMix = TerrainDualFreqMix(worldXZ);
		}

		// ===== TRIPLANAR SETUP (per texel) =====
		// uvY == legacy uv2 (top-down). uvX/uvZ add the vertical (world-Y) projections; the
		// vertical tiling density matches the horizontal (vtMaterialTilingScale/terrainWorldSizeX
		// repeats per meter) so texels stay uniform on any slope. The DDS y-flip in uv2 only
		// reorients the texture, not the surface, so flat ground stays exactly as before.
		float3 tp_blend = float3(0, 1, 0);   // default = pure top-down (planar)
		float2 uvX = uv2, uvZ = uv2;
		if (vtTriplanarEnabled != 0 && heightmapIndex >= 0)
		{
			float3 geoN = TP_GeoNormal(uv);
			tp_blend = TP_BlendWeights(geoN, max(vtTriplanarSharpness, 1.0f));
			float worldY = TP_SampleHeightUV(uv);
			float vCoord = worldY * (vtMaterialTilingScale / terrainWorldSizeX);
			uvX = float2(uv2.y, vCoord);     // X-facing slopes: (worldZ, worldY)
			uvZ = float2(uv2.x, vCoord);     // Z-facing slopes: (worldX, worldY)
		}

		half4 total_color = 0;

		// ===== ЧИТАЕМ ВСЕ 8 ВЕСОВ ПОВЕРХНОСТИ =====
		// C2 (B-spline) reconstruction instead of bilinear: 8 m blendmap texels no longer show
		// as a staircase along painted/procedural material edges. Taps computed once per texel.
		const BlendmapBSpline bms = BlendmapBSplineSetup(blendmap, uv);

		// Базовые слои (0-3)
		float weight_base = BlendmapSampleBSpline(blendmap, bms, 0);
		float weight_slope = BlendmapSampleBSpline(blendmap, bms, 1);
		float weight_low = BlendmapSampleBSpline(blendmap, bms, 2);
		float weight_high = BlendmapSampleBSpline(blendmap, bms, 3);

		// Слои вариантов (4-7)
		float weight_base_var = 0;
		float weight_slope_var = 0;
		float weight_low_var = 0;
		float weight_high_var = 0;

		if (push.blendmap_layers >= 8)
		{
			weight_base_var = BlendmapSampleBSpline(blendmap, bms, 4);
			weight_slope_var = BlendmapSampleBSpline(blendmap, bms, 5);
			weight_low_var = BlendmapSampleBSpline(blendmap, bms, 6);
			weight_high_var = BlendmapSampleBSpline(blendmap, bms, 7);
		}

		// Биомные слои (8-11)
		float weight_equatorial = 0;
		float weight_tropical = 0;
		float weight_temperate = 0;
		float weight_polar = 0;

		if (push.blendmap_layers >= 12)
		{
			weight_equatorial = BlendmapSampleBSpline(blendmap, bms, 8);
			weight_tropical = BlendmapSampleBSpline(blendmap, bms, 9);
			weight_temperate = BlendmapSampleBSpline(blendmap, bms, 10);
			weight_polar = BlendmapSampleBSpline(blendmap, bms, 11);
		}
		else
		{
			weight_temperate = 1.0f;
		}

		// ===== ИСПРАВЛЕНИЕ: Нормализуем ВСЕ 8 весов поверхности ВМЕСТЕ =====
		// Веса уже нормализованы на C++ стороне, но из-за интерполяции текстур
		// сумма может немного отличаться от 1.0
		float surface_total = weight_base + weight_base_var +
		                      weight_slope + weight_slope_var +
		                      weight_low + weight_low_var +
		                      weight_high + weight_high_var + 0.0001f;

		weight_base /= surface_total;
		weight_base_var /= surface_total;
		weight_slope /= surface_total;
		weight_slope_var /= surface_total;
		weight_low /= surface_total;
		weight_low_var /= surface_total;
		weight_high /= surface_total;
		weight_high_var /= surface_total;

		// Нормализуем веса биомов
		float biome_total = weight_equatorial + weight_tropical + weight_temperate + weight_polar + 0.0001f;
		weight_equatorial /= biome_total;
		weight_tropical /= biome_total;
		weight_temperate /= biome_total;
		weight_polar /= biome_total;

		// Создаём массивы весов
		// ВАЖНО: Порядок соответствует enum в wiTerrain.h:
		// MATERIAL_BASE=0, MATERIAL_BASE_VARIANT1=1, MATERIAL_SLOPE=2, MATERIAL_SLOPE_VARIANT1=3,
		// MATERIAL_LOW_ALTITUDE=4, MATERIAL_LOW_VARIANT1=5, MATERIAL_HIGH_ALTITUDE=6, MATERIAL_HIGH_VARIANT1=7
		const float surface_weights[8] = {
			weight_base,      // 0: MATERIAL_BASE
			weight_base_var,  // 1: MATERIAL_BASE_VARIANT1
			weight_slope,     // 2: MATERIAL_SLOPE
			weight_slope_var, // 3: MATERIAL_SLOPE_VARIANT1
			weight_low,       // 4: MATERIAL_LOW_ALTITUDE
			weight_low_var,   // 5: MATERIAL_LOW_VARIANT1
			weight_high,      // 6: MATERIAL_HIGH_ALTITUDE
			weight_high_var   // 7: MATERIAL_HIGH_VARIANT1
		};

		const float biome_weights[4] = {
			weight_equatorial,
			weight_tropical,
			weight_temperate,
			weight_polar
		};

		// ===== СПЕЦИАЛЬНЫЕ МАТЕРИАЛЫ (гравий/голая земля/песок, слои 12-14) =====
		// Не участвуют в процедурной генерации биомов — только кисть (PaintMaterialInArea)
		// или явный вызов из игрового кода. Не аддитивны поверх грид-блендинга: занимают
		// свою долю веса (partition of unity), поэтому цвет 32-материальной сетки масштабируется
		// на (1 - specialWeightSum) ДО того, как слои 12-14 добавятся ниже в "спец-материалы".
		float special_weight_sum = 0.0f;
		if (push.blendmap_layers >= 15)
		{
			float w_gravel = BlendmapSampleBSpline(blendmap, bms, 12);
			float w_dirt   = BlendmapSampleBSpline(blendmap, bms, 13);
			float w_sand   = BlendmapSampleBSpline(blendmap, bms, 14);
			special_weight_sum = saturate(w_gravel + w_dirt + w_sand);
		}
		const float grid_scale = 1.0f - special_weight_sum;

		// ===== GROUND ZONES (terrainGroundZones.hlsli) — once per texel, applied per biome below =====
		const float2 gzWorldXZ = terrainWorldMin + uv * float2(terrainWorldSizeX, terrainWorldSizeZ);
		const GroundZones gz = GZ_Evaluate(gzWorldXZ, uv);
		float4 zone_mat_weights = 0;   // absolute weights: 3 real zone materials (slots 35..37) + forest podzol (33)

		// ===== СМЕШИВАНИЕ: 4 биома × 8 типов поверхности = 32 комбинации =====
		for (uint biome_idx = 0; biome_idx < 4; ++biome_idx)
		{
			float biome_weight = biome_weights[biome_idx];
			if (biome_weight < 0.001f)
				continue;

			// The zone split depends on the biome (which slot is litter / soil), so each biome
			// redistributes its own copy of the 8 surface weights.
			float zone_weights[8];
			[unroll] for (uint zi = 0; zi < 8; ++zi) zone_weights[zi] = surface_weights[zi];
			GroundZones gzB = gz;   // comes back scaled to the legacy (non-material) remainder
			float4 zoneMat;
			GZ_ApplyWeights(zone_weights, biome_idx, gzB, zoneMat);
			zone_mat_weights += biome_weight * zoneMat;

			for (uint surface_idx = 0; surface_idx < 8; ++surface_idx)
			{
				float surface_weight = zone_weights[surface_idx];
				if (surface_weight < 0.001f)
					continue;

				float weight = biome_weight * surface_weight;

				// Индекс материала: biome * 8 + surface
				uint material_lookup_index = biome_idx * 8 + surface_idx;
				uint materialIndex = blendmap_buffer.Load(push.blendmap_buffer_offset + material_lookup_index * sizeof(uint));
				ShaderMaterial material = load_material(materialIndex);

#ifdef UPDATE_BASECOLORMAP
				float4 baseColor = material.GetBaseColor();
				[branch]
				if (material.textures[BASECOLORMAP].IsValid())
				{
					Texture2D tex = bindless_textures[descriptor_index(material.textures[BASECOLORMAP].texture_descriptor)];
					float2 dim = 0;
					tex.GetDimensions(dim.x, dim.y);
					float lod = ComputeMaterialLOD(dim, push.resolution_rcp);
					half4 baseColorMap = TP_SampleDualFreq(tex, uvX, uv2, uvZ, tp_blend, lod, dualFreqMix);
					baseColor *= baseColorMap;
				}
				baseColor.rgb *= GZ_AlbedoTint(biome_idx, surface_idx, gzB);
				total_color += weight * baseColor;
#endif // UPDATE_BASECOLORMAP

#ifdef UPDATE_NORMALMAP
				half2 normalMap = half2(0.5, 0.5);
				[branch]
				if (material.textures[NORMALMAP].IsValid())
				{
					Texture2D tex = bindless_textures[descriptor_index(material.textures[NORMALMAP].texture_descriptor)];
					float2 dim = 0;
					tex.GetDimensions(dim.x, dim.y);
					float lod = ComputeNormalMaterialLOD(dim, push.resolution_rcp);
					normalMap = TP_Sample(tex, uvX, uv2, uvZ, tp_blend, lod).rg;
				}
				total_color.rg += weight * normalMap;
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
				// A = DISPLACEMENT (height), not reflectance — see the ALPHA = HEIGHT note above.
				float4 surface = float4(1, material.GetRoughness(), material.GetMetalness(), 1.0f);
				[branch]
				if (material.textures[SURFACEMAP].IsValid())
				{
					Texture2D tex = bindless_textures[descriptor_index(material.textures[SURFACEMAP].texture_descriptor)];
					float2 dim = 0;
					tex.GetDimensions(dim.x, dim.y);
					float lod = ComputeMaterialLOD(dim, push.resolution_rcp);
					half4 surfaceMap = TP_Sample(tex, uvX, uv2, uvZ, tp_blend, lod);
					surface.rgb *= surfaceMap.rgb;
				}
				[branch]
				if (material.textures[DISPLACEMENTMAP].IsValid())
				{
					Texture2D dtex = bindless_textures[descriptor_index(material.textures[DISPLACEMENTMAP].texture_descriptor)];
					float2 ddim = 0;
					dtex.GetDimensions(ddim.x, ddim.y);
					float dlod = ComputeMaterialLOD(ddim, push.resolution_rcp);
					surface.a = TP_Sample(dtex, uvX, uv2, uvZ, tp_blend, dlod).r;
				}
				total_color += weight * surface;
#endif // UPDATE_SURFACEMAP

#ifdef UPDATE_EMISSIVEMAP
				float4 emissiveColor = 0;
				[branch]
				if (material.textures[EMISSIVEMAP].IsValid())
				{
					Texture2D tex = bindless_textures[descriptor_index(material.textures[EMISSIVEMAP].texture_descriptor)];
					float2 dim = 0;
					tex.GetDimensions(dim.x, dim.y);
					float lod = ComputeMaterialLOD(dim, push.resolution_rcp);
					half4 emissiveMap = TP_Sample(tex, uvX, uv2, uvZ, tp_blend, lod);
					emissiveColor.rgb = emissiveMap.rgb * emissiveMap.a;
					emissiveColor.a = emissiveMap.a;
				}
				total_color += weight * emissiveColor;
#endif // UPDATE_EMISSIVEMAP
			} // surface_idx
		} // biome_idx

		// ===== REAL GROUND-ZONE MATERIALS (slots 35..37: dry grass / trampled / litter) =====
		// Their weight was taken out of the grid slots above (partition of unity kept), so they
		// belong to the grid share and are scaled by grid_scale together with it. Own UV scale per
		// material: uv * s and the source mip +log2(s).
		[loop]
		for (uint zone_idx = 0; zone_idx < GZ_ZONE_WEIGHT_COUNT; ++zone_idx)
		{
			const float weight = zone_mat_weights[zone_idx];
			if (weight < 0.001f)
				continue;
			const float zs = max(groundZoneMatUVScale[zone_idx], 0.01f);
			const float zlod = log2(zs);
			const float2 zuvX = uvX * zs, zuvY = uv2 * zs, zuvZ = uvZ * zs;
			uint materialIndex = blendmap_buffer.Load(push.blendmap_buffer_offset + GZ_ZoneMaterialSlot(zone_idx) * sizeof(uint));
			ShaderMaterial material = load_material(materialIndex);

#ifdef UPDATE_BASECOLORMAP
			float4 baseColor = material.GetBaseColor();
			[branch]
			if (material.textures[BASECOLORMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[BASECOLORMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float lod = max(0.0f, ComputeMaterialLOD(dim, push.resolution_rcp) + zlod);
				baseColor *= TP_SampleDualFreq(tex, zuvX, zuvY, zuvZ, tp_blend, lod, dualFreqMix);
			}
			total_color += weight * baseColor;
#endif // UPDATE_BASECOLORMAP

#ifdef UPDATE_NORMALMAP
			half2 normalMap = half2(0.5, 0.5);
			[branch]
			if (material.textures[NORMALMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[NORMALMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float lod = max(0.0f, ComputeNormalMaterialLOD(dim, push.resolution_rcp) + zlod);
				normalMap = TP_Sample(tex, zuvX, zuvY, zuvZ, tp_blend, lod).rg;
			}
			total_color.rg += weight * normalMap;
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
			float4 surface = float4(1, material.GetRoughness(), material.GetMetalness(), 1.0f);
			[branch]
			if (material.textures[SURFACEMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[SURFACEMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float lod = max(0.0f, ComputeMaterialLOD(dim, push.resolution_rcp) + zlod);
				surface.rgb *= TP_Sample(tex, zuvX, zuvY, zuvZ, tp_blend, lod).rgb;
			}
			[branch]
			if (material.textures[DISPLACEMENTMAP].IsValid())
			{
				Texture2D dtex = bindless_textures[descriptor_index(material.textures[DISPLACEMENTMAP].texture_descriptor)];
				float2 ddim = 0;
				dtex.GetDimensions(ddim.x, ddim.y);
				float dlod = max(0.0f, ComputeMaterialLOD(ddim, push.resolution_rcp) + zlod);
				surface.a = TP_Sample(dtex, zuvX, zuvY, zuvZ, tp_blend, dlod).r;
			}
			total_color += weight * surface;
#endif // UPDATE_SURFACEMAP
			// UPDATE_EMISSIVEMAP: ground has no emission, a zone texel contributes black (nothing to add).
		} // zone materials

		// Scale the 32-material grid contribution down so the special layers below (which
		// use their own absolute weight, not renormalized against the grid) properly REPLACE
		// rather than ADD to the grid color — grid_scale + special_weight_sum == 1.
		total_color *= grid_scale;

		// ===== СПЛАЙН-МАТЕРИАЛЫ / СПЕЦ-МАТЕРИАЛЫ (слои 12+, здесь ровно 12-14) =====
		for (int spline_index = 12; spline_index < push.blendmap_layers; ++spline_index)
		{
			float weight = BlendmapSampleBSpline(blendmap, bms, spline_index);   // must match special_weight_sum above
			if (weight < 0.001f)
				continue;

			// После 32 базовых материалов (4 биома × 8 типов)
			uint material_lookup_index = 32 + (spline_index - 12);
			uint materialIndex = blendmap_buffer.Load(push.blendmap_buffer_offset + material_lookup_index * sizeof(uint));
			ShaderMaterial material = load_material(materialIndex);

#ifdef UPDATE_BASECOLORMAP
			float4 baseColor = material.GetBaseColor();
			[branch]
			if (material.textures[BASECOLORMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[BASECOLORMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float lod = ComputeMaterialLOD(dim, push.resolution_rcp);
				half4 baseColorMap = TP_SampleDualFreq(tex, uvX, uv2, uvZ, tp_blend, lod, dualFreqMix);
				baseColor *= baseColorMap;
			}
			total_color += weight * baseColor;
#endif // UPDATE_BASECOLORMAP

#ifdef UPDATE_NORMALMAP
			half2 normalMap = half2(0.5, 0.5);
			[branch]
			if (material.textures[NORMALMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[NORMALMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float lod = ComputeNormalMaterialLOD(dim, push.resolution_rcp);
				normalMap = TP_Sample(tex, uvX, uv2, uvZ, tp_blend, lod).rg;
			}
			total_color.rg += weight * normalMap;
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
			// A = DISPLACEMENT (height), not reflectance — see the ALPHA = HEIGHT note above.
			float4 surface = float4(1, material.GetRoughness(), material.GetMetalness(), 1.0f);
			[branch]
			if (material.textures[SURFACEMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[SURFACEMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float lod = ComputeMaterialLOD(dim, push.resolution_rcp);
				half4 surfaceMap = TP_Sample(tex, uvX, uv2, uvZ, tp_blend, lod);
				surface.rgb *= surfaceMap.rgb;
			}
			[branch]
			if (material.textures[DISPLACEMENTMAP].IsValid())
			{
				Texture2D dtex = bindless_textures[descriptor_index(material.textures[DISPLACEMENTMAP].texture_descriptor)];
				float2 ddim = 0;
				dtex.GetDimensions(ddim.x, ddim.y);
				float dlod = ComputeMaterialLOD(ddim, push.resolution_rcp);
				surface.a = TP_Sample(dtex, uvX, uv2, uvZ, tp_blend, dlod).r;
			}
			total_color += weight * surface;
#endif // UPDATE_SURFACEMAP

#ifdef UPDATE_EMISSIVEMAP
			float4 emissiveColor = 0;
			[branch]
			if (material.textures[EMISSIVEMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[EMISSIVEMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float lod = ComputeMaterialLOD(dim, push.resolution_rcp);
				half4 emissiveMap = TP_Sample(tex, uvX, uv2, uvZ, tp_blend, lod);
				emissiveColor.rgb = emissiveMap.rgb * emissiveMap.a;
				emissiveColor.a = emissiveMap.a;
			}
			total_color += weight * emissiveColor;
#endif // UPDATE_EMISSIVEMAP
		} // spline materials

#if defined(UPDATE_BASECOLORMAP) || defined(UPDATE_NORMALMAP) || defined(UPDATE_SURFACEMAP)
		// Macro tint / decal layers / ore, baked on top of the blended materials (see Bake_Overlays).
		[branch]
		if (vtOverlaysBaked != 0)
			Bake_Overlays(uv, push.resolution_rcp, blendmap, total_color);
#endif

#ifdef UPDATE_BASECOLORMAP
		block_rgb[idx] = ApplySRGBCurve_Fast(total_color.rgb);
#endif // UPDATE_BASECOLORMAP

#ifdef UPDATE_NORMALMAP
		block_x[idx] = total_color.r;
		block_y[idx] = total_color.g;
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
		block_rgb[idx] = total_color.rgb;
		block_a[idx] = total_color.a;
#endif // UPDATE_SURFACEMAP

#ifdef UPDATE_EMISSIVEMAP
		block_rgb[idx] = ApplySRGBCurve_Fast(total_color.rgb);
#endif // UPDATE_EMISSIVEMAP
	}

	const uint2 write_coord = push.write_offset + DTid.xy;

#ifdef UPDATE_BASECOLORMAP
	output[write_coord] = CompressBC1Block(block_rgb);
#endif // UPDATE_BASECOLORMAP

#ifdef UPDATE_NORMALMAP
	output[write_coord] = CompressBC5Block(block_x, block_y);
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
	output[write_coord] = CompressBC3Block(block_rgb, block_a);
#endif // UPDATE_SURFACEMAP

#ifdef UPDATE_EMISSIVEMAP
	output[write_coord] = CompressBC1Block(block_rgb);
#endif // UPDATE_EMISSIVEMAP
}
