#include "globals.hlsli"
#include "BlockCompress.hlsli"
#include "ColorSpaceUtility.hlsli"

#define BLENDMAP_BASE_LAYERS 4         // base, slope, low, high
#define BLENDMAP_VARIANT_LAYERS 4      // варианты
#define BLENDMAP_BIOME_LAYERS 4        // биомы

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
		const float2 uv2 = float2(uv.x, 1 - uv.y);
		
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
					float2 diff = dim * push.resolution_rcp;
					float lod = log2(max(diff.x, diff.y));
					float2 overscale = lod < 0 ? diff : 1;
					half4 baseColorMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod);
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
					float2 diff = dim * push.resolution_rcp;
					float lod = log2(max(diff.x, diff.y));
					float2 overscale = lod < 0 ? diff : 1;
					normalMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod).rg;
				}
				total_color.rg += weight * normalMap;
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
				float4 surface = float4(1, material.GetRoughness(), material.GetMetalness(), material.GetReflectance());
				[branch]
				if (material.textures[SURFACEMAP].IsValid())
				{
					Texture2D tex = bindless_textures[descriptor_index(material.textures[SURFACEMAP].texture_descriptor)];
					float2 dim = 0;
					tex.GetDimensions(dim.x, dim.y);
					float2 diff = dim * push.resolution_rcp;
					float lod = log2(max(diff.x, diff.y));
					float2 overscale = lod < 0 ? diff : 1;
					half4 surfaceMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod);
					surface *= surfaceMap;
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
					float2 diff = dim * push.resolution_rcp;
					float lod = log2(max(diff.x, diff.y));
					float2 overscale = lod < 0 ? diff : 1;
					half4 emissiveMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod);
					emissiveColor.rgb = emissiveMap.rgb * emissiveMap.a;
					emissiveColor.a = emissiveMap.a;
				}
				total_color += weight * emissiveColor;
#endif // UPDATE_EMISSIVEMAP
			} // surface_idx
		} // biome_idx

		// ===== СПЛАЙН-МАТЕРИАЛЫ (слои 12+) =====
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
				float2 diff = dim * push.resolution_rcp;
				float lod = log2(max(diff.x, diff.y));
				float2 overscale = lod < 0 ? diff : 1;
				half4 baseColorMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod);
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
				float2 diff = dim * push.resolution_rcp;
				float lod = log2(max(diff.x, diff.y));
				float2 overscale = lod < 0 ? diff : 1;
				normalMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod).rg;
			}
			total_color.rg += weight * normalMap;
#endif // UPDATE_NORMALMAP

#ifdef UPDATE_SURFACEMAP
			float4 surface = float4(1, material.GetRoughness(), material.GetMetalness(), material.GetReflectance());
			[branch]
			if (material.textures[SURFACEMAP].IsValid())
			{
				Texture2D tex = bindless_textures[descriptor_index(material.textures[SURFACEMAP].texture_descriptor)];
				float2 dim = 0;
				tex.GetDimensions(dim.x, dim.y);
				float2 diff = dim * push.resolution_rcp;
				float lod = log2(max(diff.x, diff.y));
				float2 overscale = lod < 0 ? diff : 1;
				half4 surfaceMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod);
				surface *= surfaceMap;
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
				float2 diff = dim * push.resolution_rcp;
				float lod = log2(max(diff.x, diff.y));
				float2 overscale = lod < 0 ? diff : 1;
				half4 emissiveMap = tex.SampleLevel(sampler_linear_wrap, uv2 / overscale, lod);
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
