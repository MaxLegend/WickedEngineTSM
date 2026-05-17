// =============================================================================
// citizens_pS.hlsl - Pixel shader for citizen capsules
// Simple lambert with per-instance color from visualType
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

struct PSInput {
    float4 svPos    : SV_POSITION;
    float3 worldPos : TEXCOORD0;
    float3 normal   : TEXCOORD1;
    nointerpolation uint visualType : TEXCOORD2;
};

static const float3 g_palette[8] = {
    float3(0.20f, 0.30f, 0.60f),
    float3(0.60f, 0.20f, 0.20f),
    float3(0.25f, 0.50f, 0.25f),
    float3(0.50f, 0.40f, 0.20f),
    float3(0.45f, 0.45f, 0.50f),
    float3(0.20f, 0.20f, 0.30f),
    float3(0.60f, 0.50f, 0.30f),
    float3(0.30f, 0.30f, 0.55f),
};

float4 main(PSInput i) : SV_TARGET
{
    float3 N   = normalize(i.normal);
    float3 L   = normalize(float3(0.5f, 0.8f, 0.3f));
    float  ndl = saturate(dot(N, L));

    float3 base   = g_palette[i.visualType % 8];
    float3 color  = base * (0.3f + 0.7f * ndl);

    return float4(color, 1.0f);
}
