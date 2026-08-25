// oceanCDLOD_WaveCS.hlsl
// Wave compute shader for CDLOD ocean — uses CDLODOceanCB instead of OceanSurfaceAllParams.
// Pipeline stage: Compute. Output: x = wave VERTEX DISPLACEMENT in metres (shallow-water fade
// already baked in); .yzw are zero.
//
// PERF (this shader used to be ~4x this cost for nothing):
//   It also wrote a surface NORMAL into .yz, computed with a groupshared 18x18 tile, a
//   GroupMemoryBarrierWithGroupSync and four border-thread branches — each border thread paying a
//   second GetDepthAndShoreDir (3 heightmap fetches) plus a second full ComputeWaveHeight, i.e.
//   ~25 % of every group doing double work. Nothing ever read that normal: oceanCDLOD_VS samples
//   `.x` only, and the PS shades with its own procedural Seascape normal (waterWavesHF.hlsli).
//   The whole normal path is deleted here, and OCEAN_WAVE_TEX_SIZE dropped 1024 -> 512 on the C++
//   side (the shortest wave in ComputeWaveHeight is the shore train at k = 0.055 -> a ~114 m
//   period, still ~14 texels across at 512 over a 4 km map). Each thread now does exactly one
//   GetDepthAndShoreDir and one ComputeWaveHeight, and there are 4x fewer of them.

#include "globals.hlsli"
#include "ShaderInterop_CDLODOcean.h"

RWTexture2D<float4> outputWaveData : register(u0);

float GetDepthAndShoreDir(float2 worldXZ, out float2 shoreDir)
{
    shoreDir = float2(0, 0);
    if (oceanTerrainHeightmapIndex < 0)
        return oceanMaxVisibleDepth;

    float2 tUV = float2(
        (worldXZ.x - terrainOriginX) * terrainInvSizeX,
        (worldXZ.y - terrainOriginZ) * terrainInvSizeZ);

    if (!all(saturate(tUV) == tUV))
        return oceanMaxVisibleDepth;

    const float uvStep = 0.008;
    float h  = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV,                       0);
    float hR = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(uvStep, 0),    0);
    float hU = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(0,    uvStep), 0);

    float gx = hR - h;
    float gz = hU - h;
    float gLen = length(float2(gx, gz));
    if (gLen > 0.0001)
        shoreDir = normalize(float2(gx, gz));

    float terrainY = terrainYMin + h * terrainYRange;
    return clamp(oceanLevelY - terrainY, 0.0, oceanMaxVisibleDepth);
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

    float shoreProximity = saturate(1.0 - depth / 25.0);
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

        shoreWave *= oceanWaveAmplitude * shoreProximity * 0.4 * shallowFade;
    }

    return breath + swell + shoreWave;
}

[numthreads(16, 16, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    uint texW, texH;
    outputWaveData.GetDimensions(texW, texH);

    // Bounds check FIRST now. It used to sit after the group barrier (it had to: every thread of
    // the group has to reach GroupMemoryBarrierWithGroupSync or the result is undefined), which
    // meant out-of-range threads still ran the full wave evaluation. With the barrier gone they
    // can leave immediately.
    if (DTid.x >= texW || DTid.y >= texH)
        return;

    float2 uv = float2((float)DTid.x / (float)(texW - 1),
                       (float)DTid.y / (float)(texH - 1));

    // Map UV [0,1] to world XZ using CDLOD ocean coverage bounds
    float worldX = oceanWorldMin.x + uv.x * oceanWorldSizeX;
    float worldZ = oceanWorldMin.y + uv.y * oceanWorldSizeZ;

    float t = oceanTime * oceanWaveSpeed;

    float2 shoreDir;
    float  depth  = GetDepthAndShoreDir(float2(worldX, worldZ), shoreDir);
    float  height = ComputeWaveHeight(worldX, worldZ, t, depth, shoreDir);

    // Store: x = displacement (shallowFade baked in). yzw unused — see the header note.
    outputWaveData[DTid.xy] = float4(height, 0, 0, 0);
}
