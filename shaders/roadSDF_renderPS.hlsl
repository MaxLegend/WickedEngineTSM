// =============================================================================
// roadSDF_renderPS.hlsl - FIXED EDGES VERSION
// UV clamping for correct edge sampling, no road markings
// =============================================================================

#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"
#include "ShaderInterop_RoadSDF.h"

// =============================================================================
// Noise functions
// =============================================================================

float Hash(float2 p)
{
    float3 p3 = frac(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return frac((p3.x + p3.y) * p3.z);
}

float Noise(float2 uv)
{
    float2 i = floor(uv);
    float2 f = frac(uv);

    float a = Hash(i);
    float b = Hash(i + float2(1.0f, 0.0f));
    float c = Hash(i + float2(0.0f, 1.0f));
    float d = Hash(i + float2(1.0f, 1.0f));

    float2 u = f * f * (3.0f - 2.0f * f);
    return lerp(a, b, u.x) + (c - a) * u.y * (1.0f - u.x) + (d - b) * u.x * u.y;
}

// =============================================================================
// Main pixel shader
// =============================================================================

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();
    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    // Get UV and CLAMP to valid range to avoid edge artifacts
    float2 sdfUV = uvsets.xy;

    // Sample SDF texture
    float4 sdfSample = float4(1000.0f, 0.0f, 0.0f, 0.0f);

    [branch]
    if (material.textures[BASECOLORMAP].IsValid())
    {
        // Use clamped UV to avoid sampling outside texture
        // The saturate ensures we stay in 0-1 range
        float2 clampedUV = saturate(sdfUV);
        sdfSample = material.textures[BASECOLORMAP].SampleLevel(sampler_objectshader, float4(clampedUV, 0, 0), 0);
    }

    float sdf = sdfSample.r;
    float roadHeight = sdfSample.g;
    float roadType = sdfSample.b;

    // =============================================================================
    // SHARP EDGE RENDERING
    // =============================================================================

    float edgeAA = fwidth(sdf) * 1.5f;
    float roadMask = 1.0f - smoothstep(-edgeAA, edgeAA, sdf);

    // Discard outside road
    [branch]
    if (sdf > edgeAA * 2.0f)
        discard;

    // =============================================================================
    // ROAD SURFACE COLOR (no markings - single lane road)
    // =============================================================================

    float3 worldPos = input.GetPos3D();

    float4 roadColor;
    uint roadTypeInt = (uint)round(roadType);

    switch (roadTypeInt)
    {
        case ROAD_TYPE_ASPHALT:
            roadColor = float4(0.18f, 0.18f, 0.20f, 1.0f);
            break;
        case ROAD_TYPE_DIRT:
            roadColor = float4(0.45f, 0.35f, 0.22f, 1.0f);
            break;
        case ROAD_TYPE_COBBLESTONE:
            roadColor = float4(0.4f, 0.38f, 0.35f, 1.0f);
            break;
        case ROAD_TYPE_RAILWAY:
            roadColor = float4(0.3f, 0.25f, 0.2f, 1.0f);
            break;
        case ROAD_TYPE_FOOTPATH:
            roadColor = float4(0.6f, 0.55f, 0.45f, 1.0f);
            break;
        default:
            roadColor = float4(0.18f, 0.18f, 0.20f, 1.0f);
            break;
    }

    // =============================================================================
    // ASPHALT TEXTURE
    // =============================================================================

    [branch]
    if (roadTypeInt == ROAD_TYPE_ASPHALT)
    {
        float2 texCoord = worldPos.xz * 0.5f;

        float largeNoise = Noise(texCoord * 0.3f);
        float mediumNoise = Noise(texCoord * 1.2f);
        float fineNoise = Noise(texCoord * 4.0f);

        float combinedNoise = largeNoise * 0.3f + mediumNoise * 0.4f + fineNoise * 0.3f;

        roadColor.rgb *= 0.85f + combinedNoise * 0.3f;

        float darkPatches = Noise(texCoord * 0.15f);
        roadColor.rgb *= lerp(1.0f, 0.85f, step(0.75f, darkPatches));
    }

    // =============================================================================
    // SUBTLE EDGE DARKENING
    // =============================================================================

    float edgeDistance = -sdf;
    float edgeDarken = smoothstep(0.0f, 0.5f, edgeDistance);
    roadColor.rgb *= 0.75f + edgeDarken * 0.25f;

    // =============================================================================
    // OUTPUT
    // =============================================================================

    roadColor.a = roadMask;

    [branch]
    if (roadColor.a < 0.01f)
        discard;

    return saturateMediump(roadColor);
}
