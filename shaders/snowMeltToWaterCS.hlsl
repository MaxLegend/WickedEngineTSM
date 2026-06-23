#include "globals.hlsli"
#include "ShaderInterop_Snow.h"
#include "ShaderInterop_Water.h"

PUSHCONSTANT(push, SnowMeltToWaterPushConstants);

StructuredBuffer<SnowCell>    snowBuffer    : register(t0);
StructuredBuffer<float>       g_temperatures : register(t1);
RWStructuredBuffer<WaterCell> waterBuffer   : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    if (DTid.x >= push.snowGridWidth || DTid.y >= push.snowGridHeight)
        return;

    const uint snowIdx = DTid.x + DTid.y * push.snowGridWidth;

    const SnowCell snow = snowBuffer[snowIdx];
    if (snow.snowHeight <= 0.0f)
        return;
// Skip underwater cells — no meaningful melt transfer
    if (snow.terrainHeight <= 0.0f)
        return;
    const float cellTemp = g_temperatures[snowIdx];
    if (cellTemp <= 0.0f)
        return;

    // Same linear melt curve as snowSimulationCS (base 0.1 at 0 C, +1 per 10 C) so the snow
    // removed by the simulation matches the water fed here.
    const float tempFactor = 0.1f + cellTemp / 10.0f;
    const float melt = min(snow.snowHeight, push.meltRate * push.deltaTime * tempFactor);

    if (melt <= 0.0f)
        return;

    // Map snow cell world position → water grid cell
    float snowWorldX = push.snowOriginX + DTid.x * push.snowCellSize;
    float snowWorldZ = push.snowOriginZ + DTid.y * push.snowCellSize;

    int waterX = (int)((snowWorldX - push.waterOriginX) / push.waterCellSize);
    int waterZ = (int)((snowWorldZ - push.waterOriginZ) / push.waterCellSize);

    if (waterX < 0 || waterX >= (int)push.waterGridWidth ||
        waterZ < 0 || waterZ >= (int)push.waterGridHeight)
        return;

    uint waterIdx = waterX + waterZ * push.waterGridWidth;

    // Snow volume → water volume conversion (snow density ~0.1 of water)
    WaterCell wc = waterBuffer[waterIdx];
    wc.waterHeight += melt * 0.1f;   // was 50.0 — absurdly high, should be ~0.1 (snow-water equivalent)
    waterBuffer[waterIdx] = wc;
}