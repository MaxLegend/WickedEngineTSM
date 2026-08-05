#include "globals.hlsli"
#include "BlockCompress.hlsli"
#include "ColorSpaceUtility.hlsli"
#include "ShaderInterop_CDLODTerrain.h"
#include "terrainFBM.hlsli"   // anti-tiling C: kTerrainDualFreqRatio + TerrainDualFreqMix (shared with the PS)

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
		// Базовые слои (0-3)
		float weight_base = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 0), 0).r;
		float weight_slope = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 1), 0).r;
		float weight_low = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 2), 0).r;
		float weight_high = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 3), 0).r;

		// Слои вариантов (4-7)
		float weight_base_var = 0;
		float weight_slope_var = 0;
		float weight_low_var = 0;
		float weight_high_var = 0;

		if (push.blendmap_layers >= 8)
		{
			weight_base_var = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 4), 0).r;
			weight_slope_var = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 5), 0).r;
			weight_low_var = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 6), 0).r;
			weight_high_var = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 7), 0).r;
		}

		// Биомные слои (8-11)
		float weight_equatorial = 0;
		float weight_tropical = 0;
		float weight_temperate = 0;
		float weight_polar = 0;

		if (push.blendmap_layers >= 12)
		{
			weight_equatorial = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 8), 0).r;
			weight_tropical = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 9), 0).r;
			weight_temperate = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 10), 0).r;
			weight_polar = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 11), 0).r;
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
			float w_gravel = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 12), 0).r;
			float w_dirt   = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 13), 0).r;
			float w_sand   = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 14), 0).r;
			special_weight_sum = saturate(w_gravel + w_dirt + w_sand);
		}
		const float grid_scale = 1.0f - special_weight_sum;

		// ===== СМЕШИВАНИЕ: 4 биома × 8 типов поверхности = 32 комбинации =====
		for (uint biome_idx = 0; biome_idx < 4; ++biome_idx)
		{
			float biome_weight = biome_weights[biome_idx];
			if (biome_weight < 0.001f)
				continue;


			for (uint surface_idx = 0; surface_idx < 8; ++surface_idx)
			{
				float surface_weight = surface_weights[surface_idx];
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

		// Scale the 32-material grid contribution down so the special layers below (which
		// use their own absolute weight, not renormalized against the grid) properly REPLACE
		// rather than ADD to the grid color — grid_scale + special_weight_sum == 1.
		total_color *= grid_scale;

		// ===== СПЛАЙН-МАТЕРИАЛЫ / СПЕЦ-МАТЕРИАЛЫ (слои 12+, здесь ровно 12-14) =====
		for (int spline_index = 12; spline_index < push.blendmap_layers; ++spline_index)
		{
			float weight = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, spline_index), 0).r;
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
