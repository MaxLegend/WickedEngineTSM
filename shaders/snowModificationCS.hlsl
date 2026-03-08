// ============================================================================
// SNOW MODIFICATION COMPUTE SHADER
// Applies snow additions/removals to the simulation grid
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Snow.h"

// Push constants for modification


PUSHCONSTANT(modParams, SnowModificationPushConstants);

// Input/Output: Snow state buffer
RWStructuredBuffer<SnowCell> snowBuffer : register(u0);

// Thread group size: 8x8 threads
[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    // Check bounds
    if (DTid.x >= modParams.gridWidth || DTid.y >= modParams.gridHeight)
        return;
    
    // Calculate buffer index
    uint bufferIndex = DTid.x + DTid.y * modParams.gridWidth;
    
    // Calculate world position of this cell
    float3 cellWorldPos;
    cellWorldPos.x = modParams.gridOrigin.x + DTid.x * modParams.cellSize;
    cellWorldPos.y = modParams.gridOrigin.y;
    cellWorldPos.z = modParams.gridOrigin.z + DTid.y * modParams.cellSize;
    
    // Calculate distance from modification center (2D distance on XZ plane)
    float2 delta = float2(
        cellWorldPos.x - modParams.worldPosition.x,
        cellWorldPos.z - modParams.worldPosition.z
    );
    float distance = length(delta);
    
    // Apply snow modification with radial falloff
    if (distance < modParams.radius)
    {
        // Smooth falloff: 1.0 at center, 0.0 at radius
        float falloff = 1.0 - smoothstep(0.0, modParams.radius, distance);
        
        // Calculate amount to add (scaled by falloff)
        float addAmount = modParams.amount * falloff;
        
        // Read current snow state
        SnowCell cell = snowBuffer[bufferIndex];
        
        // Add snow (clamped to non-negative)
        cell.snowHeight = max(0.0, cell.snowHeight + addAmount);
        
        // Write back
        snowBuffer[bufferIndex] = cell;
    }
}
