// oceanCDLOD_VS.hlsl
// CDLOD vertex shader for ocean surface.
// Reuses the same flat grid + instanced node system as terrain CDLOD,
// but Y = oceanLevelY + wave displacement (no heightmap sampling).

#include "globals.hlsli"
#include "ShaderInterop_CDLODOcean.h"
#include "waterSurfaceHF.hlsli"
#include "oceanCDLOD_Common.hlsli"

// Explicit bindings
StructuredBuffer<CDLODNodeData> g_nodeBuffer : register(t0);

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
    float4 r0 = oceanLodRanges0, r1 = oceanLodRanges1;
    if (lod == 0) return r0.x;
    if (lod == 1) return r0.y;
    if (lod == 2) return r0.z;
    if (lod == 3) return r0.w;
    if (lod == 4) return r1.x;
    if (lod == 5) return r1.y;
    if (lod == 6) return r1.z;
    return r1.w;
}

OceanPixelInput main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
    OceanPixelInput output = (OceanPixelInput)0;

    CDLODNodeData node = g_nodeBuffer[instanceID];

    uint col = vertexID % (CDLOD_GRID_DIM + 1);
    uint row = vertexID / (CDLOD_GRID_DIM + 1);

    float2 gridUV = float2(col, row) / float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);

    // World XZ before morph
    float2 worldXZ = node.worldOffset + gridUV * node.nodeSize;

    // Compute morph factor from 3D distance (Y = oceanLevelY for flat ocean)
    float3 camPos = GetCamera().position;
    float  dist   = distance(camPos, float3(worldXZ.x, oceanLevelY, worldXZ.y));

    // ── SHORE-AWARE LOD METRIC (see ShaderInterop_CDLODOcean.h) ──────────────────────────
    // The selection metric is max(cameraDist, k * shoreDist), NOT the camera distance alone.
    // CDLODQuadTree picks the node level with a per-node LOWER BOUND of this same value
    // (min over the node's texels, bilinear reach included), so for every vertex of an emitted
    // node metric >= morphStart holds exactly as it does for the camera-only case — the morph
    // toward the coarser neighbour therefore stays crack-free. Sampled at the UNMORPHED position,
    // same convention as `dist` above. Open sea: shoreDist is large -> metric large -> the vertex
    // morphs to the coarse grid even right under the camera. Coast: shoreDist ~ 0 -> the terrain's
    // own camera ranges apply, i.e. the sea keeps the land's vertex density along the waterline.
    [branch]
    if (oceanShoreDistTexIndex >= 0 && oceanShoreLodScale > 0.0)
    {
        const float2 sUV = float2((worldXZ.x - terrainOriginX) * terrainInvSizeX,
                                  (worldXZ.y - terrainOriginZ) * terrainInvSizeZ);
        const float shoreM = bindless_textures_float[descriptor_index(oceanShoreDistTexIndex)]
                                 .SampleLevel(sampler_linear_clamp, sUV, 0) * oceanShoreDistNormM;
        dist = max(dist, shoreM * oceanShoreLodScale);
    }

    float  morphK = smoothstep(0.0, 1.0,
                    saturate((dist - node.morphStart) /
                    max(node.morphEnd - node.morphStart, 0.001)));

    // Apply morph to XZ
    float2 morphedXZ = MorphVertex(gridUV, worldXZ, node.nodeSize, morphK);

    // Clamp to ocean coverage bounds
    float2 oceanMax = oceanWorldMin + float2(oceanWorldSizeX, oceanWorldSizeZ);
    if (any(morphedXZ < oceanWorldMin) || any(morphedXZ > oceanMax))
    {
        output.pos = float4(0.0, 0.0, -1.0, 1.0); // clipped (reversed-Z)
        return output;
    }

    // --- UV for wave texture: map world XZ to [0,1] across ocean coverage ---
    float2 uv = saturate((morphedXZ - oceanWorldMin) / float2(oceanWorldSizeX, oceanWorldSizeZ));

    // --- NO terrain lookup here ---
    // This VS used to fetch the terrain heightmap FOUR times per vertex: once for a water depth
    // nothing read (the PS re-samples per pixel — interpolating it gave a stair-stepped
    // shoreline) and three more for the depthGradient the shore foam wanted. Both are gone.
    // The gradient is now computed in the PS, inside the foam branch, off the heightmap texel
    // the PS reads anyway — see oceanCDLOD_Common.hlsli. What is left in this shader is ONE
    // texture fetch (the wave displacement below) for the whole vertex.

    // --- Wave displacement (precomputed in oceanCDLOD_WaveCS) ---
    // Height only — and as of the WaveCS rewrite the texture no longer even CONTAINS a normal:
    // the PS shades with its own procedural Seascape normal, so the CS was computing (and this
    // VS was carrying the plumbing for) a value nothing ever consumed.
    float waveHeight = 0.0;
    [branch]
    if (oceanWaveTexIndex >= 0)
    {
        // .x = displacement, shallow-water fade already baked in by the CS.
        waveHeight = (float)bindless_textures_half4[descriptor_index(oceanWaveTexIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0).x;
    }

    float3 worldPos = float3(morphedXZ.x, oceanLevelY + waveHeight, morphedXZ.y);

    output.pos      = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    output.worldPos = worldPos;
    output.uv       = uv;
    output.lodLevel = node.lodLevel;   // debug wireframe colour key (see oceanCDLOD_Common.hlsli)
    // VRS footprint correction (see OceanPixelInput::shadingRateScale). 0 from an old/zeroed
    // node record means "fine draw".
    output.shadingRateScale = max(node._pad.x, 1.0);

    return output;
}