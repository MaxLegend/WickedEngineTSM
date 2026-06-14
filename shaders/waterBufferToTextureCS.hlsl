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
