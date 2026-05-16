// oceanCDLOD_VS.hlsl
// CDLOD vertex shader for ocean surface.
// Reuses the same flat grid + instanced node system as terrain CDLOD,
// but Y = oceanLevelY + wave displacement (no heightmap sampling).

#include "globals.hlsli"
#include "ShaderInterop_CDLODOcean.h"
#include "waterSurfaceHF.hlsli"
#include "oceanCDLOD_Common.hlsli"

// Explicit bindings
StructuredBuffer<CDLODNodeData> g_nodeBuffer : register(t0);

// CDLOD morph: snap odd-index grid vertices toward even neighbours
float2 MorphVertex(float2 gridUV, float2 worldXZ, float nodeSize, float morphK)
{
    float2 gridDim  = float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 fracPart = frac(gridUV * gridDim * 0.5) * 2.0 / gridDim;
    return worldXZ - fracPart * nodeSize * morphK;
}

// Get LOD range for a given level from packed float4s
float GetLodRange(uint lod)
{
    float4 r0 = oceanLodRanges0, r1 = oceanLodRanges1;
    if (lod == 0) return r0.x;
    if (lod == 1) return r0.y;
    if (lod == 2) return r0.z;
    if (lod == 3) return r0.w;
    if (lod == 4) return r1.x;
    if (lod == 5) return r1.y;
    if (lod == 6) return r1.z;
    return r1.w;
}

OceanPixelInput main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
    OceanPixelInput output = (OceanPixelInput)0;

    CDLODNodeData node = g_nodeBuffer[instanceID];

    uint col = vertexID % (CDLOD_GRID_DIM + 1);
    uint row = vertexID / (CDLOD_GRID_DIM + 1);

    float2 gridUV = float2(col, row) / float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);

    // World XZ before morph
    float2 worldXZ = node.worldOffset + gridUV * node.nodeSize;

    // Compute morph factor from 3D distance (Y = oceanLevelY for flat ocean)
    float3 camPos = GetCamera().position;
    float  dist   = distance(camPos, float3(worldXZ.x, oceanLevelY, worldXZ.y));
    float  morphK = smoothstep(0.0, 1.0,
                    saturate((dist - node.morphStart) /
                    max(node.morphEnd - node.morphStart, 0.001)));

    // Apply morph to XZ
    float2 morphedXZ = MorphVertex(gridUV, worldXZ, node.nodeSize, morphK);

    // Clamp to ocean coverage bounds
    float2 oceanMax = oceanWorldMin + float2(oceanWorldSizeX, oceanWorldSizeZ);
    if (any(morphedXZ < oceanWorldMin) || any(morphedXZ > oceanMax))
    {
        output.pos = float4(0.0, 0.0, -1.0, 1.0); // clipped (reversed-Z)
        return output;
    }

    // --- UV for wave texture: map world XZ to [0,1] across ocean coverage ---
    float2 uv = saturate((morphedXZ - oceanWorldMin) / float2(oceanWorldSizeX, oceanWorldSizeZ));

    // --- Static terrain depth (use oceanLevelY, NOT displaced Y) ---
    float waterDepth = oceanMaxVisibleDepth;
    float2 tUV = float2(0, 0);
    bool   inTerrain = false;
    [branch]
    if (oceanTerrainHeightmapIndex >= 0)
    {
        tUV = float2(
            (morphedXZ.x - terrainOriginX) * terrainInvSizeX,
            (morphedXZ.y - terrainOriginZ) * terrainInvSizeZ);
        inTerrain = all(saturate(tUV) == tUV);
        [branch]
        if (inTerrain)
        {
            float enc      = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)]
                .SampleLevel(sampler_linear_clamp, tUV, 0);
            float terrainY = terrainYMin + enc * terrainYRange;
            waterDepth     = clamp(oceanLevelY - terrainY, 0.0, oceanMaxVisibleDepth);
        }
    }

    // Depth-based wave scale: waves absent in <2m
    float shallowFade = saturate(waterDepth / 2.0);

    // --- Wave displacement + normal (precomputed in oceanWaveCS) ---
    float3 waveNormal = float3(0, 1, 0);
    float  waveHeight = 0.0;
    [branch]
    if (oceanWaveTexIndex >= 0)
    {
        half4 waveData = bindless_textures_half4[descriptor_index(oceanWaveTexIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0);

        waveHeight = (float)waveData.x; // shallowFade already baked in by CS

        float nx = (float)waveData.y;
        float nz = (float)waveData.z;
        float ny = sqrt(max(0.0, 1.0 - nx * nx - nz * nz));
        waveNormal = float3(nx, ny, nz);
    }

    float3 worldPos = float3(morphedXZ.x, oceanLevelY + waveHeight, morphedXZ.y);

    // Terrain slope -> depth gradient for PS edge softening
    float depthGradient = 0.0;
    [branch]
    if (inTerrain)
    {
        const float gStep = 0.005;
        float hC = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)]
            .SampleLevel(sampler_linear_clamp, tUV, 0);
        float hXn = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)]
            .SampleLevel(sampler_linear_clamp, tUV + float2(gStep, 0), 0);
        float hZn = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)]
            .SampleLevel(sampler_linear_clamp, tUV + float2(0, gStep), 0);
        float dX = abs(hXn - hC) * terrainYRange;
        float dZ = abs(hZn - hC) * terrainYRange;
        depthGradient = saturate(max(dX, dZ) * 1.5);
    }

    output.pos           = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    output.worldPos      = worldPos;
    output.uv            = uv;
    output.flowUV        = uv * 4.0;
    output.waterDepth    = waterDepth;
    output.normal        = waveNormal;
    output.depthGradient = depthGradient;

    return output;
}