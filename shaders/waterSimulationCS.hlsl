// Water simulation compute shader - GPU-based flow simulation
// Uses simplified shallow water equations with proper inflow/outflow

#include "globals.hlsli"
#include "ShaderInterop_Water.h"

// Push constants from CPU
PUSHCONSTANT(push, WaterSimulationPushConstants);

// Input/Output buffers (ping-pong)
StructuredBuffer<WaterCell> waterPrevious : register(t0);      // Previous frame state (read-only)
StructuredBuffer<float> terrainHeights : register(t1);          // Terrain height map (read-only)
StructuredBuffer<float> waterTemperatureField : register(t2); // Per-cell TEMPERATURE °C (low-res, read-only)
RWStructuredBuffer<WaterCell> waterCurrent : register(u0);     // Current frame state (write)
// Any-water flag (bit0), cleared by the CPU each frame. Feeds the dry-out detector that
// re-latches WaterSystemGPU::m_hasContent to false so a fully-drained grid stops simulating.
RWByteAddressBuffer waterStatus : register(u1);

// ---- Per-cell temperature (drives the freeze target) -----------------------
// Bilinear sample of the low-res temperature field (°C) at a grid UV in [0..1].
// (The same field is consumed by the ocean PS with its own freeze threshold.)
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

// 1 = liquid (free flow), 0 = solid ice (no outflow). Partial freeze slows flow.
float FreezeOutflowScale(float freeze)
{
    return saturate(1.0 - (freeze - 0.4) / 0.4); // full flow <=0.4, locked >=0.8
}

// Freeze/thaw COOLDOWN rates (freeze units per unit of push.deltaTime, which is already
// game-time-scaled by CalendarSystem). Water entering the cold ramps toward the local
// temperature target instead of snapping — so it freezes gradually over ~game-minutes.
// Tunable: larger = faster. (~1/rate "normalised seconds" to fully freeze/thaw.)
static const float ICE_FREEZE_RATE = 0.05; // ~20s @ default time scale to fully freeze
static const float ICE_THAW_RATE   = 0.03; // thawing is slower than freezing

// Grid cell -> freeze-field UV
float2 CellFreezeUV(int x, int z)
{
    return float2((float)x / (float)max(push.gridWidth  - 1, 1u),
                  (float)z / (float)max(push.gridHeight - 1, 1u));
}

// Neighbor offsets (8-connected grid: Right, Left, Down, Up + Diagonals)
static const int2 neighborOffsets[8] = {
    int2(1, 0),   // Right (+X)
    int2(-1, 0),  // Left (-X)
    int2(0, 1),   // Down (+Z)
    int2(0, -1),  // Up (-Z)
    int2(1, 1),   // Down-Right
    int2(1, -1),  // Up-Right
    int2(-1, 1),  // Down-Left
    int2(-1, -1)  // Up-Left
};

// Get cell index with bounds checking, returns -1 if out of bounds
int GetCellIndex(int x, int z)
{
    if (x < 0 || x >= (int)push.gridWidth || z < 0 || z >= (int)push.gridHeight)
        return -1;
    return x + z * push.gridWidth;
}

// =============================================================================
// CRITICAL FIX: Helper to get terrain height from SEPARATE BUFFER
// This allows terrain modifications to take effect immediately
// =============================================================================
float GetTerrainHeight(int idx)
{
    return terrainHeights[idx];
}

float GetTerrainHeightAt(int x, int z)
{
    int idx = GetCellIndex(x, z);
    if (idx < 0) return 0.0f;
    return terrainHeights[idx];
}

// Calculate how much water flows from source cell to a neighbor at given offset
// Returns positive value = water flows OUT from source
// MODIFIED: Now uses terrain height from separate buffer
float CalculateFlowToNeighbor(
    WaterCell sourceCell,
    float sourceTerrain,      // ADDED: terrain height from buffer
    WaterCell neighborCell,
    float neighborTerrain,    // ADDED: terrain height from buffer
    float dt,
    int2 direction)
{
    // FIXED: Use terrain heights from separate buffer, not from WaterCell
    float sourceLevel = sourceTerrain + sourceCell.waterHeight;
    float neighborLevel = neighborTerrain + neighborCell.waterHeight;
    float heightDiff = sourceLevel - neighborLevel;

    // --- IMPROVEMENT 1: INERTIA (Momentum) ---
    // Calculate how much the water is already moving in this direction.
    // We project the current velocity vector onto the direction of this neighbor.
    float2 currentVelocity = float2(sourceCell.velocityX, sourceCell.velocityZ);
    float2 dirVector = normalize(float2(direction.x, direction.y));

    // Dot product gives us the speed in the direction of the neighbor
    float inertia = dot(currentVelocity, dirVector);

    // Add inertia to the "pressure".
    // If water moves towards neighbor, it acts like extra height/pressure.
    float effectivePressure = heightDiff + (inertia * push.inertiaMul);

    // Only flow if there is effective pressure (either from height or momentum)
    if (effectivePressure <= 0.0f)
        return 0.0f;

    // --- HYDROSTATIC PRESSURE (with cap to avoid spiky artifacts) ---
    float clampedWaterHeight = min(sourceCell.waterHeight, 5.0f); // Prevent excessive pressure in deep pools
    float pressureFactor = 1.0f + (clampedWaterHeight * push.pressureMul);

    // Calculate flow rate using the boosted effective pressure
    float flowRate = effectivePressure * push.flowSpeed * pressureFactor * dt;

    // Apply damping (base viscosity)
    flowRate *= (1.0f - push.damping);

    // Limit flow (Prevent exploding simulation)
    // With 8 neighbors, max safe outflow per neighbor is ~12.5%
    flowRate = min(flowRate, sourceCell.waterHeight * 0.125f);

    return flowRate;
}

// Main compute shader entry point
[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    const int x = (int)DTid.x;
    const int z = (int)DTid.y;

    if (x >= (int)push.gridWidth || z >= (int)push.gridHeight)
        return;
    const uint idx = x + z * push.gridWidth;

    WaterCell myCell = waterPrevious[idx];

    // FIXED: Read terrain height from SEPARATE BUFFER (not from WaterCell)
    float myTerrain = GetTerrainHeight(idx);
    float myLevel = myTerrain + myCell.waterHeight;

    // Per-cell freeze STATE (with cooldown) gates flow: frozen water is locked (no
    // outflow), so it neither "breathes" nor spreads. Fresh water flowing into the cold
    // starts liquid (freeze≈0) and ramps up over game-time (see STEP 6) — gradual, not
    // instant. Gating uses the stored (previous-frame) state.
    float myFreezeScale = FreezeOutflowScale(myCell.freeze);

    // ========================================================================
    // STEP 1: CALCULATE TOTAL OUTFLOW
    // ========================================================================

    float totalOutflow = 0.0f;
    float outflow[8] = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
    float2 flowDirection = float2(0, 0);

    if (myCell.waterHeight > push.minWaterDepth)
    {
        // Find lowest neighbor (Steepest Descent Logic)
        float minNeighborLevel = myLevel;
        [unroll]
        for (int dir = 0; dir < 8; ++dir)
        {
            int2 neighborPos = int2(x, z) + neighborOffsets[dir];
            int neighborIdx = GetCellIndex(neighborPos.x, neighborPos.y);
            if (neighborIdx >= 0)
            {
                WaterCell n = waterPrevious[neighborIdx];
                float nTerrain = GetTerrainHeight(neighborIdx);  // FIXED
                float nLevel = nTerrain + n.waterHeight;
                if (nLevel < minNeighborLevel) minNeighborLevel = nLevel;
            }
        }

        [unroll]
        for (int dir = 0; dir < 8; ++dir)
        {
            int2 neighborPos = int2(x, z) + neighborOffsets[dir];
            int neighborIdx = GetCellIndex(neighborPos.x, neighborPos.y);

            if (neighborIdx >= 0)
            {
                WaterCell neighbor = waterPrevious[neighborIdx];
                float neighborTerrain = GetTerrainHeight(neighborIdx);  // FIXED
                float neighborLevel = neighborTerrain + neighbor.waterHeight;

                // Flow condition: Must be lowest neighbor OR have strong inertia pushing it there.
                if (neighborLevel <= minNeighborLevel + 0.0001f)
                {
                    // FIXED: Pass terrain heights as separate parameters
                    outflow[dir] = CalculateFlowToNeighbor(
                        myCell, myTerrain,
                        neighbor, neighborTerrain,
                        push.deltaTime, neighborOffsets[dir]);
                }
                else
                {
                    outflow[dir] = 0.0f;
                }

                totalOutflow += outflow[dir];
                flowDirection += float2(neighborOffsets[dir]) * outflow[dir];
            }
        }

        if (totalOutflow > myCell.waterHeight)
        {
            float scale = myCell.waterHeight / totalOutflow;
            [unroll]
            for (int dir = 0; dir < 8; ++dir) outflow[dir] *= scale;
            totalOutflow = myCell.waterHeight;
            flowDirection *= scale;
        }
    }

    // Frozen cells release no water (locked ice); partial freeze slows outflow.
    totalOutflow  *= myFreezeScale;
    flowDirection *= myFreezeScale;

    // ========================================================================
    // STEP 2: CALCULATE TOTAL INFLOW
    // ========================================================================

    float totalInflow = 0.0f;
    float inflowFreezeAccum = 0.0f; // sum(inflow_i * neighbor.freeze_i) — freeze carried by inflow
    [unroll]
    for (int dir = 0; dir < 8; ++dir)
    {
        int2 neighborPos = int2(x, z) + neighborOffsets[dir];
        int neighborIdx = GetCellIndex(neighborPos.x, neighborPos.y);

        if (neighborIdx >= 0)
        {
            WaterCell neighbor = waterPrevious[neighborIdx];
            float neighborTerrain = GetTerrainHeight(neighborIdx);  // FIXED

            if (neighbor.waterHeight > push.minWaterDepth)
            {
                // Neighbor Steepest Descent Check
                float neighborMinLevel = neighborTerrain + neighbor.waterHeight;
                [unroll]
                for (int checkDir = 0; checkDir < 8; ++checkDir)
                {
                    int2 nnPos = neighborPos + neighborOffsets[checkDir];
                    int nnIdx = GetCellIndex(nnPos.x, nnPos.y);
                    if (nnIdx >= 0)
                    {
                        WaterCell nn = waterPrevious[nnIdx];
                        float nnTerrain = GetTerrainHeight(nnIdx);  // FIXED
                        float nnLevel = nnTerrain + nn.waterHeight;
                        if (nnLevel < neighborMinLevel) neighborMinLevel = nnLevel;
                    }
                }

                if (myLevel > neighborMinLevel + 0.0001f) continue;

                // Pass REVERSE direction (neighbor to me) for inertia calculation
                // FIXED: Pass terrain heights as separate parameters
                float inflowFromNeighbor = CalculateFlowToNeighbor(
                    neighbor, neighborTerrain,
                    myCell, myTerrain,
                    push.deltaTime, -neighborOffsets[dir]);

                float neighborTotalOutflow = 0.0f;
                [unroll]
                for (int ndir = 0; ndir < 8; ++ndir)
                {
                    int2 nnPos = neighborPos + neighborOffsets[ndir];
                    int nnIdx = GetCellIndex(nnPos.x, nnPos.y);
                    if (nnIdx >= 0)
                    {
                        WaterCell nn = waterPrevious[nnIdx];
                        float nnTerrain = GetTerrainHeight(nnIdx);  // FIXED
                        float nnLevel = nnTerrain + nn.waterHeight;
                        if (nnLevel <= neighborMinLevel + 0.0001f)
                        {
                            neighborTotalOutflow += CalculateFlowToNeighbor(
                                neighbor, neighborTerrain,
                                nn, nnTerrain,
                                push.deltaTime, neighborOffsets[ndir]);
                        }
                    }
                }

                if (neighborTotalOutflow > neighbor.waterHeight && neighborTotalOutflow > 0.0f)
                {
                    inflowFromNeighbor *= (neighbor.waterHeight / neighborTotalOutflow);
                }

                // A frozen neighbour gives no water — gate inflow by the giver's freeze state.
                inflowFromNeighbor *= FreezeOutflowScale(neighbor.freeze);

                totalInflow       += inflowFromNeighbor;
                inflowFreezeAccum += inflowFromNeighbor * neighbor.freeze; // carries giver's freeze
            }
        }
    }

    // ========================================================================
    // STEP 3 & 4: UPDATE HEIGHT
    // ========================================================================

    float newWaterHeight = myCell.waterHeight - totalOutflow + totalInflow;

    if (push.evaporationRate > 0.0f && newWaterHeight > 0.0f)
    {
        // Ice does not evaporate — scale evaporation to 0 as the cell freezes.
        float evaporation = push.evaporationRate * push.deltaTime * (1.0f - saturate(myCell.freeze));
        newWaterHeight = max(0.0f, newWaterHeight - evaporation);
    }
 // STEP 3.5: OCEAN DRAIN
    // Water whose absolute surface level (terrain + water) reaches ocean (Y=0)
    // drains rapidly — visually flows into the sea.
    static const float OCEAN_LEVEL = 0.0f;
    float surfaceLevel = myTerrain + newWaterHeight;
    if (newWaterHeight > push.minWaterDepth && surfaceLevel <= OCEAN_LEVEL)
    {
        // Drain faster the deeper below sea level the surface is.
        // Frozen cells do not drain (locked ice) — scale by the freeze outflow factor.
        float drainDepth = OCEAN_LEVEL - surfaceLevel; // >= 0
        float drainRate = push.gravity * push.deltaTime * (0.5f + drainDepth * 0.4f) * myFreezeScale;
        newWaterHeight = max(0.0f, newWaterHeight - drainRate);
    }
    // ========================================================================
    // STEP 5: UPDATE VELOCITY (with Adaptive Friction)
    // ========================================================================

    float2 netFlow = flowDirection;
    float2 newVelocity = netFlow * 10.0f; // Scale factor to convert flow volume to velocity units

    // --- IMPROVEMENT 2: DEPTH-BASED FRICTION ---
    float depthFriction = 0.15f / (newWaterHeight + 1.0f);
    depthFriction = clamp(depthFriction, 0.01f, 0.5f);

    float2 smoothedVelocity;
    smoothedVelocity.x = lerp(myCell.velocityX, newVelocity.x, depthFriction);
    smoothedVelocity.y = lerp(myCell.velocityZ, newVelocity.y, depthFriction);

    // ========================================================================
    // STEP 6: WRITE OUTPUT
    // ========================================================================

    WaterCell outputCell;
    outputCell.waterHeight = max(0.0f, newWaterHeight);
    // FIXED: Write current terrain height from buffer (for consistency/debugging)
    // This keeps WaterCell.terrainHeight in sync but simulation uses buffer
    outputCell.terrainHeight = myTerrain;
    outputCell.velocityX = smoothedVelocity.x;
    outputCell.velocityZ = smoothedVelocity.y;

    // ========================================================================
    // STEP 7: FREEZE — advect (mix by mass) then ramp toward temperature target.
    // ------------------------------------------------------------------------
    // 1) Mass-weighted mix: water that STAYED keeps its freeze; INFLOW carries the
    //    donors' freeze. So fresh liquid water (freeze≈0) flowing/poured into ice
    //    DILUTES it instead of inheriting freeze=1 — new water is never instantly
    //    frozen. Dry cells hold no ice (freeze=0).
    // 2) Cooldown: the mixed freeze ramps toward the local target over GAME time,
    //    so it then re-freezes (or thaws) gradually, not instantly.
    // ========================================================================
    float keptWater  = max(myCell.waterHeight - totalOutflow, 0.0f);
    float massFreeze = myCell.freeze;
    if (outputCell.waterHeight > 1e-6f)
        massFreeze = saturate((keptWater * myCell.freeze + inflowFreezeAccum) / outputCell.waterHeight);

    float newFreeze = 0.0f;
    if (outputCell.waterHeight > push.minWaterDepth)
    {
        // Dynamic (fresh) water freezes at 0°C: target = saturate((0 - T)/2).
        float T      = SampleTemperatureField(CellFreezeUV(x, z));
        float target = saturate((0.0f - T) / 2.0f);
        float rate   = (target > massFreeze) ? ICE_FREEZE_RATE : ICE_THAW_RATE;
        float step   = rate * push.deltaTime;                 // deltaTime is game-time-scaled
        newFreeze = saturate(massFreeze + clamp(target - massFreeze, -step, step));
    }
    outputCell.freeze = newFreeze;

    waterCurrent[idx] = outputCell;

    // Dry-out detector + render-tile occupancy. The 0.5mm floor sits BELOW the render PS's
    // 1mm dry-cell discard, so a cell counted wet here is at most invisible — neither the
    // flag nor a tile bit can read 0 while water is still on screen.
    //
    // LOAD-THEN-ATOMIC: the bit is written by the first wet cell that finds it clear; every
    // later cell of the same tile reads it already set and skips the atomic. Without this a
    // flooded grid issued one atomic per wet cell (up to a million per frame) against the
    // same handful of dwords — the whole point of the bitmask is to be nearly free.
    if (outputCell.waterHeight > 0.0005f)
    {
        if ((waterStatus.Load(0) & 1u) == 0u)
            waterStatus.InterlockedOr(0, 1u);

        // dword 0 = any-water flag, dwords 1.. = the tile occupancy bitmask (row-major,
        // tilesX derived from the grid width exactly as WaterSystemGPU does on the CPU).
        const uint tilesX  = (push.gridWidth + WATER_RENDER_TILE_CELLS - 1u) / WATER_RENDER_TILE_CELLS;
        const uint tileIdx = ((uint)z / WATER_RENDER_TILE_CELLS) * tilesX
                           + ((uint)x / WATER_RENDER_TILE_CELLS);
        const uint byteOff = 4u + (tileIdx >> 5u) * 4u;
        const uint tileBit = 1u << (tileIdx & 31u);
        if ((waterStatus.Load(byteOff) & tileBit) == 0u)
            waterStatus.InterlockedOr(byteOff, tileBit);
    }
}
