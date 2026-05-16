// ============================================================================
// SNOW SIMULATION COMPUTE SHADER
// Static snow: accumulates when snowing, melts when temperature > 0 C.
// Per-cell temperature accounts for sinusoidal biome boundary deformation.
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Snow.h"

PUSHCONSTANT(push, SnowSimulationPushConstants);

StructuredBuffer<SnowCell>   snowPrevious   : register(t0); // Previous frame state (read)
StructuredBuffer<float>      terrainHeights : register(t1); // Terrain heights per cell (read)
StructuredBuffer<float>      g_temperatures : register(t2); // Per-cell biome-blended temperatures (read)
RWStructuredBuffer<SnowCell> snowCurrent    : register(u0); // Current frame output (write)

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    const int x = (int)DTid.x;
    const int z = (int)DTid.y;

    if (x >= (int)push.gridWidth || z >= (int)push.gridHeight)
        return;

    const uint idx = x + z * push.gridWidth;

    SnowCell myCell     = snowPrevious[idx];
    float    myTerrain  = terrainHeights[idx];

    // Per-cell temperature: correctly follows the sinusoidal biome boundary,
    // unlike push.temperature which is sampled only at camera position.
    float cellTemp = g_temperatures[idx];
// Skip cells below ocean level — snow cannot accumulate underwater
    static const float OCEAN_LEVEL = 0.0f;
    if (myTerrain <= OCEAN_LEVEL)
    {
        // Force zero snow for underwater cells, clear any residual
        SnowCell outputCell;
        outputCell.snowHeight    = 0.0f;
        outputCell.terrainHeight = myTerrain;
        outputCell.velocityX     = 0.0f;
        outputCell.velocityZ     = 0.0f;
        snowCurrent[idx] = outputCell;
        return;
    }
    float snowChange = 0.0f;

    // ========================================================================
    // ACCUMULATION
    // Only runs when WeatherParticleSystem is actively emitting snow (isSnowing=1).
    // coldFactor: 1.0 at 0 C, 0.0 at +2 C, clamped to 0 above +2 C.
    // The cellTemp check is handled entirely by coldFactor — no extra branch needed.
    // snowfallRate is already pre-scaled by visual snow intensity in C++ side.
    // ========================================================================
    [branch]
    if (push.isSnowing == 1)
    {
        float coldFactor = saturate(1.0f - cellTemp / 2.0f);
        snowChange += push.snowfallRate * push.deltaTime * coldFactor;
    }

    // ========================================================================
    // MELTING
    // Starts at 0 C, scales linearly with temperature.
    // Active snowfall (precipitation) slightly slows melt (insulation effect).
    // ========================================================================
    [branch]
    if (cellTemp > 0.0f && myCell.snowHeight > 0.001f)
    {
        float tempFactor     = cellTemp / 10.0f;
        float actualMeltRate = push.meltRate * tempFactor;

        // Precipitation slows surface melt by 70%
        if (push.isSnowing == 1)
            actualMeltRate *= 0.3f;

        snowChange -= actualMeltRate * push.deltaTime;
    }

    // ========================================================================
    // WRITE OUTPUT
    // ========================================================================
    SnowCell outputCell;
    outputCell.snowHeight    = max(0.0f, myCell.snowHeight + snowChange);
    outputCell.terrainHeight = myTerrain;
    outputCell.velocityX     = 0.0f;
    outputCell.velocityZ     = 0.0f;

    snowCurrent[idx] = outputCell;
}
