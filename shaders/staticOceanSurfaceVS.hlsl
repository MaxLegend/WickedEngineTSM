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

    // --- Wave displacement ---
    float3 waveNormal = float3(0, 1, 0);
    [branch]
    if (oceanWaveTexIndex >= 0)
    {
        float texelUV = 1.0 / (float)(waveTextureSize - 1);
        float texelWX = (float)(oceanGridWidth  - 1) * oceanCellSize * texelUV;
        float texelWZ = (float)(oceanGridHeight - 1) * oceanCellSize * texelUV;

        float waveH = bindless_textures_float[descriptor_index(oceanWaveTexIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0) * shallowFade;
        worldPos.y += waveH;

        // Normal via central differences (also scaled by shallowFade for flat normal in shallow)
        float hL = bindless_textures_float[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, uv + float2(-texelUV, 0), 0) * shallowFade;
        float hR = bindless_textures_float[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, uv + float2( texelUV, 0), 0) * shallowFade;
        float hD = bindless_textures_float[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, uv + float2(0, -texelUV), 0) * shallowFade;
        float hU = bindless_textures_float[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, uv + float2(0,  texelUV), 0) * shallowFade;

        float3 tX = normalize(float3(texelWX * 2.0, hR - hL, 0));
        float3 tZ = normalize(float3(0, hU - hD, texelWZ * 2.0));
        waveNormal = normalize(cross(tZ, tX));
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
