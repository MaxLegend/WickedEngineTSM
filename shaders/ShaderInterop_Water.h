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

// ---------------------------------------------------------------------------------------
// STATUS BUFFER LAYOUT (the raw UAV bound as u1 of waterSimulationCS)
// ---------------------------------------------------------------------------------------
// One buffer carries everything the CPU needs to know about a frame of simulation, and it
// travels back through ONE readback ring (kStatusRing deep) so nothing ever stalls:
//
//   dword 0                       any-water flag (bit0) — the dry-out detector
//   dword 1 .. (1+maskDwords-1)   render-tile occupancy bitmask (one bit per tile)
//   after the mask                LIVE SIMULATION COUNTERS (the water profiler panel)
//
// The counters were APPENDED AFTER the mask rather than inserted before it on purpose: the
// mask keeps the dword it always had, so a stale waterSimulationCS.cso (engine shaders not
// recompiled yet) still writes occupancy where the CPU reads it. The failure mode is then
// "the profiler shows zeros", not "the tile cull reads the wrong bits and the water becomes
// invisible". The counter base depends on the grid size, so BOTH sides compute it with
// WATER_STATUS_COUNTER_BASE — never with a literal.
//
// The counters are wave-reduced in the sim CS (one atomic per wave, not per cell), so they
// cost a handful of lane ops next to the ~70 structured-buffer loads a wet cell already
// pays for its two 8-neighbour loops. That is why they are ALWAYS on: gating them would
// need a push-constant bit the 48-byte budget of WaterSimulationPushConstants has no room
// for, and would buy nothing measurable.
// ---------------------------------------------------------------------------------------
#define WATER_STATUS_ANYWATER      0   // bit0: at least one cell above WATER_WET_EPSILON
#define WATER_STATUS_TILEMASK      1   // first dword of the render-tile occupancy bitmask

// Tiles per axis and the dword count of the bitmask, from the grid dimensions.
#define WATER_STATUS_TILES_X(gw)      (((gw) + WATER_RENDER_TILE_CELLS - 1u) / WATER_RENDER_TILE_CELLS)
#define WATER_STATUS_TILES_Z(gh)      (((gh) + WATER_RENDER_TILE_CELLS - 1u) / WATER_RENDER_TILE_CELLS)
#define WATER_STATUS_MASK_DWORDS(gw, gh) \
    ((WATER_STATUS_TILES_X(gw) * WATER_STATUS_TILES_Z(gh) + 31u) / 32u)
// First dword of the counter block for a grid of (gw x gh) cells.
#define WATER_STATUS_COUNTER_BASE(gw, gh) \
    (WATER_STATUS_TILEMASK + WATER_STATUS_MASK_DWORDS(gw, gh))

// Counter slots, RELATIVE to a bank (see below).
#define WATER_CNT_WET_CELLS      0   // cells holding water at all (> WATER_WET_EPSILON)
#define WATER_CNT_FLOW_CELLS     1   // cells above minWaterDepth = cells that RUN the solver
#define WATER_CNT_MOVING_CELLS   2   // wet cells with |velocity| above WATER_MOVING_EPSILON
#define WATER_CNT_FROZEN_CELLS   3   // wet cells with freeze > 0.5 (locked ice)
#define WATER_CNT_DEPTH_CM_SUM   4   // sum of the water column over wet cells, in CENTIMETRES
#define WATER_CNT_MAX_DEPTH_MM   5   // deepest cell, in MILLIMETRES (InterlockedMax)
// Fastest cell of the frame, as |velocity| * 1000 (InterlockedMax). Added because the RENDER
// side now keys the flow ripples on this very quantity (waterFlowStillSpeed/FullSpeed in
// ShaderInterop_WaterRendering.h) and there was no way to see it: the velocity written by
// waterSimulationCS STEP 5 is "net outflow of one step, x10", not metres per second, so its
// useful range depends on dt, the time scale and the terrain slope and cannot be guessed.
// This is the number to read off the SIM PROFILER and set those two thresholds from.
#define WATER_CNT_MAX_VEL_MILLI  6
// Sum of |velocity| x1000 over WET cells, so the CPU can report a MEAN alongside the maximum.
// The max alone turned out to be a poor tuning reference: it is owned by the handful of cells
// directly under a strong source, where the solver's 0.125*depth outflow clamp puts the
// velocity two orders of magnitude above anything the rest of the body sees. The ripple
// thresholds have to be set against what the BULK of the water is doing, i.e. the mean.
#define WATER_CNT_VEL_SUM_MILLI  7
#define WATER_CNT_SLOTS          8

// BANKING. Even wave-reduced, a flooded 1024^2 grid still issues one atomic per wave per
// counter — ~32k waves x 6 counters, ALL of them hitting the same six dwords, i.e. the same
// cache line, i.e. fully serialised in the L2. That is hundreds of microseconds of pure
// diagnostics. Each group therefore picks one of WATER_STATUS_COUNTER_BANKS replicas by its
// group id and the CPU sums (or maxes) the banks after the readback: same numbers, ~16x less
// same-address contention, 16 x 6 x 4 = 384 B of buffer. Bank-major layout:
//     counterBase + bank * WATER_CNT_SLOTS + slot
#define WATER_STATUS_COUNTER_BANKS  16
#define WATER_STATUS_COUNTER_DWORDS (WATER_STATUS_COUNTER_BANKS * WATER_CNT_SLOTS)

// Threshold a cell must exceed to be counted "wet" by the detector/counters/tile mask.
// Deliberately BELOW the render PS's dry-cell discard, so a cell counted wet here is at
// worst invisible — the flag can never read 0 while water is still on screen.
#define WATER_WET_EPSILON     0.0005f
// |velocity| (the true magnitude, not |vx|+|vz|) above which a wet cell counts as "moving"
// (profiler only). Lowered 0.01 -> 0.001 and moved onto length() when the RENDERER started
// keying its flow ripples on the same quantity: velocity here is the net outflow of ONE step
// times 10, so a gentle river only reaches a few thousandths and the old threshold reported
// "moving 0" for water that was visibly running. It now means roughly "cells that get flow
// ripples at the shipped waterFlowStillSpeed", which is what makes the counter worth reading.
#define WATER_MOVING_EPSILON  0.001f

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
    // COHESION HEAD, metres. Took over the slot of `frameCount`, which no shader had ever read
    // (the 48-byte push-constant budget is full — 12 slots, all of them now live).
    //
    // A penalty added to the surface level of a DRY neighbour when the solver CHOOSES where to
    // send water. It does not enter the flow equation at all, only the steepest-descent
    // selection, so it can never invent pressure or break mass conservation.
    //
    // Why it exists: at these cell sizes (16 m on a 1024 grid over a 4 km map) plain steepest
    // descent prefers flat DRY ground over a neighbouring channel, because a dry cell's surface
    // IS its terrain while a wet one's is terrain + depth. Real water does the opposite — it
    // follows the wet path — so a river spread into a field of unconnected puddles instead of
    // cutting one bed. With the penalty a dry cell only wins if it is lower than the wet
    // candidate by MORE than this head, which reads exactly as a bank height: an existing
    // channel keeps the flow until it is `cohesionHead` deep and then spills, while a genuine
    // drop (a cliff, a gully) still takes the water at once.
    // 0 = the old behaviour (dry and wet neighbours compete on raw level).
    float cohesionHead;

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

    // LOCAL-TEMPERATURE GATE for uniformAmount (socrep). The sheet is only added to cells whose
    // local temperature (bilinear sample of the freeze field = ClimateSystem::GetTemperatureAt,
    // °C) is ABOVE this value. Without it the melt rate — which is decided from the temperature
    // at the CAMERA's biome — flooded every biome on the map, including the ones that sit below
    // zero. Pass a very low value (-1000) to disable the gate.
    // Took the first slot of the former float3 padding1 (the 48-byte budget is unchanged).
    float uniformMinTempC;
    float2 padding1;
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
