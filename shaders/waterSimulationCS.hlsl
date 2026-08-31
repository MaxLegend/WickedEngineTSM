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

// =============================================================================
// COHESION — "water follows water" (see push.cohesionHead in ShaderInterop_Water.h)
// -----------------------------------------------------------------------------
// The level a cell is judged by when the solver CHOOSES where water goes. It is the real
// surface level plus a penalty for being DRY, and it is used ONLY for selection — every flow
// magnitude below is still computed from the true levels, so nothing is added to or removed
// from the water column by this.
//
// Without it, steepest descent compares a dry cell's TERRAIN against a wet cell's
// TERRAIN + DEPTH, so on flat ground the dry cell always wins and a stream spreads sideways
// into disconnected puddles instead of deepening the channel it already has. With it, a dry
// cell must be lower than the best wet candidate by more than cohesionHead to take the water:
// the flow stays in the wet path until that path is cohesionHead deep (then it spills, exactly
// as a channel overtops its bank), while a real drop still wins immediately.
//
// CONTRACT: this function must be used at EVERY selection site — the outflow search in STEP 1
// and BOTH re-derivations of a neighbour's decision in STEP 2. The inflow pass reconstructs
// what its neighbour decided; if the two disagree about which cells are eligible, water is
// created or destroyed.
// -----------------------------------------------------------------------------
// A cell holding less than this is "dry" for cohesion purposes. Matched to WATER_WET_EPSILON
// (0.5 mm) so a cell the occupancy mask already counts as wet counts as wet here too.
static const float COHESION_WET_EPSILON = WATER_WET_EPSILON;

float SelectionLevel(float terrainH, float waterH)
{
    return terrainH + waterH + ((waterH > COHESION_WET_EPSILON) ? 0.0f : push.cohesionHead);
}

float SelectionLevelAt(int idx, float waterH)
{
    return SelectionLevel(terrainHeights[idx], waterH);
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
// Gid is used only by the live counter block at the very bottom (bank selection).
[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID, uint3 Gid : SV_GroupID)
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
        // Find lowest neighbor (Steepest Descent Logic) — on SELECTION levels, so a dry
        // neighbour has to beat the wet ones by push.cohesionHead to be picked. The source cell
        // is wet by the guard above, so its own selection level is just myLevel.
        float minNeighborLevel = myLevel;
        [unroll]
        for (int dir = 0; dir < 8; ++dir)
        {
            int2 neighborPos = int2(x, z) + neighborOffsets[dir];
            int neighborIdx = GetCellIndex(neighborPos.x, neighborPos.y);
            if (neighborIdx >= 0)
            {
                WaterCell n = waterPrevious[neighborIdx];
                float nSel = SelectionLevelAt(neighborIdx, n.waterHeight);
                if (nSel < minNeighborLevel) minNeighborLevel = nSel;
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
                // SELECTION level for the eligibility test; the flow magnitude below still uses
                // the TRUE levels inside CalculateFlowToNeighbor.
                float neighborLevel = SelectionLevel(neighborTerrain, neighbor.waterHeight);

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
                // Neighbor Steepest Descent Check — must mirror STEP 1 EXACTLY, cohesion
                // included: this pass re-derives the decision the neighbour made about me, and
                // if the two passes disagree on eligibility water is created or lost.
                float neighborMinLevel = neighborTerrain + neighbor.waterHeight;
                [unroll]
                for (int checkDir = 0; checkDir < 8; ++checkDir)
                {
                    int2 nnPos = neighborPos + neighborOffsets[checkDir];
                    int nnIdx = GetCellIndex(nnPos.x, nnPos.y);
                    if (nnIdx >= 0)
                    {
                        WaterCell nn = waterPrevious[nnIdx];
                        float nnSel = SelectionLevelAt(nnIdx, nn.waterHeight);
                        if (nnSel < neighborMinLevel) neighborMinLevel = nnSel;
                    }
                }

                // MY selection level, not my raw one: while I am still dry I carry the same
                // cohesion penalty every other candidate carries, which is precisely what makes
                // the neighbour keep its water in the wet channel instead of handing it to me.
                const float mySelLevel = SelectionLevel(myTerrain, myCell.waterHeight);
                if (mySelLevel > neighborMinLevel + 0.0001f) continue;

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
                        // Same selection rule again (third and last site) — the neighbour's
                        // total outflow must be summed over exactly the cells STEP 1 would have
                        // sent water to, or the fair-share scaling below is computed against the
                        // wrong denominator.
                        float nnSel = SelectionLevel(nnTerrain, nn.waterHeight);
                        if (nnSel <= neighborMinLevel + 0.0001f)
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

    // ========================================================================
    // STEP 8: STATUS — dry-out flag, render-tile occupancy, live counters
    // ========================================================================
    const bool wet = outputCell.waterHeight > WATER_WET_EPSILON;

    // Dry-out detector + render-tile occupancy. The 0.5mm floor sits BELOW the render PS's
    // 1mm dry-cell discard, so a cell counted wet here is at most invisible — neither the
    // flag nor a tile bit can read 0 while water is still on screen.
    //
    // LOAD-THEN-ATOMIC: the bit is written by the first wet cell that finds it clear; every
    // later cell of the same tile reads it already set and skips the atomic. Without this a
    // flooded grid issued one atomic per wet cell (up to a million per frame) against the
    // same handful of dwords — the whole point of the bitmask is to be nearly free.
    if (wet)
    {
        if ((waterStatus.Load(WATER_STATUS_ANYWATER * 4u) & 1u) == 0u)
            waterStatus.InterlockedOr(WATER_STATUS_ANYWATER * 4u, 1u);

        // The tile occupancy bitmask (row-major, tilesX derived from the grid width exactly
        // as WaterSystemGPU does on the CPU).
        const uint tilesX  = WATER_STATUS_TILES_X(push.gridWidth);
        const uint tileIdx = ((uint)z / WATER_RENDER_TILE_CELLS) * tilesX
                           + ((uint)x / WATER_RENDER_TILE_CELLS);
        const uint byteOff = (WATER_STATUS_TILEMASK + (tileIdx >> 5u)) * 4u;
        const uint tileBit = 1u << (tileIdx & 31u);
        if ((waterStatus.Load(byteOff) & tileBit) == 0u)
            waterStatus.InterlockedOr(byteOff, tileBit);
    }

    // ---- LIVE SIMULATION COUNTERS (WATER debug panel → SIM PROFILER) --------------------
    // WAVE-REDUCED, not per cell: each lane contributes to a wave-wide sum/count and only
    // the first lane of the wave issues the atomic. On a 1024^2 grid that is one atomic per
    // wave (~32k at wave32) instead of up to a million per counter — and those are then
    // spread over WATER_STATUS_COUNTER_BANKS replicas so they do not all serialise on one
    // cache line. Next to the ~70 structured-buffer loads a wet cell already pays for its
    // two 8-neighbour loops, this is noise; that is why it is always on and never gated.
    //
    // Wave intrinsics operate on the ACTIVE lanes only, which is exactly what is wanted
    // here: the out-of-bounds threads returned at the top of main() and must not be counted.
    // (A groupshared reduction could not be used for the same reason — the early return
    // would leave those lanes out of GroupMemoryBarrierWithGroupSync.)
    // Velocity MAGNITUDE, computed once: it drives both the "moving" classification and the
    // max-velocity readout below, and the render side gates its flow ripples on this same
    // quantity — the three used to disagree (the count was on |vx|+|vz|, up to 1.41x larger).
    const float velMag = length(float2(outputCell.velocityX, outputCell.velocityZ));

    const bool flowing = outputCell.waterHeight > push.minWaterDepth;
    const bool moving  = wet && velMag > WATER_MOVING_EPSILON;
    const bool frozen  = wet && (outputCell.freeze > 0.5f);

    const uint  nWet    = WaveActiveCountBits(wet);
    const uint  nFlow   = WaveActiveCountBits(flowing);
    const uint  nMoving = WaveActiveCountBits(moving);
    const uint  nFrozen = WaveActiveCountBits(frozen);
    // Depth is summed in CENTIMETRES so a uint accumulator survives a fully flooded grid:
    // 1M cells would need a MEAN depth above ~42 m to wrap, which the sim never reaches
    // (and a wrap would only misreport the volume readout, never the simulation).
    const uint  sumCm   = (uint)WaveActiveSum(wet ? (outputCell.waterHeight * 100.0f) : 0.0f);
    const uint  maxMm   = WaveActiveMax(wet ? (uint)(outputCell.waterHeight * 1000.0f) : 0u);
    // Fastest cell of the wave, |velocity| x1000. The render side gates its flow ripples on
    // this same magnitude, and its scale is not guessable from first principles (it is the
    // net outflow of ONE step times 10 — so it moves with dt, the calendar time scale and the
    // slope). Reported so the two ripple thresholds can be set from an observed number
    // instead of by trial and error. x1000 keeps useful resolution: a gentle river runs a few
    // thousandths of a unit, i.e. single-digit counts here.
    const uint  maxVel  = WaveActiveMax(wet ? (uint)(velMag * 1000.0f) : 0u);
    // Sum over wet cells → the CPU divides by wetCells for a MEAN. Needed because the maximum
    // is owned by the few cells under a source (the 0.125*depth outflow clamp puts them two
    // orders of magnitude above the body of the water), and the ripple thresholds have to be
    // set against what most of the surface is doing. Milli-units in a uint: a fully flooded
    // 1M-cell grid would need a mean above ~4200 to wrap, which the solver cannot reach.
    const uint  sumVel  = (uint)WaveActiveSum(wet ? (velMag * 1000.0f) : 0.0f);

    if (WaveIsFirstLane())
    {
        // Counters live AFTER the tile bitmask, whose size follows the grid — see the layout
        // block in ShaderInterop_Water.h for why they were appended instead of prepended, and
        // why each group writes into one of WATER_STATUS_COUNTER_BANKS replicas (contention).
        const uint bank  = (Gid.x + Gid.y) & (WATER_STATUS_COUNTER_BANKS - 1u);
        const uint cbase = (WATER_STATUS_COUNTER_BASE(push.gridWidth, push.gridHeight)
                            + bank * WATER_CNT_SLOTS) * 4u;
        if (nWet    > 0u) waterStatus.InterlockedAdd(cbase + WATER_CNT_WET_CELLS    * 4u, nWet);
        if (nFlow   > 0u) waterStatus.InterlockedAdd(cbase + WATER_CNT_FLOW_CELLS   * 4u, nFlow);
        if (nMoving > 0u) waterStatus.InterlockedAdd(cbase + WATER_CNT_MOVING_CELLS * 4u, nMoving);
        if (nFrozen > 0u) waterStatus.InterlockedAdd(cbase + WATER_CNT_FROZEN_CELLS * 4u, nFrozen);
        if (sumCm   > 0u) waterStatus.InterlockedAdd(cbase + WATER_CNT_DEPTH_CM_SUM * 4u, sumCm);
        if (maxMm   > 0u) waterStatus.InterlockedMax(cbase + WATER_CNT_MAX_DEPTH_MM * 4u, maxMm);
        if (maxVel  > 0u) waterStatus.InterlockedMax(cbase + WATER_CNT_MAX_VEL_MILLI * 4u, maxVel);
        if (sumVel  > 0u) waterStatus.InterlockedAdd(cbase + WATER_CNT_VEL_SUM_MILLI * 4u, sumVel);
    }
}
