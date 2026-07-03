#include "globals.hlsli"
#include "shaderInterop_CDLODTerrain.h"

// Depth-only VS for casting the CDLOD terrain into the directional shadow cascades.
// The terrain is rendered fully outside the ECS, so the engine's RenderMeshes never
// includes it in DrawShadowmaps — without this the terrain casts no shadow (a sculpted
// hill has no shade). DrawShadowmaps invokes the terrain shadow draw once PER CASCADE
// with that cascade's matrix bound as GetCamera().view_projection and the MAIN-camera
// eye in GetCamera().position, so the morph here matches the visible terrain mesh and the
// cast silhouette aligns (no peter-panning / self-shadow gaps).
//
// Position math mirrors terrainCDLOD_PrepassVS (same morph + mul(view_projection, pos) order).
// IMPORTANT: unlike the prepass/main VS this does NOT bounds-clip edge verts. The shadow PSO uses
// depth_clip_enable=FALSE (engine RSTYPE_SHADOW convention) so TALL terrain whose peak sits above
// the cascade's light-space near plane still casts (the cascade Z is fit to the ECS scene AABB,
// which excludes the non-renderable terrain — a clipped peak produced a camera-following square
// with hard edges over heightmap-mountain shadows). With depth clipping off, the old
// "return (0,0,-1,1)" boundary trick would CLAMP (not clip) → stretched triangles, so it is
// removed; out-of-terrain edge verts just sample the clamped edge height (an invisible map-edge
// skirt for shadows).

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
    float2 gridDim  = float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 fracPart = frac(gridUV * gridDim * 0.5) * 2.0 / gridDim;
    return worldXZ - fracPart * nodeSize * morphK;
}

float4 main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID) : SV_POSITION
{
    CDLODNodeData node = g_nodeBuffer[instanceID];

    uint col = vertexID % (CDLOD_GRID_DIM + 1);
    uint row = vertexID / (CDLOD_GRID_DIM + 1);

    float2 gridUV  = float2(col, row) / float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 worldXZ = node.worldOffset + gridUV * node.nodeSize;

    // Morph by MAIN-camera distance (GetCamera().position is the main eye here) so the
    // shadow caster LOD matches the rendered terrain exactly.
    float  approxY = SampleHeight(worldXZ);
    float  dist    = distance(GetCamera().position, float3(worldXZ.x, approxY, worldXZ.y));
    float  morphK  = smoothstep(0.0, 1.0,
                     saturate((dist - node.morphStart) /
                     max(node.morphEnd - node.morphStart, 0.001)));

    float2 morphedXZ = MorphVertex(gridUV, worldXZ, node.nodeSize, morphK);
    float  worldY    = SampleHeight(morphedXZ);
    float3 finalPos = float3(morphedXZ.x, worldY, morphedXZ.y);

    // SAME multiply order as terrainCDLOD_VS / terrainCDLOD_PrepassVS — mul(view_projection, pos).
    return mul(GetCamera().view_projection, float4(finalPos, 1.0));
}
