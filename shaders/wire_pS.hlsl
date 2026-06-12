// =============================================================================
// wire_pS.hlsl — Pixel shader for GPU catenary wires
// Dark metallic cable with soft directional diffuse + alpha from VS
// =============================================================================

#include "globals.hlsli"

struct WirePSIn
{
    float4 svPos  : SV_POSITION;
    float3 normal : TEXCOORD0;
    float  alpha  : TEXCOORD1;
};

float4 main(WirePSIn i) : SV_TARGET
{
    float3 N   = normalize(i.normal);
    float3 L   = normalize(float3(0.5, 0.8, 0.3));
    float  ndl = saturate(dot(N, L)) * 0.7 + 0.3;
    float3 cable = float3(0.04, 0.04, 0.04);   // dark charcoal cable
    return float4(cable * ndl, i.alpha);
}
