#ifndef SOCREP_TERRAIN_GRASS_HF
#define SOCREP_TERRAIN_GRASS_HF

// Shared by the terrain pixel shader and virtual-texture bake compute shader.
// BC3 shares RGB indices. Giving coverage less range reduces its influence on AO
// and roughness in mixed blocks. The upper endpoint is representable in RGB565.
static const float kTerrainGrassCoverageScale = 8.0 / 31.0;

float3 TerrainGrassAlbedo(float3 color, ShaderMaterial material)
{
	// Expand the source midtones gently: a steep curve magnifies the repeating texture.
	if (material.userdata.x != MATERIAL_USERDATA_TERRAIN_GRASS || material.userdata.y == 0)
		return color;

	const float luma = dot(color, float3(0.2126, 0.7152, 0.0722));
	const float tone = ApplySRGBCurve(luma.xxx).r * 255.0;
	const float midtone = (tone - 84.5) / 9.5;
	const float graded = tone + 8.125 * midtone * rsqrt(1.0 + midtone * midtone);
	const float gradedLuma = RemoveSRGBCurve(saturate(graded / 255.0).xxx).r;
	return color * (gradedLuma / max(luma, 1e-5));
}

#endif
