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

// Outputs: Render textures
// R32_FLOAT - surface height (terrain + water) in world space
RWTexture2D<float> outputHeightTexture : register(u0);
// R16G16_FLOAT - water depth in .x, velocity magnitude in .y
RWTexture2D<float2> outputFlowTexture : register(u1);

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

    // CRITICAL: Only render where there's actual water (not just waves)
    // Zero threshold - if waterHeight <= 0, this cell has NO water
    if (waterDepth <= 0.0)
    {
        waterDepth = 0.0; // Ensure exactly zero
    }
	static const float VISUAL_TERRAIN_OFFSET = 0.25;
    // FIXED: Calculate absolute surface height using terrain from buffer
    float surfaceHeight = (terrainHeight- VISUAL_TERRAIN_OFFSET) + waterDepth;

    // Always output actual surface height for correct linear interpolation
    outputHeightTexture[DTid.xy] = surfaceHeight;

    // Flow texture stores:
    // .x = water depth (exactly 0.0 if no water)
    // .y = velocity magnitude for effects
    float velocityMagnitude = length(float2(cell.velocityX, cell.velocityZ));

    outputFlowTexture[DTid.xy] = float2(waterDepth, velocityMagnitude);
}
