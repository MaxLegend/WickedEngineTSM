// oceanWaveCS.hlsl
// Shore-directed waves + global breathing.
// KEY FIX: shoreDir computed from raw normalized height differences (no terrainInvSize scaling).

#include "globals.hlsli"
#include "ShaderInterop_OceanSurfaceAll.h"

RWTexture2D<float> outputWaveHeight : register(u0);

// Returns water depth (m) and fills shoreDir = direction toward nearest land (world XZ)
float GetDepthAndShoreDir(float2 worldXZ, out float2 shoreDir)
{
    shoreDir = float2(0, 0);

    if (terrainHeightmapIndex < 0)
        return oceanMaxVisibleDepth;

    float2 tUV = float2(
        (worldXZ.x - terrainOriginX) * terrainInvSizeX,
        (worldXZ.y - terrainOriginZ) * terrainInvSizeZ);

    if (!all(saturate(tUV) == tUV))
        return oceanMaxVisibleDepth;

    // Slightly larger step = more stable gradient on low-detail downsampled heightmap
    const float uvStep = 0.008;

    float h  = bindless_textures_float[descriptor_index(terrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV,                       0);
    float hR = bindless_textures_float[descriptor_index(terrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(uvStep, 0),    0);
    float hU = bindless_textures_float[descriptor_index(terrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(0,    uvStep), 0);

    // Raw height differences in normalized [0,1] space — NO terrainInvSize scaling.
    // We only need direction, not magnitude. Scaling ruins the length check.
    float gx = hR - h;
    float gz = hU - h;
    float gLen = length(float2(gx, gz));
    if (gLen > 0.0001)
        shoreDir = normalize(float2(gx, gz));

    float terrainY = terrainYMin + h * terrainYRange;
    return clamp(oceanGridOrigin.y - terrainY, 0.0, oceanMaxVisibleDepth);
}

[numthreads(16, 16, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    uint texW, texH;
    outputWaveHeight.GetDimensions(texW, texH);
    if (DTid.x >= texW || DTid.y >= texH)
        return;

    float2 uv = float2((float)DTid.x / (float)(texW - 1),
                       (float)DTid.y / (float)(texH - 1));

    float worldX = oceanGridOrigin.x + uv.x * (float)(oceanGridWidth  - 1) * oceanCellSize;
    float worldZ = oceanGridOrigin.z + uv.y * (float)(oceanGridHeight - 1) * oceanCellSize;

    float t = oceanTime * oceanWaveSpeed;

    float2 shoreDir;
    float  depth = GetDepthAndShoreDir(float2(worldX, worldZ), shoreDir);

    // Prevent geometry from protruding on dry/very shallow land
    float shallowFade = saturate(depth / 1.5);

    // =========================================================
    // GLOBAL BREATHING — slow, large-scale, no repeating pattern
    // Increase time coefficients (×3 vs previous) for perceptible motion
    // =========================================================
    float bFreq = oceanWaveFrequency * 0.009;
    float breath = sin(worldX * bFreq        + worldZ * bFreq * 0.71 + t * 0.65) * 0.60
                 + sin(worldX * bFreq * 1.43 - worldZ * bFreq * 0.88 + t * 0.48) * 0.40;
    breath *= oceanWaveAmplitude * 0.35 * shallowFade;

    // =========================================================
    // SHORE WAVES — toward land, die out in deep water
    // Proximity zone: 0 at depth>30m, 1 at depth=0m
    // =========================================================
    float shoreProximity = saturate(1.0 - depth / 30.0);
    shoreProximity = shoreProximity * shoreProximity * shoreProximity; // cubic — waves mainly in <~15m

    float shoreWave = 0.0;
    [branch]
    if (shoreProximity > 0.002 && length(shoreDir) > 0.0001)
    {
        // k controls wavelength: 2*PI / k = wavelength in world meters
        // k=0.11 → wavelength ≈ 57m — clearly visible rolls on a 1000m+ ocean
        float k = oceanWaveFrequency * 0.11;

        // Phase travels toward shore (dot projects worldpos onto shore direction)
        // Speed: 3.2 → ~29 m/s apparent (waveSpeed=0.55 → effective phase speed = 17 m/s)
        float phase = dot(float2(worldX, worldZ), shoreDir) * k - t * 4.2;

        // Primary swell + slight harmonic for natural shape
        shoreWave  = sin(phase) * 0.75
                   + sin(phase * 1.92 + worldX * 0.003 - t * 0.4) * 0.20
                   + sin(phase * 0.48 - t * 0.25) * 0.30; // long-period backing swell

        shoreWave *= oceanWaveAmplitude * shoreProximity * shallowFade;
    }

    outputWaveHeight[DTid.xy] = breath + shoreWave;
}
