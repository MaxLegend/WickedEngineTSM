// ============================================================================
// WATER BUFFER TO TEXTURE COPY SHADER
// Copies water simulation data from structured buffer to render textures
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Water.h"

// Push constants
PUSHCONSTANT(params, WaterSimulationPushConstants);

// Input: Water state buffer (structured)
StructuredBuffer<WaterCell> waterBuffer : register(t0);

// ADDED: Terrain heights buffer for accurate surface calculation
StructuredBuffer<float> terrainHeights : register(t1);
StructuredBuffer<WaterCell> waterBufferPrev : register(t2);
#define DEPTH_TEMPORAL_BLEND 0.65f

// Outputs: Render textures
// R32_FLOAT - surface height (terrain + water) in world space
RWTexture2D<float> outputHeightTexture : register(u0);
// R16G16B16A16_FLOAT - .x=depth, .y=velMag, .z=velocityX, .w=velocityZ
RWTexture2D<float4> outputFlowTexture : register(u1);

// Thread group size: 8x8 threads
[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    // Check bounds
    if (DTid.x >= params.gridWidth || DTid.y >= params.gridHeight)
        return;

    // Calculate buffer index
    uint bufferIndex = DTid.x + DTid.y * params.gridWidth;

    // Read from structured buffer
    WaterCell cell = waterBuffer[bufferIndex];

    // FIXED: Read terrain height from separate buffer (consistent with simulation)
    float terrainHeight = terrainHeights[bufferIndex];

    // Calculate water depth - STRICT zero check
    float waterDepth = cell.waterHeight;

 // Hard-zero dry cells immediately (no smoothing for absent water)
    if (waterDepth <= 0.0)
    {
        waterDepth = 0.0;
    }

    // Temporal smoothing: blend with previous frame depth to kill flickering
    // during active spreading (rapid depth oscillation between neighbor cells)
    {
        float prevDepth = max(waterBufferPrev[bufferIndex].waterHeight, 0.0f);
        if (waterDepth > 0.0f)
        {
            // Blend toward new value; if prev was 0 - start from 0 (no phantom water)
            waterDepth = lerp(prevDepth, waterDepth, DEPTH_TEMPORAL_BLEND);
        }
        // If waterDepth == 0 - stays 0, no blending (ensures dry cells stay dry)
    }
	static const float VISUAL_TERRAIN_OFFSET = 0.25;
    // FIXED: Calculate absolute surface height using terrain from buffer
    float surfaceHeight = (terrainHeight- VISUAL_TERRAIN_OFFSET) + waterDepth;

    // =========================================================================
    // DRY CELLS PUBLISH THE NEIGHBOURING WATER LEVEL, NOT THEIR TERRAIN HEIGHT
    //
    // This is what used to make water climb the shore as a triangular wedge.
    // A dry vertex used to be placed at its own terrain height, so the water quad
    // between a wet cell (at the water level) and a dry cell up the slope was a RAMP
    // rising along the bank. The per-pixel shoreline in the PS only discards where the
    // interpolated surface is BELOW the terrain, and on a slope that ramp stays above
    // the ground for most of the cell: with a lake at 100 m, a bank going 99 -> 108 m
    // and a cell-size of several metres, water = lerp(100, 107.75) vs terrain =
    // lerp(99, 108) keeps water on top for ~80% of the cell — one visible triangle of
    // water lying on the slope, and the same thing on walls.
    //
    // Publishing the neighbour's WATER LEVEL instead makes the surface continue
    // HORIZONTALLY past the last wet cell. The PS then cuts it exactly where that level
    // meets the real relief — a true waterline that follows the contour, per pixel.
    //
    // CONTRACT: the 4-neighbourhood used here must match the dilation in waterSurfaceVS
    // (`neighborDepthMax`), otherwise a vertex would carry an extrapolated level while
    // its triangle is culled (or the reverse).
    [branch]
    if (waterDepth <= 0.0)
    {
        float extrapolated = -3.402823466e+38; // -FLT_MAX

        // Right / Left / Down / Up — same order as the VS dilation.
        if (DTid.x + 1 < params.gridWidth)
        {
            uint n = bufferIndex + 1;
            if (waterBuffer[n].waterHeight > 0.0)
                extrapolated = max(extrapolated, terrainHeights[n] - VISUAL_TERRAIN_OFFSET + waterBuffer[n].waterHeight);
        }
        if (DTid.x > 0)
        {
            uint n = bufferIndex - 1;
            if (waterBuffer[n].waterHeight > 0.0)
                extrapolated = max(extrapolated, terrainHeights[n] - VISUAL_TERRAIN_OFFSET + waterBuffer[n].waterHeight);
        }
        if (DTid.y + 1 < params.gridHeight)
        {
            uint n = bufferIndex + params.gridWidth;
            if (waterBuffer[n].waterHeight > 0.0)
                extrapolated = max(extrapolated, terrainHeights[n] - VISUAL_TERRAIN_OFFSET + waterBuffer[n].waterHeight);
        }
        if (DTid.y > 0)
        {
            uint n = bufferIndex - params.gridWidth;
            if (waterBuffer[n].waterHeight > 0.0)
                extrapolated = max(extrapolated, terrainHeights[n] - VISUAL_TERRAIN_OFFSET + waterBuffer[n].waterHeight);
        }

        // No wet neighbour → nothing is drawn here anyway (the VS culls the vertex to the
        // far plane), so the terrain height stays as the harmless default.
        if (extrapolated > -3.402823466e+37)
            surfaceHeight = extrapolated;
    }

    // Always output actual surface height for correct linear interpolation
    outputHeightTexture[DTid.xy] = surfaceHeight;

    // Flow texture stores:
    // .x = water depth (exactly 0.0 if no water)
    // .y = FREEZE state [0..1] (cooled) — sampled by the render PS to blend water<->ice
    //      (was velocity magnitude, which nothing read)
    // .z = velocityX (world-space, for flow direction in PS)
    // .w = velocityZ (world-space, for flow direction in PS)
    outputFlowTexture[DTid.xy] = float4(waterDepth, cell.freeze, cell.velocityX, cell.velocityZ);
}
