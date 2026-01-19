// [terrainSmoothCS.hlsl]
#include "globals.hlsli"
#include "ShaderInterop_TerrainEditor.h"

Texture2D<float> heightmapSRV : register(t0);
RWTexture2D<float> heightmapUAV : register(u0);

groupshared float gs_heights[10][10]; // 8x8 + border

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID, uint3 GTid : SV_GroupThreadID)
{
    // Use smoothParams from TerrainSmoothCB
    int2 pixel = int2(DTid.xy);

    // 1. Load to groupshared (including 1px border)
    for(int y = -1; y <= 1; ++y)
    {
        for(int x = -1; x <= 1; ++x)
        {
            int2 loadCoord = clamp(pixel + int2(x, y), 0, int2(smoothParams.gridWidth - 1, smoothParams.gridHeight - 1));
            gs_heights[GTid.x + 1 + x][GTid.y + 1 + y] = heightmapSRV[loadCoord];
        }
    }

    GroupMemoryBarrierWithGroupSync();

    float2 worldPos = smoothParams.chunkOriginWorld + float2(pixel.x, pixel.y) * smoothParams.cellSize;
    float dist = length(worldPos - smoothParams.brushCenterWorld);

    if (dist <= smoothParams.brushRadius)
    {
        float influence = 1.0 - smoothstep(smoothParams.brushRadius * (1.0 - smoothParams.brushSoftness), smoothParams.brushRadius, dist);

        float sum = 0;
        for(int i = 0; i < 3; ++i)
            for(int j = 0; j < 3; ++j)
                sum += gs_heights[GTid.x + i][GTid.y + j];

        float avg = sum / 9.0;
        float current = gs_heights[GTid.x + 1][GTid.y + 1];

        heightmapUAV[pixel] = lerp(current, avg, influence * smoothParams.brushPower * smoothParams.deltaTime);
    }
}
