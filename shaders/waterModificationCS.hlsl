// ============================================================================
// WATER MODIFICATION COMPUTE SHADER
// Applies water additions/removals to the simulation grid
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Water.h"

// Push constants for modification


PUSHCONSTANT(modParams, WaterModificationPushConstants);

// Input/Output: Water state buffer
RWStructuredBuffer<WaterCell> waterBuffer : register(u0);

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
    
    // Apply water modification with radial falloff
    if (distance < modParams.radius)
    {
        // Smooth falloff: 1.0 at center, 0.0 at radius
        float falloff = 1.0 - smoothstep(0.0, modParams.radius, distance);
        
        // Calculate amount to add (scaled by falloff)
        float addAmount = modParams.amount * falloff;
        
        // Read current water state
        WaterCell cell = waterBuffer[bufferIndex];

        float oldHeight = cell.waterHeight;

        // Add water (clamped to non-negative)
        cell.waterHeight = max(0.0, cell.waterHeight + addAmount);

        // Freshly ADDED water is liquid (freeze 0) — dilute the existing freeze by mass
        // ratio so new water poured onto/into ice does NOT appear instantly frozen.
        // (Removal leaves the freeze fraction unchanged.)
        if (addAmount > 0.0 && cell.waterHeight > 1e-6)
            cell.freeze *= oldHeight / cell.waterHeight;

        // Write back
        waterBuffer[bufferIndex] = cell;
    }
}
