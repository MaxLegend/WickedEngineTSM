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

// Outputs: Render textures
RWTexture2D<float> outputHeightTexture : register(u0);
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
    
    // Write to textures
    outputHeightTexture[DTid.xy] = cell.waterHeight;
    outputFlowTexture[DTid.xy] = float2(cell.velocityX, cell.velocityZ);
}
