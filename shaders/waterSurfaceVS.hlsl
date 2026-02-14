#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"

Texture2D<float> texture_waterHeight : register(t0);
Texture2D<float2> texture_waterFlow : register(t1);

WaterPSInput main(uint vertexID : SV_VertexID)
{
    WaterPSInput output;

    uint gridX = vertexID % gridWidth;
    uint gridZ = vertexID / gridWidth;

    float2 uv = float2(
        (float)gridX / (float)(gridWidth - 1),
        (float)gridZ / (float)(gridHeight - 1)
    );

    float3 worldPos;
    worldPos.x = gridOrigin.x + gridX * cellSize;
    worldPos.z = gridOrigin.z + gridZ * cellSize;

    float surfaceHeight = 0.0;
    float waterDepthVal = 0.0;
    float depthGradient = 0.0;

[branch]
    if (waterHeightTextureIndex >= 0 && waterFlowTextureIndex >= 0)
    {
        // Gather neighbors for analysis
        float4 heights = bindless_textures_float[descriptor_index(waterHeightTextureIndex)].Gather(sampler_linear_clamp, uv);
        float4 depths = bindless_textures_float2[descriptor_index(waterFlowTextureIndex)].GatherRed(sampler_linear_clamp, uv);

        // Point sampling for current cell (no interpolation initially)
        float2 texelSize = float2(1.0 / (gridWidth - 1), 1.0 / (gridHeight - 1));
        float centerHeight = bindless_textures_float[descriptor_index(waterHeightTextureIndex)].SampleLevel(sampler_point_clamp, uv, 0);
        float centerDepth = bindless_textures_float2[descriptor_index(waterFlowTextureIndex)].SampleLevel(sampler_point_clamp, uv, 0).x;
        
        waterDepthVal = centerDepth;
        surfaceHeight = centerHeight;

        // AGGRESSIVE DRY-CELL EXCLUSION
        if(waterDepthVal > 0.001f) 
        {
            float totalWeight = 0.0;
            float weightedHeight = 0.0;
            int wetNeighbors = 0;
            
            for(int i = 0; i < 4; i++) 
            {
                float neighborDepth = depths[i];
                float neighborHeight = heights[i];
                
                // Only include wet neighbors OR dry neighbors that are LOWER
                if(neighborDepth >= 0.001f) 
                {
                    // Neighbor has water - full weight
                    weightedHeight += neighborHeight;
                    totalWeight += 1.0;
                    wetNeighbors++;
                }
                else 
                {
                    // Dry neighbor - only include if LOWER than current
                    if(neighborHeight <= centerHeight + 0.05f) 
                    {
                        weightedHeight += neighborHeight;
                        totalWeight += 1.0;
                    }
                    // If higher - completely ignore (zero weight)
                }
            }
            
            // Apply corrected interpolation only if we have valid neighbors
            if(totalWeight > 0.0) 
            {
                float avgHeight = weightedHeight / totalWeight;
                
                // Blend factor based on: depth, wet neighbor count
                float blendFactor = saturate(waterDepthVal / 0.5) * saturate(wetNeighbors / 2.0);
                surfaceHeight = lerp(avgHeight, centerHeight, blendFactor);
            }
            else 
            {
                // No valid neighbors - use center only
                surfaceHeight = centerHeight;
            }
        }
        
        // Calculate depth gradient for edge detection in PS
        float depthX = abs(bindless_textures_float2[descriptor_index(waterFlowTextureIndex)]
            .SampleLevel(sampler_point_clamp, uv + float2(texelSize.x, 0), 0).x - centerDepth);
        float depthZ = abs(bindless_textures_float2[descriptor_index(waterFlowTextureIndex)]
            .SampleLevel(sampler_point_clamp, uv + float2(0, texelSize.y), 0).x - centerDepth);
        depthGradient = max(depthX, depthZ) * 10.0;
    }

    worldPos.y = surfaceHeight;

    const float ABSOLUTE_MIN_DEPTH = 0.001;
    bool hasWater = (waterDepthVal >= ABSOLUTE_MIN_DEPTH);

    float edgeBlendFactor = 1.0;
    [branch]
    if (hasWater)
    {
        edgeBlendFactor = saturate((waterDepthVal - ABSOLUTE_MIN_DEPTH) / 0.2);
        edgeBlendFactor = smoothstep(0.0, 1.0, edgeBlendFactor);
    }

    float3 waveDisplacement = float3(0, 0, 0);
    [branch]
    if (hasWater && waveAmplitude > 0.001 && edgeBlendFactor > 0.1)
    {
        waveDisplacement = calculateWaveDisplacement(
            worldPos.xz,
            time * waveSpeed,
            waveAmplitude,
            waveFrequency
        );

        float depthFactor = saturate(waterDepthVal / 2.0);
        waveDisplacement *= depthFactor * edgeBlendFactor;

        float dist = length(worldPos - GetCamera().position);
        float distanceFade = saturate(1.0 - saturate(dist / GetCamera().z_far - 0.8) * 5.0);
        waveDisplacement *= distanceFade;
    }

    worldPos.y += waveDisplacement.y;
    worldPos.x += waveDisplacement.x * 0.1;
    worldPos.z += waveDisplacement.z * 0.1;

    float3 normal = float3(0, 1, 0);
    [branch]
    if (hasWater && waveAmplitude > 0.001 && edgeBlendFactor > 0.1)
    {
        float epsilon = 0.1;
        float h0 = calculateWaveDisplacement(worldPos.xz, time * waveSpeed, waveAmplitude, waveFrequency).y;
        float hx = calculateWaveDisplacement(worldPos.xz + float2(epsilon, 0), time * waveSpeed, waveAmplitude, waveFrequency).y;
        float hz = calculateWaveDisplacement(worldPos.xz + float2(0, epsilon), time * waveSpeed, waveAmplitude, waveFrequency).y;

        float3 tangentX = normalize(float3(epsilon, hx - h0, 0));
        float3 tangentZ = normalize(float3(0, hz - h0, epsilon));
        normal = normalize(cross(tangentZ, tangentX));
    }

    if (!hasWater)
    {
        output.waterDepth = -1.0;
    }
    else
    {
        output.waterDepth = waterDepthVal * edgeBlendFactor;
    }

    output.pos = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    output.worldPos = worldPos;
    output.uv = uv;
    output.flowUV = uv * 4.0;
    output.normal = normal;
    output.depthGradient = depthGradient;

    return output;
}
