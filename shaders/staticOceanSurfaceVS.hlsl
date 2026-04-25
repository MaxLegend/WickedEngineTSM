// staticOceanSurfaceVS.hlsl
// Key invariants:
//   waterDepth = computed from STATIC oceanGridOrigin.y (never from displaced Y)
//               → prevents per-vertex alpha variation → no triangle artifacts
//   Wave displacement scaled by shallowFade → flat mesh in shallow water

#include "globals.hlsli"
#include "ShaderInterop_OceanSurfaceAll.h"
#include "waterSurfaceHF.hlsli"

WaterPSInput main(uint vertexID : SV_VertexID)
{
    WaterPSInput output;

    uint vx = vertexID % oceanGridWidth;
    uint vz = vertexID / oceanGridWidth;

    float2 uv = float2(
        (float)vx / (float)(oceanGridWidth  - 1),
        (float)vz / (float)(oceanGridHeight - 1));

    float3 worldPos;
    worldPos.x = oceanGridOrigin.x + (float)vx * oceanCellSize;
    worldPos.z = oceanGridOrigin.z + (float)vz * oceanCellSize;
    worldPos.y = oceanGridOrigin.y; // static base — wave adds on top later

    // --- Static terrain depth (MUST use oceanGridOrigin.y, NOT displaced worldPos.y) ---
    // Any per-vertex difference in worldPos.y due to waves would interpolate linearly
    // across triangles → alpha changes at triangle edges → hard geometric artifacts.
    float waterDepth = oceanMaxVisibleDepth;
    float2 tUV       = float2(0, 0);
    bool   inTerrain = false;
    [branch]
    if (terrainHeightmapIndex >= 0)
    {
        tUV = float2(
            (worldPos.x - terrainOriginX) * terrainInvSizeX,
            (worldPos.z - terrainOriginZ) * terrainInvSizeZ);
        inTerrain = all(saturate(tUV) == tUV);
        [branch]
        if (inTerrain)
        {
            float enc      = bindless_textures_float[descriptor_index(terrainHeightmapIndex)]
                .SampleLevel(sampler_linear_clamp, tUV, 0);
            float terrainY = terrainYMin + enc * terrainYRange;
            waterDepth     = clamp(oceanGridOrigin.y - terrainY, 0.0, oceanMaxVisibleDepth);
        }
    }

    // Depth-based wave scale: waves absent in <2m → no protruding mesh triangles
    float shallowFade = saturate(waterDepth / 2.0);

    // --- Wave displacement + normal (precomputed in oceanWaveCS) ---
    // Wave texture is now R16G16B16A16_FLOAT: x=height, y=normalX, z=normalZ.
    // Normal is computed via central differences in CS (groupshared memory), saving 4 VS SampleLevels.
    float3 waveNormal = float3(0, 1, 0);
    [branch]
    if (oceanWaveTexIndex >= 0)
    {
        half4 waveData = bindless_textures_half4[descriptor_index(oceanWaveTexIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0);

        // Height already has shallowFade baked in by the CS
        worldPos.y += (float)waveData.x;

        // Reconstruct normalized normal from stored nx/nz; ny = sqrt(1 - nx^2 - nz^2)
        float nx = (float)waveData.y;
        float nz = (float)waveData.z;
        float ny = sqrt(max(0.0, 1.0 - nx * nx - nz * nz));
        waveNormal = float3(nx, ny, nz);
    }

    // Terrain slope → depth gradient for PS edge softening
    float depthGradient = 0.0;
    [branch]
    if (inTerrain)
    {
        const float gStep = 0.005;
        float hC = bindless_textures_float[descriptor_index(terrainHeightmapIndex)]
            .SampleLevel(sampler_linear_clamp, tUV, 0);
        float hXn = bindless_textures_float[descriptor_index(terrainHeightmapIndex)]
            .SampleLevel(sampler_linear_clamp, tUV + float2(gStep, 0), 0);
        float hZn = bindless_textures_float[descriptor_index(terrainHeightmapIndex)]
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
