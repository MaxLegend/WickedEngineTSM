// [terrainEditCS.hlsl]
#include "globals.hlsli"
#include "ShaderInterop_TerrainEditor.h"

// The CBUFFER is already defined in the header, no need for PUSHCONSTANT if using slots
// If you want to use it as a resource, Wicked Engine will bind it to CBSLOT_TERRAIN_EDITOR (slot 12)

RWTexture2D<float> output : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    uint2 pixel = DTid.xy;

    // Use editParams from TerrainEditCB
    if (pixel.x >= editParams.gridWidth || pixel.y >= editParams.gridHeight)
        return;

    float2 worldPos = editParams.chunkOriginWorld + float2(pixel.x, pixel.y) * editParams.cellSize;
    float dist = length(worldPos - editParams.brushCenterWorld);

    if (dist > editParams.brushRadius)
        return;

    float falloff = 1.0;
    if (editParams.brushSoftness > 0.001)
    {
        float edge = editParams.brushRadius * (1.0 - editParams.brushSoftness);
        falloff = 1.0 - smoothstep(edge, editParams.brushRadius, dist);
    }

    float currentHeight = output[pixel];
    float newHeight = currentHeight;
    float amount = editParams.brushPower * editParams.deltaTime * falloff;
    float heightRange = editParams.topLevel - editParams.bottomLevel;

    if (editParams.toolType == 1) // Raise
    {
        newHeight = currentHeight + amount / heightRange;
    }
    else if (editParams.toolType == 2) // Lower
    {
        newHeight = currentHeight - amount / heightRange;
    }
    else if (editParams.toolType == 3) // Flatten
    {
        float targetNorm = (editParams.targetHeight - editParams.bottomLevel) / heightRange;
        newHeight = lerp(currentHeight, targetNorm, saturate(amount));
    }

    output[pixel] = saturate(newHeight);
}
