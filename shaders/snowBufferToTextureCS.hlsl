// ============================================================================
// SNOW BUFFER TO TEXTURE COPY SHADER
// Copies snow simulation data from structured buffer to render textures
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Snow.h"

// Push constants
PUSHCONSTANT(params, SnowSimulationPushConstants);

// Input: Snow state buffer (structured)
StructuredBuffer<SnowCell> snowBuffer : register(t0);

// ADDED: Terrain heights buffer for accurate surface calculation
StructuredBuffer<float> terrainHeights : register(t1);

// Outputs: Render textures
// R32_FLOAT - surface height (terrain + snow) in world space
RWTexture2D<float> outputHeightTexture : register(u0);
// R16G16_FLOAT - snow depth in .x, velocity magnitude in .y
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
    SnowCell cell = snowBuffer[bufferIndex];

    // FIXED: Read terrain height from separate buffer (consistent with simulation)
    float terrainHeight = terrainHeights[bufferIndex];

    // Calculate snow depth - STRICT zero check
    float snowDepth = cell.snowHeight;

    // CRITICAL: Only render where there's actual snow (not just waves)
    // Zero threshold - if snowHeight <= 0, this cell has NO snow
    if (snowDepth <= 0.0)
    {
        snowDepth = 0.0; // Ensure exactly zero
    }

    // FIXED: Calculate absolute surface height using terrain from buffer
    float surfaceHeight = terrainHeight + snowDepth;

    // Always output actual surface height for correct linear interpolation
    outputHeightTexture[DTid.xy] = surfaceHeight;

    // Flow texture stores:
    // .x = snow depth (exactly 0.0 if no snow)
    // .y = velocity magnitude for effects
    float velocityMagnitude = length(float2(cell.velocityX, cell.velocityZ));

    outputFlowTexture[DTid.xy] = float2(snowDepth, velocityMagnitude);
}
