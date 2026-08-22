// =============================================================================
// citizens_pS.hlsl - Pixel shader for citizen models
// Samples the FBX albedo (bindless) when provided; otherwise a per-type palette.
// Simple lambert directional shading either way.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"
#include "socrepWetnessHF.hlsli"

PUSHCONSTANT(push, CitizensRenderPushConstants);

struct PSInput {
    float4 svPos    : SV_POSITION;
    float3 worldPos : TEXCOORD0;
    float3 normal   : TEXCOORD1;
    float2 uv       : TEXCOORD2;
    nointerpolation uint visualType : TEXCOORD3;
};

// Indexed by visualType == CitizenCategory. First 5 entries are the gameplay
// categories (CHILD..PENSIONER); the rest are spare.
static const float3 g_palette[8] = {
    float3(0.90f, 0.78f, 0.25f), // 0 CHILD       — bright yellow
    float3(0.25f, 0.45f, 0.80f), // 1 SCHOOLCHILD — school-uniform blue
    float3(0.30f, 0.65f, 0.40f), // 2 STUDENT     — green
    float3(0.55f, 0.42f, 0.28f), // 3 ADULT       — neutral brown
    float3(0.58f, 0.58f, 0.62f), // 4 PENSIONER   — grey
    float3(0.20f, 0.20f, 0.30f),
    float3(0.60f, 0.50f, 0.30f),
    float3(0.30f, 0.30f, 0.55f),
};

float4 main(PSInput i) : SV_TARGET
{
    float3 N   = normalize(i.normal);
    float3 L   = normalize(float3(0.5f, 0.8f, 0.3f));
    float  ndl = saturate(dot(N, L));

    float3 base;
    if (push.albedoTextureIndex >= 0) {
        base = bindless_textures[push.albedoTextureIndex].Sample(sampler_linear_wrap, i.uv).rgb;
    } else {
        base = g_palette[i.visualType % 8];
    }

    // RAIN WETNESS (socrep): citizens darken in the rain like every other surface. This shader is
    // a flat lambert (no PBR roughness / no normal map), so only the albedo darkening applies.
    base *= lerp(1.0f, GetScene().rain_wetness.darken, GetRainWetness(N));

    float3 color = base * (0.3f + 0.7f * ndl);
    return float4(color, 1.0f);
}
