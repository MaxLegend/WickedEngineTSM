#include "globals.hlsli"
#include "shaderInterop_CDLODTerrain.h"

// Depth-only Z-prepass VS for the CDLOD terrain. This is a stripped copy of terrainCDLOD_VS:
// it reproduces the MAIN VS position math EXACTLY (same morph, same bounds-clip, same
// mul(view_projection, pos) order) so the depth written here is bit-identical to the main pass —
// required for the main pass GREATER_EQUAL re-test to pass. It outputs ONLY SV_POSITION (no
// normal / UV / worldPos) and skips the normal finite-differences, so it is cheap.
//
// IMPORTANT: do NOT reuse terrainCDLOD_ShadowVS here — that shader multiplies in the OPPOSITE
// order (mul(pos, view_projection)), which transposes the projection and produces garbage
// positions under the main camera (degenerate triangles / a black streak across the screen).

StructuredBuffer<CDLODNodeData> g_nodeBuffer : register(t0);
Texture2D<float>                g_heightmap  : register(t1);

float SampleHeight(float2 worldXZ)
{
    float2 uv = saturate(
        (worldXZ - terrainWorldMin) / float2(terrainWorldSizeX, terrainWorldSizeZ));
    float h = g_heightmap.SampleLevel(sampler_linear_clamp, uv, 0);
    return lerp(heightMin, heightMax, h);
}

float2 MorphVertex(float2 gridUV, float2 worldXZ, float nodeSize, float morphK)
{
    float2 gridDim  = float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 fracPart = frac(gridUV * gridDim * 0.5) * 2.0 / gridDim;
    return worldXZ - fracPart * nodeSize * morphK;
}

// SV_ClipDistance mirrors terrainCDLOD_VS (see the long note on PixelInput::clip there): the
// PLANAR REFLECTION Z-prepass runs this shader, and without the clip the submerged terrain would
// still write depth into depthBuffer_Reflection. The colour pass would then be clipped away over
// those pixels and the reflection would keep the black CLEAR colour instead of the sky — i.e. the
// same black patches, just from the opposite direction.
struct PrepassOutput
{
    float4 pos  : SV_POSITION;
    float clip  : SV_ClipDistance;
};

PrepassOutput main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
    PrepassOutput output = (PrepassOutput)0;
    CDLODNodeData node = g_nodeBuffer[instanceID];

    uint col = vertexID % (CDLOD_GRID_DIM + 1);
    uint row = vertexID / (CDLOD_GRID_DIM + 1);

    float2 gridUV  = float2(col, row) / float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 worldXZ = node.worldOffset + gridUV * node.nodeSize;

    float  approxY = SampleHeight(worldXZ);
    float  dist    = distance(GetCamera().position, float3(worldXZ.x, approxY, worldXZ.y));
    float  morphK  = smoothstep(0.0, 1.0,
                     saturate((dist - node.morphStart) /
                     max(node.morphEnd - node.morphStart, 0.001)));

    float2 morphedXZ  = MorphVertex(gridUV, worldXZ, node.nodeSize, morphK);
    float2 terrainMax = terrainWorldMin + float2(terrainWorldSizeX, terrainWorldSizeZ);
    if (any(morphedXZ < terrainWorldMin) || any(morphedXZ > terrainMax))
    {
        // Degenerate position: reversed-Z clip (z < 0 is clipped by the near plane). Matches the
        // main VS — without it, boundary nodes produce stretched triangles across the screen.
        output.pos  = float4(0.0, 0.0, -1.0, 1.0);
        output.clip = 0.0;
        return output;
    }

    float  worldY   = SampleHeight(morphedXZ);
    float3 finalPos = float3(morphedXZ.x, worldY, morphedXZ.y);

    // SAME multiply order as terrainCDLOD_VS — mul(view_projection, pos).
    output.pos  = mul(GetCamera().view_projection, float4(finalPos, 1.0));
    output.clip = dot(float4(finalPos, 1.0), GetCamera().clip_plane);
    return output;
}
