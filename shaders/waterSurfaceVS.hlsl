#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"

Texture2D<float> texture_waterHeight : register(t0);
Texture2D<float2> texture_waterFlow : register(t1);

WaterPSInput main(uint vertexID : SV_VertexID)
{
    WaterPSInput output;

    uint gridX = vertexID % gridWidth;
    uint gridZ = vertexID / gridWidth;

    // TEXEL-CENTERED uv. The grid vertex (gridX,gridZ) corresponds to simulation cell
    // (gridX,gridZ), whose texel center is at (i+0.5)/dim — NOT i/(dim-1). The old form
    // sampled half a texel off, so every bilinear fetch (surface height, depth, freeze)
    // was shifted half a cell against the geometry: the shoreline "almost" lined up but
    // never exactly, and the error is what shows up as mis-aligned per-pixel edges.
    float2 uv = (float2(gridX, gridZ) + 0.5) / float2(gridWidth, gridHeight);

    float3 worldPos;
    worldPos.x = gridOrigin.x + gridX * cellSize;
    worldPos.z = gridOrigin.z + gridZ * cellSize;

    float surfaceHeight = 0.0;
    float waterDepthVal = 0.0;
    float depthGradient = 0.0;
    float neighborDepthMax = 0.0;   // 1-cell dilation → keeps boundary triangles alive

[branch]
if (waterHeightTextureIndex >= 0 && waterFlowTextureIndex >= 0)
{
    float2 texelSize = float2(1.0 / (float)gridWidth, 1.0 / (float)gridHeight);

    // Bilinear sampling — hardware interpolation smooths cell-to-cell transitions
    // This is the primary fix for the sawtooth/stepped edge artifact
    float centerHeight = bindless_textures_float[descriptor_index(waterHeightTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv, 0);
    float centerDepth = (float)bindless_textures_half4[descriptor_index(waterFlowTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv, 0).x;

    waterDepthVal = centerDepth;

    // The height texture already carries the correct surface for BOTH cases: a wet cell
    // holds its water level, and a dry cell adjacent to water holds the EXTRAPOLATED level
    // of its wettest 4-neighbour (waterBufferToTextureCS). That extrapolation is what keeps
    // the surface horizontal past the shore instead of ramping up to the dry cell's terrain
    // height — the ramp was the "water climbs the bank as a triangle" artifact, because the
    // per-pixel shoreline can only cut where the surface is below the ground.
    surfaceHeight = centerHeight;

    // Depth gradient for PS edge detection (using linear sampling for consistency)
    float depthR = (float)bindless_textures_half4[descriptor_index(waterFlowTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv + float2(texelSize.x, 0), 0).x;
    float depthL = (float)bindless_textures_half4[descriptor_index(waterFlowTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv - float2(texelSize.x, 0), 0).x;
    float depthD = (float)bindless_textures_half4[descriptor_index(waterFlowTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv + float2(0, texelSize.y), 0).x;
    float depthU = (float)bindless_textures_half4[descriptor_index(waterFlowTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv - float2(0, texelSize.y), 0).x;
    depthGradient = max(abs(depthR - centerDepth), abs(depthD - centerDepth)) * 10.0;
    neighborDepthMax = max(max(depthR, depthL), max(depthD, depthU));
}

    worldPos.y = surfaceHeight;

    const float ABSOLUTE_MIN_DEPTH = 0.001;
    // Geometry gate follows the PS draw threshold at HALF strength. The PS cuts on the true
    // per-pixel depth while this is the coarser per-cell depth, so gating at the full threshold
    // would punch holes in cells whose pixels are individually deeper than their cell average.
    // Half keeps a margin of geometry for the PS to carve, while still removing the vast sheet
    // of sub-millimetre cells a spreading river leaves behind.
    const float MIN_DEPTH_VS = max(ABSOLUTE_MIN_DEPTH, waterMinDrawDepth * 0.5);
    bool hasWater = (waterDepthVal >= MIN_DEPTH_VS);

    // With the per-pixel shoreline available, a dry vertex ADJACENT to water must stay on
    // screen: its triangle is exactly where the PS carves the real (terrain-following)
    // water edge. Only vertices with no water in the 4-neighbourhood are culled, which
    // keeps the "don't rasterize the whole dry map" gate intact.
    bool perPixelShore = (terrainHeightmapIndex >= 0);
    bool nearWater     = (neighborDepthMax >= MIN_DEPTH_VS);
    bool keepVertex    = hasWater || (perPixelShore && nearWater);

    float edgeBlendFactor = 1.0;
    [branch]
    if (hasWater)
    {
        edgeBlendFactor = saturate((waterDepthVal - ABSOLUTE_MIN_DEPTH) / 0.2);
        edgeBlendFactor = smoothstep(0.0, 1.0, edgeBlendFactor);
    }

    float3 normal = float3(0, 1, 0);

    if (!hasWater)
    {
        output.waterDepth = -1.0;
    }
    else
    {
        output.waterDepth = waterDepthVal * edgeBlendFactor;
    }

    output.pos = mul(GetCamera().view_projection, float4(worldPos, 1.0));

    if (keepVertex)
    {
        // Reversed-Z bias: ~5cm push toward near plane compensates grid discretization at wall edges.
      //  output.pos.z += output.pos.w * 0.0003f;
       output.pos.z -= output.pos.w * 0.0000001f; // здесь проблема - надо было в отрицательную сторону. Теперь все ок. Уменьшать множитель для увеличения дистанции отрисовки
    }
    else
    {
        // FIX: dry-cell cliff-ramp artifact (legacy path / far-from-water vertices).
        // Dry vertices placed at terrainHeight create a linear ramp in clip-space from
        // valley floor (wet, low Y) to cliff base (dry, high Y). CDLOD LOD1 vertex morphing
        // slightly lowers the morphed cliff face depth in depthBuffer_Main, causing the
        // interpolated ramp clip-Z to match or exceed it — GREATER_EQUAL depth test passes
        // and water renders through cliffs.
        // Fix: force dry vertices to reversed-Z far plane (z=0). Any triangle touching a dry
        // vertex produces interpolated clip-Z pulled toward 0 (far) — depth test always fails
        // at cliff-face pixels. Wet-only triangles are unaffected.
        output.pos.z = 0.0f;
    }
    output.worldPos = worldPos;
    output.uv = uv;
    output.flowUV = uv * 4.0;
    output.normal = normal;
    output.depthGradient = depthGradient;

    return output;
}
