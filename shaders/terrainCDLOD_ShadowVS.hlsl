#include "globals.hlsli"
#include "shaderInterop_CDLODTerrain.h"

StructuredBuffer<CDLODNodeData> g_nodeBuffer : register(t0);
Texture2D<float>                g_heightmap  : register(t1);

float SampleHeight(float2 worldXZ)
{
    float2 uv = saturate(
        (worldXZ - terrainWorldMin) / float2(terrainWorldSizeX, terrainWorldSizeZ));
    return lerp(heightMin, heightMax, g_heightmap.SampleLevel(sampler_linear_clamp, uv, 0));
}

float2 MorphVertex(float2 gridUV, float2 worldXZ, float nodeSize, float morphK)
{
    float2 fracPart = frac(gridUV * float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM) * 0.5)
                      * 2.0 / float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    return worldXZ - fracPart * nodeSize * morphK;
}

float4 main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID) : SV_POSITION
{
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

    float2 morphedXZ = MorphVertex(gridUV, worldXZ, node.nodeSize, morphK);
    float  worldY    = SampleHeight(morphedXZ);


    return mul(float4(morphedXZ.x, worldY, morphedXZ.y, 1.0), GetCamera().view_projection);
}
