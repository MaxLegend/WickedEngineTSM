// ============================================================================
// SNOW SURFACE VERTEX SHADER
// Static snow surface: samples height from GPU buffer, no wave deformation.
// Normal is always (0,1,0) - snow lies flat on terrain.
// ============================================================================

#include "globals.hlsli"
#include "snowSurfaceHF.hlsli"

// Minimum snow depth to consider a vertex as having snow
static const float ABSOLUTE_MIN_DEPTH = 0.005;

SnowPSInput main(uint vertexID : SV_VertexID)
{
    SnowPSInput output;

    // Grid coordinates from vertex ID
    uint gridX = vertexID % snow.gridWidth;
    uint gridZ = vertexID / snow.gridWidth;

    float2 uv = float2(
        (float)gridX / (float)(snow.gridWidth - 1),
        (float)gridZ / (float)(snow.gridHeight - 1)
    );

    // World position on XZ plane
    float3 worldPos;
    worldPos.x = snow.gridOrigin.x + gridX * snow.cellSize;
    worldPos.z = snow.gridOrigin.z + gridZ * snow.cellSize;
    worldPos.y = 0.0;

    // ========================================================================
    // SAMPLE SURFACE HEIGHT AND SNOW DEPTH
    // ========================================================================

    float surfaceHeight = 0.0;
    float snowDepth     = 0.0;

    [branch]
    if (snow.snowHeightTextureIndex >= 0 && snow.snowFlowTextureIndex >= 0)
    {
        surfaceHeight = bindless_textures_float[descriptor_index(snow.snowHeightTextureIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0);

        float2 flowData = bindless_textures_float2[descriptor_index(snow.snowFlowTextureIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0);
        snowDepth = flowData.x;
    }
// Safety: never render snow below ocean level
    if (surfaceHeight <= 0.0)
    {
        output.pos      = float4(0, 0, 0, 0);
        output.worldPos = worldPos;
        output.uv       = uv;
        output.detailUV = uv * 20.0;
        output.snowDepth = -1.0;
        output.normal   = float3(0, 1, 0);
        return output;
    }
    // ========================================================================
    // DETERMINE IF THIS VERTEX HAS SNOW
    // ========================================================================

    bool hasSnow = (snowDepth >= ABSOLUTE_MIN_DEPTH);

    if (!hasSnow)
    {
        // Collapse vertex to camera far plane to effectively cull it
        output.pos      = float4(0, 0, 0, 0);
        output.worldPos = worldPos;
        output.uv       = uv;
        output.detailUV = uv * 20.0;
        output.snowDepth = -1.0; // Signal PS to discard
        output.normal   = float3(0, 1, 0);
        return output;
    }

    // Apply surface height (terrain + snow)
    worldPos.y = surfaceHeight;

    // ========================================================================
    // EDGE BLEND FACTOR - Smooth snow boundaries
    // Sample neighbors to detect snow edges
    // ========================================================================

    float edgeBlendFactor = 1.0;

    [branch]
    if (snowDepth < 0.3)
    {
        float neighborDepthSum = 0.0;
        int   neighborCount    = 0;

        [unroll]
        for (int dz = -1; dz <= 1; dz++)
        {
            [unroll]
            for (int dx = -1; dx <= 1; dx++)
            {
                if (dx == 0 && dz == 0) continue;

                float2 neighborUV = uv + float2(
                    (float)dx / (float)(snow.gridWidth  - 1),
                    (float)dz / (float)(snow.gridHeight - 1)
                );

                if (neighborUV.x >= 0 && neighborUV.x <= 1 &&
                    neighborUV.y >= 0 && neighborUV.y <= 1)
                {
                    float2 neighborFlow = bindless_textures_float2[descriptor_index(snow.snowFlowTextureIndex)]
                        .SampleLevel(sampler_linear_clamp, neighborUV, 0);

                    if (neighborFlow.x >= ABSOLUTE_MIN_DEPTH)
                    {
                        neighborDepthSum += neighborFlow.x;
                        neighborCount++;
                    }
                }
            }
        }

        if (neighborCount > 0)
        {
            float avgNeighborDepth = neighborDepthSum / (float)neighborCount;
            if (snowDepth < avgNeighborDepth * 0.5)
                edgeBlendFactor *= 0.5;
        }
    }

    // ========================================================================
    // OUTPUT - Static flat snow surface
    // Normal is always up - snow is not animated
    // ========================================================================

    output.pos      = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    output.worldPos = worldPos;
    output.uv       = uv;
    output.detailUV = worldPos.xz * 20.0; // Dense world-space UV for sparkle detail
    output.snowDepth = snowDepth * edgeBlendFactor;
    output.normal   = float3(0, 1, 0);    // Flat surface normal

    return output;
}
