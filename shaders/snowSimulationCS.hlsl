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
    // Uniform wherever it's snowing (isSnowing is globally gated to cold weather by
    // WeatherParticleSystem). Temperature does NOT gate accumulation here — the melt
    // step below is the sole temperature-dependent limiter, so the net per cell
    // (accumulate vs melt) emerges automatically: colder cells gain snow faster than
    // they lose it, warmer cells lose it faster than they gain it. snowfallRate is
    // already pre-scaled by visual snow intensity on the C++ side.
    // ========================================================================
    [branch]
    if (push.isSnowing == 1)
    {
        snowChange += push.snowfallRate * push.deltaTime;
    }

    // ========================================================================
    // MELTING — direct (linear) dependence on temperature.
    //   cellTemp <  0 C : no melt at all → snow is permanent below freezing.
    //   cellTemp >= 0 C : melts; slow near 0 C, fast when hot.
    // tempFactor = BASE at 0 C, +1.0 per DIVISOR degrees
    //   (0 C -> 0.1, 10 C -> 1.1, 20 C -> 2.1) → at +20 melts ~21x faster than at 0.
    // Active snowfall insulates the surface, slowing melt (so near 0 C while snowing
    // accumulation slightly outpaces melt).
    // ========================================================================
    static const float SNOW_MELT_BASE         = 0.1f;   // melt multiplier at 0 C (slow but non-zero)
    static const float SNOW_MELT_TEMP_DIVISOR = 10.0f;  // +1 melt multiplier per 10 C
    [branch]
    if (cellTemp >= 0.0f && myCell.snowHeight > 0.001f)
    {
        float tempFactor     = SNOW_MELT_BASE + cellTemp / SNOW_MELT_TEMP_DIVISOR;
        float actualMeltRate = push.meltRate * tempFactor;

        // Precipitation slows surface melt by 70% (insulation).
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
