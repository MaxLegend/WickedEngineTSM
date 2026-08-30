// ============================================================================
// SNOW COVER VERTEX SHADER  (socrep)
// Pipeline stage: VERTEX SHADER.
//
// Draws the terrain's OWN CDLOD patches (same node buffer, same flat grid VB/IB, same morph
// maths as terrainCDLOD_VS) with every vertex pushed UP by a constant snow depth along the
// surface normal. Consequences, all of them the reason this replaced the old fixed grid:
//   * the snow shell conforms to the relief exactly at every LOD — no faceting on hills,
//     no z-fighting against the ground, no per-cell terrain height buffer to keep in sync;
//   * LOD selection, morphing and frustum culling are inherited from the terrain for free;
//   * one draw call, zero simulation state.
//
// The morph MUST be bit-identical to terrainCDLOD_VS: if the two disagree the snow shell and
// the ground would slide against each other while the camera moves, and the constant offset
// would stop being constant.
// ============================================================================

#include "globals.hlsli"
#include "snowSurfaceHF.hlsli"

// Explicit bindings — fully custom pass, does NOT go through objectHF. Same slots the terrain
// VS uses, filled by SurfaceTerrain::BindSnowLayerResources.
StructuredBuffer<CDLODNodeData> g_snowNodeBuffer : register(t0);
Texture2D<float>                g_snowHeightmap  : register(t1);

// Sample heightmap -> world Y (identical decode to terrainCDLOD_VS::SampleHeight)
float SnowSampleHeight(float2 worldXZ)
{
    float2 uv = saturate(
        (worldXZ - terrainWorldMin) / float2(terrainWorldSizeX, terrainWorldSizeZ));
    float h = g_snowHeightmap.SampleLevel(sampler_linear_clamp, uv, 0);
    return lerp(heightMin, heightMax, h);
}

// CDLOD morph: snap odd-index grid vertices toward even neighbours (copy of terrainCDLOD_VS)
float2 SnowMorphVertex(float2 gridUV, float2 worldXZ, float nodeSize, float morphK)
{
    float2 gridDim  = float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 fracPart = frac(gridUV * gridDim * 0.5) * 2.0 / gridDim;
    return worldXZ - fracPart * nodeSize * morphK;
}

SnowPSInput main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
    SnowPSInput output = (SnowPSInput)0;

    CDLODNodeData node = g_snowNodeBuffer[instanceID];

    uint col = vertexID % (CDLOD_GRID_DIM + 1);
    uint row = vertexID / (CDLOD_GRID_DIM + 1);

    float2 gridUV  = float2(col, row) / float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 worldXZ = node.worldOffset + gridUV * node.nodeSize;

    // Morph factor from 3D distance — same formula as the terrain, so the two meshes morph
    // together and the snow offset stays constant instead of breathing.
    float  approxY = SnowSampleHeight(worldXZ);
    float3 camPos  = GetCamera().position;
    float  dist    = distance(camPos, float3(worldXZ.x, approxY, worldXZ.y));
    float  morphK  = smoothstep(0.0, 1.0,
                     saturate((dist - node.morphStart) /
                     max(node.morphEnd - node.morphStart, 0.001)));

    float2 morphedXZ  = SnowMorphVertex(gridUV, worldXZ, node.nodeSize, morphK);
    float2 terrainMax = terrainWorldMin + float2(terrainWorldSizeX, terrainWorldSizeZ);
    if (any(morphedXZ < terrainWorldMin) || any(morphedXZ > terrainMax))
    {
        // Degenerate position: reversed-Z clip (z < 0 is killed by the near plane)
        output.pos  = float4(0.0, 0.0, -1.0, 1.0);
        output.clip = 0.0;
        return output;
    }

    float groundY = SnowSampleHeight(morphedXZ);

    // Normal via finite differences — fixed step tied to the node's cell size, exactly as the
    // terrain does it, so lighting matches across LOD seams.
    float s  = max(xzScale, node.nodeSize / float(CDLOD_GRID_DIM));
    float hL = SnowSampleHeight(morphedXZ + float2(-s, 0));
    float hR = SnowSampleHeight(morphedXZ + float2( s, 0));
    float hD = SnowSampleHeight(morphedXZ + float2(0, -s));
    float hU = SnowSampleHeight(morphedXZ + float2(0,  s));
    float3 normal = normalize(float3(hL - hR, 2.0 * s, hD - hU));

    // Lift straight UP in world Y, NOT along the normal.
    // The normal here is a finite difference with an LOD-DEPENDENT step (`s` above), so two
    // patches meeting at a LOD boundary compute slightly different normals for the same world
    // XZ. Offsetting along it therefore moved the shared edge in DIFFERENT directions on the two
    // sides — cracks along every patch seam, and a depth difference against the terrain that
    // varied per patch (the rectangular banding in the "snow is a mess of noise" screenshots).
    // A vertical lift depends only on (morphedXZ, heightmap, constant), exactly like the terrain
    // vertex itself, so the shell is EXACTLY `lift` above the ground everywhere and at every LOD.
    // Cost: on a slope the perpendicular thickness is lift*cos(slope) — irrelevant, because the
    // slope mask has already removed the snow long before that matters.
    // Thickness scales with coverage: a first dusting is thinner than midwinter.
    float lift = snow.snowDepthMeters * saturate(snow.snowCoverage);
    float3 finalPos = float3(morphedXZ.x, groundY + lift, morphedXZ.y);

    output.pos      = mul(GetCamera().view_projection, float4(finalPos, 1.0));
    output.worldPos = finalPos;
    output.uv       = saturate(
        (morphedXZ - terrainWorldMin) / float2(terrainWorldSizeX, terrainWorldSizeZ));
    output.normal   = normal;
    // 0 for the main camera; the planar-reflection pass sets clip_plane to the water plane.
    output.clip     = dot(float4(finalPos, 1.0), GetCamera().clip_plane);

    return output;
}
