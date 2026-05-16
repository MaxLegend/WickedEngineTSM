#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"

Texture2D<float> texture_waterHeight : register(t0);
Texture2D<float2> texture_waterFlow : register(t1);

WaterPSInput main(uint vertexID : SV_VertexID)
{
    WaterPSInput output;

    uint gridX = vertexID % gridWidth;
    uint gridZ = vertexID / gridWidth;

    float2 uv = float2(
        (float)gridX / (float)(gridWidth - 1),
        (float)gridZ / (float)(gridHeight - 1)
    );

    float3 worldPos;
    worldPos.x = gridOrigin.x + gridX * cellSize;
    worldPos.z = gridOrigin.z + gridZ * cellSize;

    float surfaceHeight = 0.0;
    float waterDepthVal = 0.0;
    float depthGradient = 0.0;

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

    // Wet-cell guard: if bilinear depth is zero, keep surfaceHeight at terrain level
    // (dry cells in height texture store terrainHeight+0, bilinear blends naturally)
    surfaceHeight = centerHeight;

    // Depth gradient for PS edge detection (using linear sampling for consistency)
    float depthX = abs((float)bindless_textures_half4[descriptor_index(waterFlowTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv + float2(texelSize.x, 0), 0).x - centerDepth);
    float depthZ = abs((float)bindless_textures_half4[descriptor_index(waterFlowTextureIndex)]
        .SampleLevel(sampler_linear_clamp, uv + float2(0, texelSize.y), 0).x - centerDepth);
    depthGradient = max(depthX, depthZ) * 10.0;
}

    worldPos.y = surfaceHeight;

    const float ABSOLUTE_MIN_DEPTH = 0.001;
    bool hasWater = (waterDepthVal >= ABSOLUTE_MIN_DEPTH);

    float edgeBlendFactor = 1.0;
    [branch]
    if (hasWater)
    {
        edgeBlendFactor = saturate((waterDepthVal - ABSOLUTE_MIN_DEPTH) / 0.2);
        edgeBlendFactor = smoothstep(0.0, 1.0, edgeBlendFactor);
    }

    float3 waveDisplacement = float3(0, 0, 0);
    [branch]
    if (hasWater && waveAmplitude > 0.001 && edgeBlendFactor > 0.1)
    {
        waveDisplacement = calculateWaveDisplacement(
            worldPos.xz,
            time * waveSpeed,
            waveAmplitude,
            waveFrequency
        );

        float depthFactor = saturate(waterDepthVal / 2.0);
        waveDisplacement *= depthFactor * edgeBlendFactor;

        float dist = length(worldPos - GetCamera().position);
        float distanceFade = saturate(1.0 - saturate(dist / GetCamera().z_far - 0.8) * 5.0);
        waveDisplacement *= distanceFade;
    }

    worldPos.y += waveDisplacement.y;
    worldPos.x += waveDisplacement.x * 0.1;
    worldPos.z += waveDisplacement.z * 0.1;

    float3 normal = float3(0, 1, 0);
    [branch]
    if (hasWater && waveAmplitude > 0.001 && edgeBlendFactor > 0.1)
    {
        float epsilon = 0.1;
        float h0 = calculateWaveDisplacement(worldPos.xz, time * waveSpeed, waveAmplitude, waveFrequency).y;
        float hx = calculateWaveDisplacement(worldPos.xz + float2(epsilon, 0), time * waveSpeed, waveAmplitude, waveFrequency).y;
        float hz = calculateWaveDisplacement(worldPos.xz + float2(0, epsilon), time * waveSpeed, waveAmplitude, waveFrequency).y;

        float3 tangentX = normalize(float3(epsilon, hx - h0, 0));
        float3 tangentZ = normalize(float3(0, hz - h0, epsilon));
        normal = normalize(cross(tangentZ, tangentX));
    }

    if (!hasWater)
    {
        output.waterDepth = -1.0;
    }
    else
    {
        output.waterDepth = waterDepthVal * edgeBlendFactor;
    }

    output.pos = mul(GetCamera().view_projection, float4(worldPos, 1.0));

    if (hasWater)
    {
        // Reversed-Z bias: ~5cm push toward near plane compensates grid discretization at wall edges.
      //  output.pos.z += output.pos.w * 0.0003f;
       output.pos.z -= output.pos.w * 0.0000001f; // здесь проблема - надо было в отрицательную сторону. Теперь все ок. Уменьшать множитель для увеличения дистанции отрисовки
    }
    else
    {
        // FIX: dry-cell cliff-ramp artifact.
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
