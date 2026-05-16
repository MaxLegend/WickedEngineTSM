// ============================================================================
// TERRAIN DECAL MASK GENERATION — Compute Shader
// Pipeline stage: CS (Compute)
// Generates FBM noise masks into RWTexture2DArray<float4>, one slice per layer.
// Only .x channel is used per slice; format = R16G16B16A16_FLOAT for bindless compat.
// Dispatched once on init or when config changes (NOT per-frame).
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_TerrainDecal.h"

// --- Hash-based value noise (GPU-friendly, no LUT) ---

float hash2D(float2 p, float seed)
{
	float3 p3 = frac(float3(p.xyx) * float3(0.1031f, 0.1030f, 0.0973f) + seed);
	p3 += dot(p3, p3.yzx + 33.33f);
	return frac((p3.x + p3.y) * p3.z);
}

float valueNoise(float2 p, float seed)
{
	float2 i = floor(p);
	float2 f = frac(p);
	// Quintic smoothstep for C2 continuity (less blocky than cubic)
	f = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);

	float a = hash2D(i, seed);
	float b = hash2D(i + float2(1.0f, 0.0f), seed);
	float c = hash2D(i + float2(0.0f, 1.0f), seed);
	float d = hash2D(i + float2(1.0f, 1.0f), seed);

	return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

// Fractal Brownian Motion — organic look via layered noise
float fbm(float2 p, float seed, uint octaves)
{
	float value = 0.0f;
	float amplitude = 0.5f;
	float frequency = 1.0f;

	for (uint i = 0; i < octaves; i++)
	{
		value += amplitude * valueNoise(p * frequency, seed + float(i) * 17.31f);
		frequency *= 2.0f;
		amplitude *= 0.5f;
	}
	return value;
}

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (DTid.x >= maskResolution.x || DTid.y >= maskResolution.y)
		return;

	// bindless_rwtextures2DArray = RWTexture2DArray<float4>
	RWTexture2DArray<float4> maskArray = bindless_rwtextures2DArray[descriptor_index(maskArrayRW)];

	// Reconstruct world XZ from UV
	float2 uv = (DTid.xy + 0.5f) / float2(maskResolution);
	float2 worldXZ = terrainOrigin + uv * terrainWorldSize;

	float globalSeed = float(noiseSeed) * 0.0073f;

	for (uint layer = 0; layer < maskLayerCount; layer++)
	{
		TerrainDecalMaskLayerGPU lp = layers[layer];

		// World-space noise sampling (frequency controls feature scale)
		float2 noiseCoord = worldXZ * lp.frequency;
		float noiseVal = fbm(noiseCoord, globalSeed + lp.seedOffset, noiseOctaves);

		// Threshold with soft edge via smoothstep
		float mask = smoothstep(
			lp.threshold - lp.edgeSoftness,
			lp.threshold + lp.edgeSoftness,
			noiseVal
		);

		// Write mask to .x; GBA unused (format = R16G16B16A16_FLOAT)
		maskArray[uint3(DTid.xy, layer)] = float4(mask, 0.0f, 0.0f, 0.0f);
	}
}
