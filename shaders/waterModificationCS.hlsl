// ============================================================================
// WATER MODIFICATION COMPUTE SHADER
// Applies water additions/removals to the simulation grid.
//
// BATCHED + ACCUMULATING: one dispatch consumes the whole frame's modification
// list. Each thread owns one cell, sums the contribution of every modification
// that reaches it, and performs ONE read-modify-write.
//
// This is the fix for "a source overwrites the cells around it instead of adding
// to them": the old shader was dispatched once per modification against the same
// UAV with no barrier between dispatches, so two modifications touching the same
// cell in one frame both read the same "before" value and the last write won.
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Water.h"

PUSHCONSTANT(modParams, WaterModificationPushConstants);

// This frame's modification list (add/remove entries, modParams.modCount valid).
StructuredBuffer<WaterModificationEntry> modifications : register(t0);

// Per-cell LOCAL TEMPERATURE °C (low-res field, same buffer the simulation binds as its t2).
// Gates the snowmelt sheet: no meltwater in biomes that are below the melt threshold.
StructuredBuffer<float> waterTemperatureField : register(t1);

// Input/Output: Water state buffer
RWStructuredBuffer<WaterCell> waterBuffer : register(u0);

// Bilinear sample of the temperature field at a grid UV in [0..1].
// MUST stay identical to SampleTemperatureField in waterSimulationCS.hlsl — the gate and the
// freeze target have to agree on what "this cell's temperature" is.
float SampleTemperatureField(float2 uv)
{
    float2 p  = saturate(uv) * (float)(WATER_FREEZE_FIELD_DIM - 1);
    int2   i0 = (int2)floor(p);
    float2 f  = p - (float2)i0;
    int x0 = clamp(i0.x, 0, WATER_FREEZE_FIELD_DIM - 1);
    int z0 = clamp(i0.y, 0, WATER_FREEZE_FIELD_DIM - 1);
    int x1 = min(x0 + 1, WATER_FREEZE_FIELD_DIM - 1);
    int z1 = min(z0 + 1, WATER_FREEZE_FIELD_DIM - 1);
    float a = waterTemperatureField[z0 * WATER_FREEZE_FIELD_DIM + x0];
    float b = waterTemperatureField[z0 * WATER_FREEZE_FIELD_DIM + x1];
    float c = waterTemperatureField[z1 * WATER_FREEZE_FIELD_DIM + x0];
    float d = waterTemperatureField[z1 * WATER_FREEZE_FIELD_DIM + x1];
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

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
    float2 cellWorldXZ;
    cellWorldXZ.x = modParams.gridOrigin.x + DTid.x * modParams.cellSize;
    cellWorldXZ.y = modParams.gridOrigin.z + DTid.y * modParams.cellSize;

    // --- Accumulate every modification that reaches this cell --------------
    float addTotal = 0.0;
    [loop]
    for (uint i = 0; i < modParams.modCount; ++i)
    {
        WaterModificationEntry m = modifications[i];

        float2 delta = cellWorldXZ - float2(m.worldPosition.x, m.worldPosition.z);
        float  dist  = length(delta);
        if (dist >= m.radius)
            continue;

        // Smooth falloff: 1.0 at center, 0.0 at radius
        float falloff = 1.0 - smoothstep(0.0, m.radius, dist);
        addTotal += m.amount * falloff;
    }

    // --- Single read-modify-write ------------------------------------------
    WaterCell cell = waterBuffer[bufferIndex];

    // --- SNOWMELT: uniform sheet over the whole grid ------------------------
    // Added here, inside the same read-modify-write, so melt and brush/source contributions
    // sum exactly like any two discs would. Skipped on ground under the ocean (see
    // uniformMinTerrainY): meltwater on the sea floor is invisible and would latch the
    // simulation's "grid has content" flag forever.
    // Also skipped where the LOCAL temperature is at or below uniformMinTempC: the melt rate is
    // decided from the camera's biome, but the sheet covers the whole map, and a polar biome
    // below zero must not receive meltwater just because the camera stands in a warm one.
    [branch]
    if (modParams.uniformAmount != 0.0 && cell.terrainHeight > modParams.uniformMinTerrainY)
    {
        float2 freezeUV = float2((float)DTid.x / (float)max(modParams.gridWidth  - 1, 1u),
                                 (float)DTid.y / (float)max(modParams.gridHeight - 1, 1u));
        if (SampleTemperatureField(freezeUV) > modParams.uniformMinTempC)
            addTotal += modParams.uniformAmount;
    }

    if (abs(addTotal) < 1e-9)
        return;   // untouched cell — leave the previous frame's state alone

    float oldHeight = cell.waterHeight;

    // ADD to whatever is already in the cell (never a replacement), clamped to non-negative.
    cell.waterHeight = max(0.0, oldHeight + addTotal);

    // Freshly ADDED water is liquid (freeze 0) — dilute the existing freeze by mass
    // ratio so new water poured onto/into ice does NOT appear instantly frozen.
    // (Removal leaves the freeze fraction unchanged.)
    if (addTotal > 0.0 && cell.waterHeight > 1e-6)
        cell.freeze *= oldHeight / cell.waterHeight;

    waterBuffer[bufferIndex] = cell;
}
