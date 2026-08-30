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
    [branch]
    if (modParams.uniformAmount != 0.0 && cell.terrainHeight > modParams.uniformMinTerrainY)
    {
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
