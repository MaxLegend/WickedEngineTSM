// ============================================================================
// WATER SURFACE VERTEX SHADER
// Generates water surface geometry and samples water height from GPU buffer
// ============================================================================

#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"

// Water height texture (contains surface height = terrain + water)
Texture2D<float> texture_waterHeight : register(t0);
Texture2D<float2> texture_waterFlow : register(t1);

// Main vertex shader entry point
WaterPSInput main(uint vertexID : SV_VertexID)
{
    WaterPSInput output;

    // Calculate grid coordinates from vertex ID
    uint gridX = vertexID % water.gridWidth;
    uint gridZ = vertexID / water.gridWidth;

    // Calculate UV coordinates [0, 1]
    float2 uv = float2(
        (float)gridX / (float)(water.gridWidth - 1),
        (float)gridZ / (float)(water.gridHeight - 1)
    );

    // Calculate world position on the XZ plane
    float3 worldPos;
    worldPos.x = water.gridOrigin.x + gridX * water.cellSize;
    worldPos.z = water.gridOrigin.z + gridZ * water.cellSize;

    // ========================================================================
    // SAMPLE SURFACE HEIGHT AND WATER DEPTH
    // Height texture contains terrain + water (always valid for linear sampling)
    // Flow texture contains water depth in .x channel
    // ========================================================================

    float surfaceHeight = 0.0;
    float waterDepth = 0.0;

    [branch]
    if (water.waterHeightTextureIndex >= 0 && water.waterFlowTextureIndex >= 0)
    {
        // Sample surface height with LINEAR filtering for smooth interpolation
        surfaceHeight = bindless_textures_float[descriptor_index(water.waterHeightTextureIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0);

        // Sample water depth from flow texture (also with linear for smooth edges)
        float2 flowData = bindless_textures_float2[descriptor_index(water.waterFlowTextureIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0);
        waterDepth = flowData.x; // .x contains water depth
    }
    else
    {
        // Fallback: use bound textures
        surfaceHeight = texture_waterHeight.SampleLevel(sampler_linear_clamp, uv, 0);
        float2 flowData = texture_waterFlow.SampleLevel(sampler_linear_clamp, uv, 0);
        waterDepth = flowData.x;
    }

    // Set Y position from surface height
    worldPos.y = surfaceHeight;

    // ========================================================================
    // STRICT WATER DEPTH CHECK
    // If depth is effectively zero (after linear interpolation), NO WATER
    // ========================================================================

    // Very strict threshold - only render where there's meaningful water
    const float ABSOLUTE_MIN_DEPTH = 0.001; // 1mm minimum
    bool hasWater = (waterDepth >= ABSOLUTE_MIN_DEPTH);

    // ========================================================================
    // SMOOTH EDGE BLENDING - Only for cells that DO have water
    // ========================================================================

    float edgeBlendFactor = 1.0;

    [branch]
    if (hasWater)
    {
        // Smooth transition from 0.001m to 0.2m
        edgeBlendFactor = saturate((waterDepth - ABSOLUTE_MIN_DEPTH) / 0.2);
        edgeBlendFactor = smoothstep(0.0, 1.0, edgeBlendFactor);

        // Additional edge detection for better quality
        [branch]
        if (water.waterFlowTextureIndex >= 0)
        {
            float2 texelSize = float2(
                1.0 / (float)water.gridWidth,
                1.0 / (float)water.gridHeight
            );

            // Sample neighbors to detect sharp transitions
            float neighborDepthSum = waterDepth;
            int neighborCount = 1;

            float2 offsets[4] = {
                float2(texelSize.x, 0),
                float2(-texelSize.x, 0),
                float2(0, texelSize.y),
                float2(0, -texelSize.y)
            };

            [unroll]
            for (int i = 0; i < 4; i++)
            {
                float2 neighborUV = uv + offsets[i];
                if (neighborUV.x >= 0.0 && neighborUV.x <= 1.0 &&
                    neighborUV.y >= 0.0 && neighborUV.y <= 1.0)
                {
                    float2 neighborFlow = bindless_textures_float2[descriptor_index(water.waterFlowTextureIndex)]
                        .SampleLevel(sampler_linear_clamp, neighborUV, 0);
                    float neighborDepth = neighborFlow.x;

                    if (neighborDepth >= ABSOLUTE_MIN_DEPTH)
                    {
                        neighborDepthSum += neighborDepth;
                        neighborCount++;
                    }
                }
            }

            float avgNeighborDepth = neighborDepthSum / (float)neighborCount;

            // If we're significantly shallower than neighbors, we're at an edge
            if (waterDepth < avgNeighborDepth * 0.5)
            {
                edgeBlendFactor *= 0.5; // Reduce opacity at edges
            }
        }
    }

    // ========================================================================
    // WAVE DISPLACEMENT - Only where there's water
    // ========================================================================

    float3 waveDisplacement = float3(0, 0, 0);

    [branch]
    if (hasWater && water.waveAmplitude > 0.001 && edgeBlendFactor > 0.1)
    {
        waveDisplacement = calculateWaveDisplacement(
            worldPos.xz,
            water.time * water.waveSpeed,
            water.waveAmplitude,
            water.waveFrequency
        );

        // Scale wave amplitude based on water depth and edge distance
        float depthFactor = saturate(waterDepth / 2.0);
        waveDisplacement *= depthFactor * edgeBlendFactor;
    }

    // Apply wave displacement
    worldPos.y += waveDisplacement.y;
    worldPos.x += waveDisplacement.x * 0.1;
    worldPos.z += waveDisplacement.z * 0.1;

    // Calculate surface normal
    float3 normal = float3(0, 1, 0);

    [branch]
    if (hasWater && water.waveAmplitude > 0.001 && edgeBlendFactor > 0.1)
    {
        normal = calculateWaveNormal(
            worldPos.xz,
            water.time * water.waveSpeed,
            water.waveAmplitude,
            water.waveFrequency
        );
    }

    // ========================================================================
    // OUTPUT - Pass modified depth with blend factor to pixel shader
    // If no water, output negative depth to signal discard in PS
    // ========================================================================

    if (!hasWater)
    {
        // NO WATER - signal to pixel shader to discard
        output.waterDepth = -1.0;
    }
    else
    {
        // Water present - pass depth with blend factor
        output.waterDepth = waterDepth * edgeBlendFactor;
    }

    // Transform to clip space
    output.pos = mul(GetCamera().view_projection, float4(worldPos, 1.0));

    // Pass data to pixel shader
    output.worldPos = worldPos;
    output.uv = uv;
    output.flowUV = uv * 4.0;
    output.normal = normal;

    return output;
}
