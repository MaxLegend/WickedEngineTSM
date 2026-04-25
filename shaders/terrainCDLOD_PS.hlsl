#include "globals.hlsli"
#include "lightingHF.hlsli"
#include "ShaderInterop_Renderer.h"
#include "ShaderInterop_CDLODTerrain.h"
#include "ShaderInterop_TerrainDecal.h"
#include "ShaderInterop_CDLODOre.h"

#define WETMAP_DEBUG_VISUAL 0
#define DECAL_DEBUG_VISUAL 0

// Explicit atlas bindings (sparse textures for VT sampling)
Texture2D<half4>  vtAlbedo  : register(t2);
Texture2D<half4>  vtNormal  : register(t3);
Texture2D<half4>  vtSurface : register(t4);
RWTexture2D<uint> g_feedbackMap : register(u0);

struct PixelInput
{
    float4 pos       : SV_POSITION;
    float3 worldPos  : TEXCOORD0;
    float2 terrainUV : TEXCOORD1;
    float3 normal    : NORMAL;
};

// Full virtual texture sampling — mirrors ShaderTextureSlot::SampleVirtual
half4 SampleVT(Texture2D<half4> atlas, float2 uv, float virtual_lod)
{
    virtual_lod = max(0, virtual_lod);

    Texture2D<uint4> residency_map =
        bindless_textures_uint4[descriptor_index(vtResidencyDescriptor)];

    float2 atlas_dim;
    atlas.GetDimensions(atlas_dim.x, atlas_dim.y);
    const float2 atlas_dim_rcp = rcp(atlas_dim);

    const uint max_nonpacked_lod = vtMaxNonPackedLod;
    virtual_lod = min(virtual_lod, max_nonpacked_lod + SVT_PACKED_MIP_COUNT);
    bool packed_mips = uint(virtual_lod) > max_nonpacked_lod;

    uint2 pixel = uint2(saturate(uv) * vtVirtualTileCount);

    uint4 residency = residency_map.Load(
        uint3(pixel >> uint(virtual_lod), min(max_nonpacked_lod, uint(virtual_lod))));
    uint2 tile = packed_mips ? residency.zw : residency.xy;
    const float clamped_lod = (virtual_lod < (float)max_nonpacked_lod)
        ? max(virtual_lod, (float)residency.z)
        : virtual_lod;

    // Mip - more detailed
    half4 value0;
    {
        uint lod0 = uint(clamped_lod);
        const uint packed_mip_idx = packed_mips ? uint(virtual_lod - max_nonpacked_lod - 1) : 0u;
        uint2 tile_pixel_upperleft = tile * SVT_TILE_SIZE_PADDED
            + SVT_TILE_BORDER
            + SVT_PACKED_MIP_OFFSETS[packed_mip_idx];
        uint2 virtual_lod_dim = max(4u, uint2(vtVirtualImageDim) >> lod0);
        float2 virtual_pixel  = uv * virtual_lod_dim;
        float2 virtual_tile_pixel = fmod(virtual_pixel, SVT_TILE_SIZE);
        float2 atlas_tile_pixel   = tile_pixel_upperleft + 0.5 + virtual_tile_pixel;
        value0 = atlas.SampleLevel(sampler_linear_clamp, atlas_tile_pixel * atlas_dim_rcp, 0);
    }

    // Mip - less detailed
    half4 value1;
    {
        uint lod1 = uint(clamped_lod + 1);
        bool packed1 = lod1 > max_nonpacked_lod;
        const uint packed_mip_idx1 = packed1 ? uint(lod1 - max_nonpacked_lod - 1) : 0u;
        residency = residency_map.Load(uint3(pixel >> lod1, min(max_nonpacked_lod, lod1)));
        uint2 tile1 = packed1 ? residency.zw : residency.xy;
        uint2 tile_pixel_upperleft1 = tile1 * SVT_TILE_SIZE_PADDED
            + SVT_TILE_BORDER
            + SVT_PACKED_MIP_OFFSETS[packed_mip_idx1];
        uint2 virtual_lod_dim1 = max(4u, uint2(vtVirtualImageDim) >> lod1);
        float2 virtual_pixel1  = uv * virtual_lod_dim1;
        float2 virtual_tile_pixel1 = fmod(virtual_pixel1, SVT_TILE_SIZE);
        float2 atlas_tile_pixel1   = tile_pixel_upperleft1 + 0.5 + virtual_tile_pixel1;
        value1 = atlas.SampleLevel(sampler_linear_clamp, atlas_tile_pixel1 * atlas_dim_rcp, 0);
    }

    return lerp(value0, value1, (half)frac(clamped_lod));
}

// ============================================================================
// Anti-tiling: per-tile random UV offset (replaces 90-deg rotation).
// Rotation creates seams on textures that are only seamless in standard
// orientation. Offset preserves orientation — wrap sampler hides the boundary.
// ============================================================================

// Returns two independent [0,1) offsets packed from a single integer hash
float2 GetTileOffset(int2 tileIdx)
{
    uint h = (uint)tileIdx.x * 1664525u ^ (uint)tileIdx.y * 22695477u;
    h ^= h >> 16u;
    h *= 0x45d9f3bu;
    h ^= h >> 16u;
    return float2(float(h & 0xFFFFu), float(h >> 16u)) * (1.0f / 65536.0f);
}

// Bilinear 4-cell stochastic VT sample. C0-continuous at tile edges because
// both pixels on either side of any boundary share the same dominant cell
// (and its offset). [branch] skips cells with negligible bilinear weight,
// so interior pixels cost ~1 SampleVT call and edge pixels cost ~2.
half4 SampleVT_Stochastic(Texture2D<half4> atlas, float2 uv, float tilingScale, float lod)
{
    float2 matCell  = uv * tilingScale;
    int2   tileBase = int2(floor(matCell));
    float2 f        = frac(matCell);

    float w00 = (1.0f - f.x) * (1.0f - f.y);
    float w10 = f.x           * (1.0f - f.y);
    float w01 = (1.0f - f.x) * f.y;
    float w11 = f.x           * f.y;

    const float kMinW = 0.005f;
    half4 result = (half4)0;

    // Cell (0,0) — dominant on interior pixels; always processed
    {
        float2 off = GetTileOffset(tileBase);
        float2 sUV = (float2(tileBase) + frac(f + off)) / tilingScale;
        result += (half)w00 * SampleVT(atlas, sUV, lod);
    }
    [branch] if (w10 > kMinW)
    {
        int2   idx = tileBase + int2(1, 0);
        float2 off = GetTileOffset(idx);
        float2 sUV = (float2(idx) + frac(f - float2(1.0f, 0.0f) + off)) / tilingScale;
        result += (half)w10 * SampleVT(atlas, sUV, lod);
    }
    [branch] if (w01 > kMinW)
    {
        int2   idx = tileBase + int2(0, 1);
        float2 off = GetTileOffset(idx);
        float2 sUV = (float2(idx) + frac(f - float2(0.0f, 1.0f) + off)) / tilingScale;
        result += (half)w01 * SampleVT(atlas, sUV, lod);
    }
    [branch] if (w11 > kMinW)
    {
        int2   idx = tileBase + int2(1, 1);
        float2 off = GetTileOffset(idx);
        float2 sUV = (float2(idx) + frac(f - float2(1.0f, 1.0f) + off)) / tilingScale;
        result += (half)w11 * SampleVT(atlas, sUV, lod);
    }

    return result;
}

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    float2 uv = input.terrainUV;

    float wetness = 0.0f;
    if (wetmapTexIndex >= 0)
    {
        Texture2D<float4> wetTex = bindless_textures[descriptor_index(wetmapTexIndex)];
        wetness = saturate(wetTex.SampleLevel(sampler_linear_clamp, uv, 0).r);
    }

    // Compute LOD once — reuse for feedback, VT sampling, detail fade, decals, ore
    float2 duvdx = ddx_coarse(uv);
    float2 duvdy = ddy_coarse(uv);
    float2 scaledDx = duvdx * vtVirtualImageDim;
    float2 scaledDy = duvdy * vtVirtualImageDim;
    float maxD = max(dot(scaledDx, scaledDx), dot(scaledDy, scaledDy));
    float lod = clamp(0.5f * log2(max(maxD, 1e-8f)), 0.0f,
                      (float)(vtMaxNonPackedLod + SVT_PACKED_MIP_COUNT));

    // VT feedback — request the needed mip at the true terrain UV
    if (vtResidencyDescriptor >= 0)
    {
        uint reqMip = (uint)lod;
        uint2 fbSize = uint2(feedbackMapSize);
        uint2 fbPx   = min(uint2(saturate(uv) * feedbackMapSize), fbSize - 1u);
        InterlockedMin(g_feedbackMap[fbPx], reqMip);
    }

    half4 albedo;
    half4 normalSample;
    half4 surfaceSamp;

    if (vtResidencyDescriptor >= 0)
    {
        // Stochastic bilinear blend: seamless on any wrap-seamless texture.
        // Avoids 90-deg rotation which creates directional seams on textures
        // that are only seamless in their standard orientation.
        if (vtMaterialTilingScale > 0.5f)
        {
            albedo       = SampleVT_Stochastic(vtAlbedo,  uv, vtMaterialTilingScale, lod);
            normalSample = SampleVT_Stochastic(vtNormal,  uv, vtMaterialTilingScale, lod);
            surfaceSamp  = SampleVT_Stochastic(vtSurface, uv, vtMaterialTilingScale, lod);
        }
        else
        {
            albedo       = SampleVT(vtAlbedo,  uv, lod);
            normalSample = SampleVT(vtNormal,  uv, lod);
            surfaceSamp  = SampleVT(vtSurface, uv, lod);
        }
    }
    else
    {
        albedo       = half4(0.4h, 0.35h, 0.25h, 1.0h);
        normalSample = half4(0.5h, 0.5h, 1.0h, 1.0h);
        surfaceSamp  = half4(1.0h, 0.7h, 0.0h, 1.0h);
    }

    // =========================================================================
    // DETAIL LAYER — bypass VT for close-up full-res DDS sampling
    // At low VT LOD (close camera), VT resolution is limited to
    // vtVirtualImageDim/vtMaterialTilingScale px per material repeat.
    // This layer samples DDS textures directly to restore full DDS sharpness.
    // =========================================================================
    [branch]
    if (vtDetailBlendmapDesc >= 0 && vtDetailMaterialBufDesc >= 0)
    {
        // detailFade=1 when lod <= blendStart (close), 0 when lod >= blendEnd (far)
        float detailFade = 1.0f - saturate(
            (lod - vtDetailBlendStart) /
            max(vtDetailBlendEnd - vtDetailBlendStart, 0.0001f));

        [branch]
        if (detailFade > 0.001f)
        {
            Texture2DArray bmap = bindless_textures2DArray[descriptor_index(vtDetailBlendmapDesc)];
            ByteAddressBuffer matBuf = bindless_buffers[descriptor_index(vtDetailMaterialBufDesc)];

            // Material UV: no rotation — blendmap variety provides sufficient close-up
            // variation and rotation causes visible seams on non-fully-seamless textures.
            // The wrap sampler handles tiling; ddx/ddy are computed from the plain UV.
            float2 matUV = float2(uv.x, 1.0f - uv.y) * vtMaterialTilingScale;
            float2 matDx = ddx(matUV);
            float2 matDy = ddy(matUV);

            // Surface weights: layers 0-3 primary + layers 4-7 variants.
            // Layout matches VT CS: sw[sj] → material_lookup_index = biome*8 + sj
            // 0=base, 1=base_var, 2=slope, 3=slope_var,
            // 4=low,  5=low_var,  6=high,  7=high_var
            float sw[8] = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
            sw[0] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 0), 0).r; // base
            sw[2] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 1), 0).r; // slope
            sw[4] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 2), 0).r; // low
            sw[6] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 3), 0).r; // high

            // Variant weights (layers 4-7 in blendmap → sw slots 1,3,5,7)
            [branch]
            if (vtDetailBlendmapLayerCount >= 8)
            {
                sw[1] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 4), 0).r; // base_var
                sw[3] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 5), 0).r; // slope_var
                sw[5] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 6), 0).r; // low_var
                sw[7] = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 7), 0).r; // high_var
            }

            // Normalize all 8 weights together — mirrors VT CS normalization
            float st = sw[0]+sw[1]+sw[2]+sw[3]+sw[4]+sw[5]+sw[6]+sw[7] + 1e-4f;
            [unroll] for (uint k = 0; k < 8; k++) sw[k] /= st;

            // Biome weights (layers 8-11), fallback to temperate if unavailable
            float wb0 = 0, wb1 = 0, wb2 = 1, wb3 = 0;
            [branch]
            if (vtDetailBlendmapLayerCount >= 12)
            {
                wb0 = bmap.SampleLevel(sampler_linear_clamp, float3(uv,  8), 0).r;
                wb1 = bmap.SampleLevel(sampler_linear_clamp, float3(uv,  9), 0).r;
                wb2 = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 10), 0).r;
                wb3 = bmap.SampleLevel(sampler_linear_clamp, float3(uv, 11), 0).r;
                float bt = wb0 + wb1 + wb2 + wb3 + 1e-4f;
                wb0 /= bt; wb1 /= bt; wb2 /= bt; wb3 /= bt;
            }

            float bw[4] = { wb0, wb1, wb2, wb3 };

            half3 detail_color  = 0;
            half2 detail_normal = half2(0.5h, 0.5h);
            half  accum_color   = 0;
            half  accum_normal  = 0;

            // 4 biomes × 8 surface slots = 32 combos, matching VT CS layout exactly.
            // sj IS the direct material buffer index: lookup = biome*8 + sj
            for (uint bi = 0; bi < 4; ++bi)
            {
                [branch]
                if (bw[bi] < 0.002f) continue;

                for (uint sj = 0; sj < 8; ++sj)
                {
                    [branch]
                    if (sw[sj] < 0.002f) continue;

                    half w = (half)(bw[bi] * sw[sj]);
                    uint lookup = bi * 8u + sj;
                    uint matIdx = matBuf.Load(vtDetailMaterialBufOffset + lookup * 4u);
                    ShaderMaterial mat = load_material(matIdx);

                    [branch]
                    if (mat.textures[BASECOLORMAP].IsValid())
                    {
                        Texture2D colTex = bindless_textures[
                            descriptor_index(mat.textures[BASECOLORMAP].texture_descriptor)];
                        half3 c = colTex.SampleGrad(sampler_linear_wrap, matUV, matDx, matDy).rgb;
                        detail_color = mad(w, c, detail_color);
                        accum_color += w;
                    }

                    [branch]
                    if (mat.textures[NORMALMAP].IsValid())
                    {
                        Texture2D nrmTex = bindless_textures[
                            descriptor_index(mat.textures[NORMALMAP].texture_descriptor)];
                        half2 n = nrmTex.SampleGrad(sampler_linear_wrap, matUV, matDx, matDy).rg;
                        detail_normal = mad(w, n, detail_normal);
                        accum_normal += w;
                    }
                }
            }

            // Normalize by accumulated weight (handles missing textures gracefully)
            [branch]
            if (accum_color > 0.001h)
            {
                detail_color /= accum_color;
                albedo.rgb = (half3)lerp((float3)albedo.rgb, (float3)detail_color, detailFade);
            }
            [branch]
            if (accum_normal > 0.001h)
            {
                detail_normal /= accum_normal;
                normalSample.rg = lerp(normalSample.rg, detail_normal, (half)detailFade);
            }
        }
    }
    // =========================================================================
    // END DETAIL LAYER
    // =========================================================================

    // =========================================================================
    // TERRAIN DECAL OVERLAY
    // Fix 1: noise from terrainUV — continuous at LOD morph seams
    // Fix 2: SampleLevel(lod) — mip from camera distance, not mesh density
    // =========================================================================
    [branch]
    if (layerCount > 0)
    {
        float globalSeed = float(noiseSeed) * 0.0073f;

        // VT lod=0 → close → decal mip 0; lod=8 → far → decal mip 7
        float decalMip = clamp(lod, 0.0f, 7.0f);

        for (uint dl = 0; dl < layerCount; dl++)
        {
            TerrainDecalLayer layer = layers[dl];

            // FBM from terrainUV * terrainWorldSize — C0-continuous at LOD morph seams
            float2 noiseCoord = input.terrainUV
                * float2(terrainWorldSizeX, terrainWorldSizeZ)
                * layer.noiseFrequency;

            float noiseVal = TerrainDecal_FBM(noiseCoord, globalSeed + layer.noiseSeedOffset, noiseOctaves);
            float mask = smoothstep(
                layer.noiseThreshold - layer.noiseEdgeSoftness,
                layer.noiseThreshold + layer.noiseEdgeSoftness,
                noiseVal) * layer.opacity;

#if DECAL_DEBUG_VISUAL == 1
            albedo.rgb = lerp(albedo.rgb, half3(0.0h, (half)noiseVal, 0.0h), 0.85h);
            continue;
#elif DECAL_DEBUG_VISUAL == 2
            albedo.rgb = lerp(albedo.rgb, half3((half)mask, 0.0h, 0.0h), 0.85h);
            continue;
#endif

            [branch]
            if (mask < 0.001f)
                continue;

            float2 decalUV = input.terrainUV
                * float2(terrainWorldSizeX, terrainWorldSizeZ)
                / max(layer.worldTileSize, 0.01f);

            [branch]
            if (layer.albedoDesc >= 0)
            {
                Texture2D decalTex = bindless_textures[descriptor_index(layer.albedoDesc)];
                half3 decalColor = (half3)decalTex.SampleLevel(sampler_linear_wrap, decalUV, decalMip).rgb;
                albedo.rgb = lerp(albedo.rgb, decalColor, (half)mask);
            }

            [branch]
            if (layer.normalDesc >= 0)
            {
                Texture2D decalNrm = bindless_textures[descriptor_index(layer.normalDesc)];
                half2 decalN = (half2)decalNrm.SampleLevel(sampler_linear_wrap, decalUV, decalMip).rg;
                normalSample.rg = lerp(normalSample.rg, decalN, (half)(mask * 0.5f));
            }
        }
    }
    // =========================================================================
    // END TERRAIN DECAL OVERLAY
    // =========================================================================

    // =========================================================================
    // ORE OVERLAY — slope-gated, deposit-footprint-masked ore texture layers.
    // Pipeline stage: Pixel Shader (terrainCDLOD_PS.hlsl)
    // =========================================================================
    [branch]
    if (oreLayerCount > 0)
    {
        float oreSlopeW;
        if (vtDetailBlendmapDesc >= 0)
        {
            oreSlopeW = OreOverlay_SlopeWeight(uv, vtDetailBlendmapDesc);
        }
        else
        {
            // Fallback: derive slope weight from vertex normal (y≈1 flat, y≈0 vertical)
            oreSlopeW = saturate(1.0f - input.normal.y);
        }

        float oreMip = clamp(lod, 0.0f, 7.0f);

        for (uint oi = 0; oi < oreLayerCount; oi++)
        {
            OreOverlayLayer oreLayer = oreLayers[oi];

            float depositPresence = 0.0f;
            [branch]
            if (oreLayer.maskTexIndex >= 0)
            {
                Texture2D oreMaskTex = bindless_textures[descriptor_index(oreLayer.maskTexIndex)];
                depositPresence = oreMaskTex.SampleLevel(sampler_linear_clamp, uv, 0).r;
            }

            [branch]
            if (depositPresence < 0.005f) continue;

            float slopeGate = smoothstep(
                oreLayer.slopeBias - oreLayer.slopeSoftness,
                oreLayer.slopeBias + oreLayer.slopeSoftness,
                oreSlopeW);

            float oreBlend = depositPresence * slopeGate * oreLayer.opacity;

            [branch]
            if (oreBlend < 0.005f) continue;

            float2 oreUV = input.terrainUV
                * float2(terrainWorldSizeX, terrainWorldSizeZ)
                / max(oreLayer.worldTileSize, 0.01f);

            [branch]
            if (oreLayer.albedoDesc >= 0)
            {
                Texture2D oreTex = bindless_textures[descriptor_index(oreLayer.albedoDesc)];
                half3 oreColor = (half3)oreTex.SampleLevel(sampler_linear_wrap, oreUV, oreMip).rgb;
                albedo.rgb = lerp(albedo.rgb, oreColor, (half)oreBlend);
            }

            [branch]
            if (oreLayer.normalDesc >= 0)
            {
                Texture2D oreNrm = bindless_textures[descriptor_index(oreLayer.normalDesc)];
                half2 oreN = (half2)oreNrm.SampleLevel(sampler_linear_wrap, oreUV, oreMip).rg;
                normalSample.rg = lerp(normalSample.rg, oreN, (half)(oreBlend * 0.5f));
            }

            // Surface blend (roughness + AO)
            [branch]
            if (oreLayer.surfaceDesc >= 0)
            {
                Texture2D oreSurf = bindless_textures[descriptor_index(oreLayer.surfaceDesc)];
                half4 oreSurfSamp = (half4)oreSurf.SampleLevel(sampler_linear_wrap, oreUV, oreMip);
                // Layout: R=AO, G=roughness, B=metalness
                surfaceSamp.r = lerp(surfaceSamp.r, oreSurfSamp.g, (half)oreBlend); // roughness
                surfaceSamp.b = lerp(surfaceSamp.b, oreSurfSamp.r, (half)oreBlend); // AO
            }

            // Displacement parallax offset
            [branch]
            if (oreLayer.displacementDesc >= 0 && oreLayer.displacementScale > 0.0f)
            {
                Texture2D oreDisp = bindless_textures[descriptor_index(oreLayer.displacementDesc)];
                float dispH = oreDisp.SampleLevel(sampler_linear_wrap, oreUV, oreMip).r - 0.5f;
                float3 V_local = normalize(GetCamera().position - input.worldPos);
                float2 parallaxOffset = V_local.xz * dispH * oreLayer.displacementScale
                    / max(abs(V_local.y), 0.15f);
                float2 uvPerWorld = float2(1.0f, 1.0f) / max(oreLayer.worldTileSize, 0.01f);
                oreUV += parallaxOffset * uvPerWorld;

                [branch]
                if (oreLayer.albedoDesc >= 0)
                {
                    Texture2D oreTex2 = bindless_textures[descriptor_index(oreLayer.albedoDesc)];
                    half3 oreColorDisp = (half3)oreTex2.SampleLevel(sampler_linear_wrap, oreUV, oreMip).rgb;
                    albedo.rgb = lerp(albedo.rgb, oreColorDisp, (half)(oreBlend * 0.4f));
                }
            }
        }
    }
    // =========================================================================
    // END ORE OVERLAY
    // =========================================================================

    // Decode tangent-space normal from BC5 (RG only)
    float3 tsNormal = normalize(float3(
        float(normalSample.r) * 2.0 - 1.0,
        float(normalSample.g) * 2.0 - 1.0,
        1.0));

    float3 N = normalize(input.normal);

    // Build TBN from UV-space derivatives — correct for any projection/LOD
    float3 dp_dx  = ddx_fine(input.worldPos);
    float3 dp_dy  = ddy_fine(input.worldPos);
    float2 duv_dx = ddx_fine(input.terrainUV);
    float2 duv_dy = ddy_fine(input.terrainUV);
    float  det    = duv_dx.x * duv_dy.y - duv_dx.y * duv_dy.x;
    float  invDet = rcp(abs(det) + 1e-7);
    float3 T = normalize(invDet * ( duv_dy.y * dp_dx - duv_dx.y * dp_dy));
    float3 B = normalize(invDet * (-duv_dy.x * dp_dx + duv_dx.x * dp_dy));
    // Gram-Schmidt orthogonalize against vertex normal
    T = normalize(T - N * dot(T, N));
    B = normalize(B - N * dot(B, N));
    [flatten]
    if (dot(cross(T, B), N) < 0.0) B = -B;

    float3 worldN = normalize(tsNormal.x * T + tsNormal.y * B + tsNormal.z * N);

    Surface surf;
    surf.init();
    surf.P         = input.worldPos;
    surf.N         = worldN;
    surf.V         = normalize(GetCamera().position - input.worldPos);
    surf.albedo    = albedo.rgb;
    surf.roughness = surfaceSamp.r;

    // Wetmap visual effect — darkened, desaturated, shiny wet ground
    surf.albedo    = lerp(surf.albedo, surf.albedo * 0.15f, wetness);
    surf.albedo   *= lerp(1.0, 0.82, wetness);
    surf.N         = normalize(lerp(surf.N, input.normal, wetness * 0.5f));
    surf.roughness = lerp(surf.roughness, 0.02f, wetness);
    surf.albedo    = lerp(surf.albedo, dot(surf.albedo, 0.33) * 0.3f, wetness * 0.6f);
    surf.occlusion = surfaceSamp.b;
    surf.pixel     = uint2(input.pos.xy);
    surf.update();

    Lighting lighting;
    lighting.create(0, 0, GetAmbient(surf.N), 0);

    ShaderEntityIterator dir_iter = directional_lights();
    if (!dir_iter.empty())
    {
        for (uint i = dir_iter.first_item(); i <= dir_iter.last_item(); ++i)
        {
            ShaderEntity light = load_entity(i);
            light_directional(light, surf, lighting);
        }
    }

    half4 color = half4(albedo.rgb, 1.0h);
    ApplyLighting(surf, lighting, color);

    // Water layer: fake reflection + Fresnel gloss on top of lit surface
    if (wetness > 0.001f)
    {
        float3 waterN = normalize(lerp(worldN, input.normal, wetness * 0.6f));
        float3 waterR = reflect(-surf.V, waterN);

        // Schlick Fresnel (IOR ~1.33, F0 = 0.02)
        float cosT = saturate(dot(waterN, surf.V));
        float fresnel = 0.02f + 0.98f * pow(1.0f - cosT, 5.0f);

        half3 envColor = half3(0, 0, 0);
        if (GetScene().globalprobe >= 0)
        {
            TextureCube<half4> envmap = bindless_cubemaps_half4[
                descriptor_index(GetScene().globalprobe)];
            uint2 dim; uint mipcount;
            envmap.GetDimensions(0, dim.x, dim.y, mipcount);
            half wetMip = half(wetness * 2.0 + 0.5);
            envColor = envmap.SampleLevel(sampler_linear_clamp, waterR, wetMip).rgb;
        }
        else
        {
            envColor = half3(0.35h, 0.45h, 0.7h) * half(saturate(waterR.y * 0.5 + 0.5));
        }

        color.rgb += envColor * half(fresnel * wetness * 0.65);
    }

    return float4(color);
}
