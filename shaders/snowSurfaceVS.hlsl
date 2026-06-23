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
    // Place the vertex on the surface (dry cells store terrainHeight in the height texture).
    worldPos.y = surfaceHeight;

    // A vertex carries snow only if it has depth AND is above ocean level.
    bool hasSnow = (snowDepth >= ABSOLUTE_MIN_DEPTH) && (surfaceHeight > 0.0);

    // ========================================================================
    // OUTPUT - Static flat snow surface (normal is always up, snow is not animated).
    // Edge smoothing is per-pixel in the PS (bilinear flow-texture sample), so the VS
    // keeps the boundary triangles instead of collapsing dry vertices: this is what makes
    // the snow border a smooth iso-contour instead of a faceted per-vertex grid edge.
    // ========================================================================

    output.pos      = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    output.worldPos = worldPos;
    output.uv       = uv;
    output.detailUV = worldPos.xz * 20.0; // Dense world-space UV for sparkle detail
    output.normal   = float3(0, 1, 0);    // Flat surface normal

    // Dry vertices just carry a -1 signal so the PS can cull FULLY-dry triangles; we do NOT
    // push them to the far plane (unlike waterSurfaceVS). Snow always sits at terrain+depth >=
    // terrain, so it never punches through the terrain, and a far-plane push would
    // clip the boundary triangle along the depth-test line — re-creating the hard edge and
    // cutting short the PS coverage fade. Boundary triangles render in full; the PS dissolves
    // them smoothly by per-pixel depth.
    output.snowDepth = hasSnow ? snowDepth : -1.0;

    return output;
}
