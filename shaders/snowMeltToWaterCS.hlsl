// ============================================================================
// SNOW MELT → WATER TRANSFER COMPUTE SHADER
// Per-cell 1:1 mapping: snow grid cell → water grid cell (same resolution).
// Replicates melt formula from snowSimulationCS.hlsl.
// Runs AFTER snow simulation, BEFORE water simulation.
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Snow.h"
#include "ShaderInterop_Water.h"

PUSHCONSTANT(push, SnowMeltToWaterPushConstants);

// Snow state from PREVIOUS frame (pre-simulation snapshot — conservative melt input)
StructuredBuffer<SnowCell>    snowBuffer    : register(t0);
// Per-cell biome-blended temperatures
StructuredBuffer<float>       g_temperatures : register(t1);
// Water buffer — direct 1:1 write, same grid index
RWStructuredBuffer<WaterCell> waterBuffer   : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    if (DTid.x >= push.gridWidth || DTid.y >= push.gridHeight)
        return;

    const uint idx = DTid.x + DTid.y * push.gridWidth;

    const SnowCell snow = snowBuffer[idx];
    if (snow.snowHeight <= 0.0f)
        return;

    const float cellTemp = g_temperatures[idx];
    if (cellTemp <= 0.0f)
        return;

    // Replicate melt formula from snowSimulationCS — linear with temperature
    const float tempFactor = cellTemp / 10.0f;
    const float melt = min(snow.snowHeight, push.meltRate * push.deltaTime * tempFactor);

    if (melt > 0.0f)
    {
        // Direct 1:1 cell mapping — no radius, no iteration
        WaterCell wc = waterBuffer[idx];
        wc.waterHeight += melt * 50.0f;
        waterBuffer[idx] = wc;
    }
}
