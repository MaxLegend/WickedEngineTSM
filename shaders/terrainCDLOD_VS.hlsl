#include "globals.hlsli"
#include "shaderInterop_CDLODTerrain.h"

// Explicit bindings — this is a fully custom VS, not going through objectHF
StructuredBuffer<CDLODNodeData> g_nodeBuffer : register(t0);
Texture2D<float>                g_heightmap  : register(t1);

struct PixelInput
{
    float4 pos        : SV_POSITION;
    float3 worldPos   : TEXCOORD0;
    float2 terrainUV  : TEXCOORD1; // [0,1] across whole terrain XZ
    float3 normal     : NORMAL;
    nointerpolation uint lodLevel : TEXCOORD2; // CDLOD quadtree level (0=finest..7=coarsest); DIAG 20
};

// Sample heightmap → world Y
float SampleHeight(float2 worldXZ)
{
    float2 uv = saturate(
        (worldXZ - terrainWorldMin) / float2(terrainWorldSizeX, terrainWorldSizeZ));
    float h = g_heightmap.SampleLevel(sampler_linear_clamp, uv, 0);
    return lerp(heightMin, heightMax, h);
}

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
    float4 r0 = lodRanges0, r1 = lodRanges1;
    if (lod == 0) return r0.x;
    if (lod == 1) return r0.y;
    if (lod == 2) return r0.z;
    if (lod == 3) return r0.w;
    if (lod == 4) return r1.x;
    if (lod == 5) return r1.y;
    if (lod == 6) return r1.z;
    return r1.w;
}

PixelInput main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
    PixelInput output = (PixelInput)0;

    CDLODNodeData node = g_nodeBuffer[instanceID];

  uint col = vertexID % (CDLOD_GRID_DIM + 1);
    uint row = vertexID / (CDLOD_GRID_DIM + 1);

    float2 gridUV = float2(col, row) / float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);

    // World XZ before morph
    float2 worldXZ = node.worldOffset + gridUV * node.nodeSize;

    // Compute morph factor from 3D distance
    float approxY = SampleHeight(worldXZ);
    float3 camPos = GetCamera().position;
    float  dist   = distance(camPos, float3(worldXZ.x, approxY, worldXZ.y));
    float  morphK = smoothstep(0.0, 1.0,
                    saturate((dist - node.morphStart) /
                    max(node.morphEnd - node.morphStart, 0.001)));

    // Apply morph to XZ
    float2 morphedXZ = MorphVertex(gridUV, worldXZ, node.nodeSize, morphK);
   float2 terrainMax = terrainWorldMin + float2(terrainWorldSizeX, terrainWorldSizeZ);
    if (any(morphedXZ < terrainWorldMin) || any(morphedXZ > terrainMax))
    {
        // Degenerate position: reversed-Z clip (z < 0 is clipped by near plane)
        output.pos = float4(0.0, 0.0, -1.0, 1.0);
        return output;
    }

    // Final height at morphed position
float worldY = SampleHeight(morphedXZ);

    float3 finalPos = float3(morphedXZ.x, worldY, morphedXZ.y);

 // Normal via finite differences — fixed step = xzScale for seam-free cross-LOD lighting
    // Per-node cell size ensures normal matches rendered triangle scale.
    // xzScale (1 hmap px in world units) is too fine for coarse LOD nodes →
    // adjacent vertices get near-identical normals → triangular terminator facets.
    // Clamp to xzScale min so fine LODs don't oversample.
    float s = max(xzScale, node.nodeSize / float(CDLOD_GRID_DIM));
    float hL = SampleHeight(morphedXZ + float2(-s, 0));
    float hR = SampleHeight(morphedXZ + float2( s, 0));
    float hD = SampleHeight(morphedXZ + float2(0, -s));
    float hU = SampleHeight(morphedXZ + float2(0,  s));
    float3 normal = normalize(float3(hL - hR, 2.0 * s, hD - hU));

    float2 terrainUV = saturate(
        (morphedXZ - terrainWorldMin) / float2(terrainWorldSizeX, terrainWorldSizeZ));

    output.pos = mul(GetCamera().view_projection, float4(finalPos, 1.0));
    output.worldPos  = finalPos;
    output.terrainUV = terrainUV;
    output.normal    = normal;
    output.lodLevel  = node.lodLevel;

    return output;
}
