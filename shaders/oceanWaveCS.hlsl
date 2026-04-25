// oceanWaveCS.hlsl
// Longer wavelength shore waves (visible from bird's eye) + ocean swell.
// shallowFade used only to prevent mesh triangle artifacts — NOT to kill wave amplitude.
// Outputs float4: x=wave height (shallowFade applied), y=normal.x, z=normal.z, w=unused.
// Normal precomputed via groupshared central differences so VS needs only 1 sample.

#include "globals.hlsli"
#include "ShaderInterop_OceanSurfaceAll.h"

RWTexture2D<float4> outputWaveData : register(u0);

// 16x16 thread group + 1-texel border on each side for central differences.
groupshared float gs_heights[18][18];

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

    const float uvStep = 0.008;
    float h  = bindless_textures_float[descriptor_index(terrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV,                       0);
    float hR = bindless_textures_float[descriptor_index(terrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(uvStep, 0),    0);
    float hU = bindless_textures_float[descriptor_index(terrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(0,    uvStep), 0);

    float gx = hR - h;
    float gz = hU - h;
    float gLen = length(float2(gx, gz));
    if (gLen > 0.0001)
        shoreDir = normalize(float2(gx, gz));

    float terrainY = terrainYMin + h * terrainYRange;
    return clamp(oceanGridOrigin.y - terrainY, 0.0, oceanMaxVisibleDepth);
}

// Pure procedural wave height — no terrain reads. Pass depth/shoreDir from GetDepthAndShoreDir.
float ComputeWaveHeight(float worldX, float worldZ, float t, float depth, float2 shoreDir)
{
    float shallowFade = saturate(depth / 0.6);

    float bFreq = oceanWaveFrequency * 0.007;
    float breath = sin(worldX * bFreq        + worldZ * bFreq * 0.71 + t * 0.60) * 0.55
                 + sin(worldX * bFreq * 1.43 - worldZ * bFreq * 0.88 + t * 0.45) * 0.45;
    breath *= oceanWaveAmplitude * 0.40 * shallowFade;

    float swellK = oceanWaveFrequency * 0.028;
    float swell  = sin(worldX * swellK * 0.90 + worldZ * swellK * 0.44 - t * 1.1) * 0.65
                 + sin(worldX * swellK * 0.50 - worldZ * swellK * 0.87 - t * 0.80) * 0.35;
    swell *= oceanWaveAmplitude * 0.70 * shallowFade;

    float shoreProximity = saturate(1.0 - depth / 60.0);
    shoreProximity = shoreProximity * shoreProximity;

    float shoreWave = 0.0;
    [branch]
    if (shoreProximity > 0.002 && length(shoreDir) > 0.0001)
    {
        float k     = oceanWaveFrequency * 0.055;
        float phase = dot(float2(worldX, worldZ), shoreDir) * k - t * 2.8;

        shoreWave  = sin(phase)             * 0.80
                   + sin(phase * 1.87 - t * 0.50) * 0.25
                   + sin(phase * 0.45 - t * 0.20) * 0.35;

        float crestBoost = saturate(depth / 4.0) * saturate(1.0 - depth / 25.0);
        crestBoost = crestBoost * crestBoost;

        shoreWave *= oceanWaveAmplitude * (shoreProximity * 1.8 + crestBoost * 2.2) * shallowFade;
    }

    return breath + swell + shoreWave;
}

[numthreads(16, 16, 1)]
void main(uint3 DTid : SV_DispatchThreadID, uint3 GTid : SV_GroupThreadID)
{
    uint texW, texH;
    outputWaveData.GetDimensions(texW, texH);

    float2 uv = float2((float)DTid.x / (float)(texW - 1),
                       (float)DTid.y / (float)(texH - 1));

    float worldX = oceanGridOrigin.x + uv.x * (float)(oceanGridWidth  - 1) * oceanCellSize;
    float worldZ = oceanGridOrigin.z + uv.y * (float)(oceanGridHeight - 1) * oceanCellSize;

    float t = oceanTime * oceanWaveSpeed;

    // Compute depth and shore direction for this texel
    float2 shoreDir;
    float  depth = GetDepthAndShoreDir(float2(worldX, worldZ), shoreDir);

    // Compute height for center position and store in groupshared memory
    float height = ComputeWaveHeight(worldX, worldZ, t, depth, shoreDir);
    gs_heights[GTid.y + 1][GTid.x + 1] = height;

    // Border threads compute their neighboring texel heights.
    // Each border thread does one extra terrain read + wave computation.
    // worldStep = one texel in world space (texW == oceanGridWidth, so step = oceanCellSize).
    float wStep = oceanCellSize;

    if (GTid.x == 0)
    {
        float2 sd; float d = GetDepthAndShoreDir(float2(worldX - wStep, worldZ), sd);
        gs_heights[GTid.y + 1][0] = ComputeWaveHeight(worldX - wStep, worldZ, t, d, sd);
    }
    if (GTid.x == 15)
    {
        float2 sd; float d = GetDepthAndShoreDir(float2(worldX + wStep, worldZ), sd);
        gs_heights[GTid.y + 1][17] = ComputeWaveHeight(worldX + wStep, worldZ, t, d, sd);
    }
    if (GTid.y == 0)
    {
        float2 sd; float d = GetDepthAndShoreDir(float2(worldX, worldZ - wStep), sd);
        gs_heights[0][GTid.x + 1] = ComputeWaveHeight(worldX, worldZ - wStep, t, d, sd);
    }
    if (GTid.y == 15)
    {
        float2 sd; float d = GetDepthAndShoreDir(float2(worldX, worldZ + wStep), sd);
        gs_heights[17][GTid.x + 1] = ComputeWaveHeight(worldX, worldZ + wStep, t, d, sd);
    }

    GroupMemoryBarrierWithGroupSync();

    if (DTid.x >= texW || DTid.y >= texH)
        return;

    // Central differences for wave normal.
    // Each neighboring height was computed with its own depth (exact shallowFade) via groupshared.
    float hL = gs_heights[GTid.y + 1][GTid.x    ];
    float hR = gs_heights[GTid.y + 1][GTid.x + 2];
    float hD = gs_heights[GTid.y    ][GTid.x + 1];
    float hU = gs_heights[GTid.y + 2][GTid.x + 1];

    // texelWorldSize = oceanCellSize when texW == oceanGridWidth (both 256 after optimization)
    float tWX = (float)(oceanGridWidth  - 1) * oceanCellSize / (float)(texW - 1);
    float tWZ = (float)(oceanGridHeight - 1) * oceanCellSize / (float)(texH - 1);

    float3 tX = normalize(float3(tWX * 2.0, hR - hL, 0));
    float3 tZ = normalize(float3(0, hU - hD, tWZ * 2.0));
    float3 normal = normalize(cross(tZ, tX));

    // Store: x=height (shallowFade baked in), y=normal.x, z=normal.z, w=0
    outputWaveData[DTid.xy] = float4(height, normal.x, normal.z, 0);
}
