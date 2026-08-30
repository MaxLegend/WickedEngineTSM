#pragma once
#include "ShaderInterop.h"

// Resolution of the per-cell FREEZE FIELD (square StructuredBuffer<float>, [0..1]).
// Low-res on purpose: temperature varies smoothly across biomes, so a small field
// bilinearly sampled gives smooth water<->ice boundaries while keeping the CPU cost
// of per-cell ClimateSystem temperature lookups tiny. Shared by sim CS + render PS.
// (Mirrored, guarded, in ShaderInterop_WaterRendering.h — keep the value in sync.)
#ifndef WATER_FREEZE_FIELD_DIM
#define WATER_FREEZE_FIELD_DIM 128
#endif

// ---------------------------------------------------------------------------------------
// RENDER TILE SIZE (cells per side) — the granularity at which the water surface mesh is
// culled. waterSimulationCS marks the tile of every wet cell in the status buffer's
// occupancy bitmask (dword 1..N); WaterRenderer lays its index buffer out tile by tile and
// draws only the tiles that are both occupied and inside the frustum.
//
// Why this size: the mesh is one vertex per SIM CELL (1024x1024 = 2.1M triangles at the
// default grid), and it used to be drawn WHOLE every frame no matter how little water was
// on the map. 64 cells = 64 m at the default cellSize gives 16x16 = 256 tiles: small enough
// that a river only pays for the tiles it actually covers, large enough that the tile list
// stays a handful of merged draw ranges (adjacent tile indices are contiguous in the IB).
// ---------------------------------------------------------------------------------------
#ifndef WATER_RENDER_TILE_CELLS
#define WATER_RENDER_TILE_CELLS 64
#endif

// Water cell data structure (GPU buffer)
struct WaterCell
{
    float waterHeight;     // Height of water column above terrain
    float terrainHeight;   // Terrain elevation at this point
    float velocityX;       // Flow velocity X component
    float velocityZ;       // Flow velocity Z component
    float freeze;          // Actual freeze STATE [0..1] with cooldown (0=liquid, 1=ice).
                           // Lags toward the temperature target (freeze field) over GAME
                           // time, so water flowing into the cold freezes gradually, not
                           // instantly. Reset to 0 when the cell goes dry.
};

// Push constants for water simulation compute shader
struct WaterSimulationPushConstants
{
    uint gridWidth;        // Grid width in cells
    uint gridHeight;       // Grid height in cells
    float cellSize;        // World space size per cell
    float deltaTime;       // Time step for simulation

    float gravity;         // Gravity constant (9.81)
    float damping;         // Flow damping factor (0-1)
    float minWaterDepth;   // Minimum depth to simulate
    uint frameCount;       // Frame counter for time-based effects

    float flowSpeed;       // Flow speed multiplier
    float evaporationRate; // Water evaporation per second
    float pressureMul;
    float inertiaMul;
};
// ---------------------------------------------------------------------------------------
// WATER MODIFICATION BATCH
// Every modification of one frame (brush clicks + every water source) is uploaded as an
// ARRAY and applied by a SINGLE dispatch, which accumulates all of them into the cell
// before writing it back.
//
// Why: the old path issued one dispatch per modification against the same UAV with no
// barrier in between. Each dispatch is an independent read-modify-write of the same cell,
// so two overlapping modifications in one frame could read the same "before" value and the
// last writer would WIN — the second modification overwrote the first instead of adding to
// it (classic lost update). Summing inside one dispatch makes overlap exact and also drops
// the per-modification dispatch cost (a full-grid dispatch each).
// ---------------------------------------------------------------------------------------
#ifndef WATER_MODIFICATION_MAX_BATCH
#define WATER_MODIFICATION_MAX_BATCH 128
#endif

// One queued add/remove (32 bytes, 16-byte aligned).
struct WaterModificationEntry
{
    float3 worldPosition;      // Center of modification (Y unused — the grid is 2D)
    float  amount;             // Metres of water column at the centre (+add / -remove)

    float  radius;             // Radius of effect (smoothstep falloff to 0 at the edge)
    float3 padding;
};

// Push constants for water modification compute shader (48 bytes — the hard cap)
struct WaterModificationPushConstants
{
    uint gridWidth;
    uint gridHeight;
    float cellSize;
    uint modCount;             // entries to read from the batch buffer

    float3 gridOrigin;         // Grid origin in world space
    // SNOWMELT INFLOW (socrep). Metres of water column added to EVERY cell of the grid, on top
    // of the disc-shaped entries above. This is the uniform-model replacement for the old
    // snowMeltToWaterCS: melt used to be a per-cell transfer from a per-cell snow field, and
    // with one global coverage value the honest equivalent is a sheet of meltwater over the
    // whole map, which the simulation then gathers downhill into the basins. Rides in the
    // modification dispatch rather than a pass of its own because that dispatch already owns
    // the "accumulate into the Previous buffer, once, before the sim reads it" slot.
    // 0 = nothing to add (the normal case outside a thaw).
    float uniformAmount;

    // Cells whose GROUND is at or below this world Y are skipped by uniformAmount — they are
    // under the ocean, and a sheet of dynamic water on the sea floor is both invisible and a
    // permanent "the grid has content" latch that would never let the simulation park again.
    // (The archived snowMeltToWaterCS had the same gate hardcoded as `terrainHeight <= 0`.)
    float uniformMinTerrainY;
    float3 padding1;
};
// Constant buffer for water rendering parameters
CBUFFER(WaterRenderParams, CBSLOT_RENDERER_WATER)
{
    float4 shallowWaterColor;   // Color for shallow water
    float4 deepWaterColor;      // Color for deep water

    float waterHeightScale;     // Scale for height visualization
    float colorDepthTransition; // Depth where color transitions
    float waveAmplitude;        // Wave height for animation
    float waveFrequency;        // Wave speed

    uint waterHeightTexture;    // Bindless texture index for height map
    uint waterFlowTexture;      // Bindless texture index for flow map
    uint padding0;
    uint padding1;
};

#ifndef __cplusplus
// HLSL-only helper functions

// Get water cell index from 2D coordinates
uint GetWaterCellIndex(uint x, uint z, uint gridWidth)
{
    return x + z * gridWidth;
}

// Check if coordinates are valid
bool IsValidWaterCoord(uint x, uint z, uint gridWidth, uint gridHeight)
{
    return x < gridWidth && z < gridHeight;
}

#endif // !__cplusplus
