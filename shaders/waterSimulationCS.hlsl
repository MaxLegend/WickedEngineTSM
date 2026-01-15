// Water simulation compute shader - GPU-based flow simulation
// Uses simplified shallow water equations with proper inflow/outflow

#include "globals.hlsli"
#include "ShaderInterop_Water.h"

// Push constants from CPU
PUSHCONSTANT(push, WaterSimulationPushConstants);

// Input/Output buffers (ping-pong)
StructuredBuffer<WaterCell> waterPrevious : register(t0);      // Previous frame state (read-only)
StructuredBuffer<float> terrainHeights : register(t1);          // Terrain height map (read-only)
RWStructuredBuffer<WaterCell> waterCurrent : register(u0);     // Current frame state (write)

// Neighbor offsets (4-connected grid: Right, Left, Down, Up)
static const int2 neighborOffsets[4] = {
    int2(1, 0),   // Right (+X)
    int2(-1, 0),  // Left (-X)
    int2(0, 1),   // Down (+Z)
    int2(0, -1)   // Up (-Z)
};

// Get cell index with bounds checking, returns -1 if out of bounds
int GetCellIndex(int x, int z)
{
    if (x < 0 || x >= (int)push.gridWidth || z < 0 || z >= (int)push.gridHeight)
        return -1;
    return x + z * push.gridWidth;
}

// Calculate how much water flows from source cell to a neighbor at given offset
// Returns positive value = water flows OUT from source
// MODIFIED: Softer height threshold for better depression filling
float CalculateFlowToNeighbor(WaterCell sourceCell, WaterCell neighborCell, float dt, int2 direction)
{
    float sourceLevel = sourceCell.terrainHeight + sourceCell.waterHeight;
    float neighborLevel = neighborCell.terrainHeight + neighborCell.waterHeight;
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
    // 0.5f is the inertia coefficient (tweakable).
    float effectivePressure = heightDiff + (inertia * push.inertiaMul);

    // Only flow if there is effective pressure (either from height or momentum)
    if (effectivePressure <= 0.0f)
        return 0.0f;

    // --- HYDROSTATIC PRESSURE ---
    float pressureFactor = 1.0f + (sourceCell.waterHeight * push.pressureMul);

    // Calculate flow rate using the boosted effective pressure
    float flowRate = effectivePressure * push.flowSpeed * pressureFactor * dt;

    // Apply damping (base viscosity)
    flowRate *= (1.0f - push.damping);

    // Limit flow (Prevent exploding simulation)
    // 25% max per neighbor is a safe stability limit for 4-connected grid
    flowRate = min(flowRate, sourceCell.waterHeight * 0.25f);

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
    float myLevel = myCell.terrainHeight + myCell.waterHeight;

    // ========================================================================
    // STEP 1: CALCULATE TOTAL OUTFLOW
    // ========================================================================

    float totalOutflow = 0.0f;
    float outflow[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    float2 flowDirection = float2(0, 0);

    if (myCell.waterHeight > push.minWaterDepth)
    {
        // Find lowest neighbor (Steepest Descent Logic)
        float minNeighborLevel = myLevel;
        [unroll]
        for (int dir = 0; dir < 4; ++dir)
        {
            int2 neighborPos = int2(x, z) + neighborOffsets[dir];
            int neighborIdx = GetCellIndex(neighborPos.x, neighborPos.y);
            if (neighborIdx >= 0)
            {
                WaterCell n = waterPrevious[neighborIdx];
                float nLevel = n.terrainHeight + n.waterHeight;
                if (nLevel < minNeighborLevel) minNeighborLevel = nLevel;
            }
        }

        [unroll]
        for (int dir = 0; dir < 4; ++dir)
        {
            int2 neighborPos = int2(x, z) + neighborOffsets[dir];
            int neighborIdx = GetCellIndex(neighborPos.x, neighborPos.y);

            if (neighborIdx >= 0)
            {
                WaterCell neighbor = waterPrevious[neighborIdx];
                float neighborLevel = neighbor.terrainHeight + neighbor.waterHeight;

                // Flow condition: Must be lowest neighbor OR have strong inertia pushing it there.
                // We keep the "Steepest Descent" strictness for stability,
                // but you can relax the epsilon if you want "splashier" water.
                if (neighborLevel <= minNeighborLevel + 0.0001f)
                {
                    // Pass the neighbor offset as direction for inertia calculation
                    outflow[dir] = CalculateFlowToNeighbor(myCell, neighbor, push.deltaTime, neighborOffsets[dir]);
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
            for (int dir = 0; dir < 4; ++dir) outflow[dir] *= scale;
            totalOutflow = myCell.waterHeight;
            flowDirection *= scale;
        }
    }

    // ========================================================================
    // STEP 2: CALCULATE TOTAL INFLOW
    // ========================================================================

    float totalInflow = 0.0f;
    [unroll]
    for (int dir = 0; dir < 4; ++dir)
    {
        int2 neighborPos = int2(x, z) + neighborOffsets[dir];
        int neighborIdx = GetCellIndex(neighborPos.x, neighborPos.y);

        if (neighborIdx >= 0)
        {
            WaterCell neighbor = waterPrevious[neighborIdx];

            if (neighbor.waterHeight > push.minWaterDepth)
            {
                // Neighbor Steepest Descent Check
                float neighborMinLevel = neighbor.terrainHeight + neighbor.waterHeight;
                [unroll]
                for (int checkDir = 0; checkDir < 4; ++checkDir)
                {
                    int2 nnPos = neighborPos + neighborOffsets[checkDir];
                    int nnIdx = GetCellIndex(nnPos.x, nnPos.y);
                    if (nnIdx >= 0)
                    {
                        WaterCell nn = waterPrevious[nnIdx];
                        float nnLevel = nn.terrainHeight + nn.waterHeight;
                        if (nnLevel < neighborMinLevel) neighborMinLevel = nnLevel;
                    }
                }

                if (myLevel > neighborMinLevel + 0.0001f) continue;

                // Pass REVERSE direction (neighbor to me) for inertia calculation
                // My offset is 'neighborOffsets[dir]', so neighbor's offset to me is '-neighborOffsets[dir]'
                float inflowFromNeighbor = CalculateFlowToNeighbor(neighbor, myCell, push.deltaTime, -neighborOffsets[dir]);

                float neighborTotalOutflow = 0.0f;
                [unroll]
                for (int ndir = 0; ndir < 4; ++ndir)
                {
                    int2 nnPos = neighborPos + neighborOffsets[ndir];
                    int nnIdx = GetCellIndex(nnPos.x, nnPos.y);
                    if (nnIdx >= 0)
                    {
                        WaterCell nn = waterPrevious[nnIdx];
                        float nnLevel = nn.terrainHeight + nn.waterHeight;
                        if (nnLevel <= neighborMinLevel + 0.0001f)
                        {
                            // Correct direction for neighbor's outflow calculation
                            neighborTotalOutflow += CalculateFlowToNeighbor(neighbor, nn, push.deltaTime, neighborOffsets[ndir]);
                        }
                    }
                }

                if (neighborTotalOutflow > neighbor.waterHeight && neighborTotalOutflow > 0.0f)
                {
                    inflowFromNeighbor *= (neighbor.waterHeight / neighborTotalOutflow);
                }

                totalInflow += inflowFromNeighbor;
            }
        }
    }

    // ========================================================================
    // STEP 3 & 4: UPDATE HEIGHT
    // ========================================================================

    float newWaterHeight = myCell.waterHeight - totalOutflow + totalInflow;

    if (push.evaporationRate > 0.0f && newWaterHeight > 0.0f)
    {
        float evaporation = push.evaporationRate * push.deltaTime;
        newWaterHeight = max(0.0f, newWaterHeight - evaporation);
    }

    // ========================================================================
    // STEP 5: UPDATE VELOCITY (with Adaptive Friction)
    // ========================================================================

    float2 netFlow = flowDirection;
    float2 newVelocity = netFlow * 10.0f; // Scale factor to convert flow volume to velocity units

    // --- IMPROVEMENT 2: DEPTH-BASED FRICTION ---
    // Deep water (high height) -> Less friction -> Faster smoothing/movement
    // Shallow water -> High friction -> Quick stop

    // Calculate a friction factor based on depth.
    // Example: Depth 0.1 = friction 0.15 (strong), Depth 5.0 = friction 0.02 (weak)
    float depthFriction = 0.15f / (newWaterHeight + 1.0f);
    depthFriction = clamp(depthFriction, 0.01f, 0.5f);

    float2 smoothedVelocity;
    // We blend current velocity into new velocity using our depth-based friction
    smoothedVelocity.x = lerp(myCell.velocityX, newVelocity.x, depthFriction);
    smoothedVelocity.y = lerp(myCell.velocityZ, newVelocity.y, depthFriction);

    // ========================================================================
    // STEP 6: WRITE OUTPUT
    // ========================================================================

    WaterCell outputCell;
    outputCell.waterHeight = max(0.0f, newWaterHeight);
    outputCell.terrainHeight = myCell.terrainHeight;
    outputCell.velocityX = smoothedVelocity.x;
    outputCell.velocityZ = smoothedVelocity.y;

    waterCurrent[idx] = outputCell;
}
