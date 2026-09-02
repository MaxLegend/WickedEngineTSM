// =============================================================================
// citizens_billboard_pS.hlsl - Pixel shader, citizen LOD2 (2D impostor).
// STAGE: Pixel. Draws a person-shaped silhouette (analytic SDF: legs + torso + head)
// and tints it with the AVERAGE color of the model's albedo — fetched as the smallest
// mip of the bindless texture, so no impostor atlas has to be baked offline. Alpha is
// resolved with clip() so the billboard stays in the opaque/depth-writing pass like the
// mesh LODs. At these distances a citizen is a handful of pixels: shape and average
// color are all that survive, and both match the mesh LODs they replace.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"
#include "socrepWetnessHF.hlsli"

PUSHCONSTANT(push, CitizensBillboardPushConstants);

struct PSInput {
    float4 svPos    : SV_POSITION;
    float3 worldPos : TEXCOORD0;
    float3 normal   : TEXCOORD1;
    float2 uv       : TEXCOORD2;
    nointerpolation uint visualType : TEXCOORD3;
};

// Same palette as citizens_pS (procedural/untextured types keep their category color).
static const float3 g_palette[8] = {
    float3(0.90f, 0.78f, 0.25f), // 0 CHILD
    float3(0.25f, 0.45f, 0.80f), // 1 SCHOOLCHILD
    float3(0.30f, 0.65f, 0.40f), // 2 STUDENT
    float3(0.55f, 0.42f, 0.28f), // 3 ADULT
    float3(0.58f, 0.58f, 0.62f), // 4 PENSIONER
    float3(0.20f, 0.20f, 0.30f),
    float3(0.60f, 0.50f, 0.30f),
    float3(0.30f, 0.30f, 0.55f),
};

// Distance to a 2D capsule (segment a→b, radius r).
float SdCapsule2D(float2 p, float2 a, float2 b, float r)
{
    float2 pa = p - a, ba = b - a;
    float  h  = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6f));
    return length(pa - ba * h) - r;
}

float4 main(PSInput i) : SV_TARGET
{
    // Work in "fraction of body height" space so the silhouette keeps its proportions
    // whatever quad size the push constants carry (aspect = width / height).
    float  aspect = (2.0f * push.halfWidth) / max(push.height, 0.001f);
    float2 p = float2((i.uv.x - 0.5f) * aspect, 1.0f - i.uv.y); // p.y: 0 = feet, 1 = top of head

    // Person silhouette: legs, torso (wider), head.
    float dLegs  = SdCapsule2D(p, float2(0.0f, 0.02f), float2(0.0f, 0.46f), 0.075f);
    float dTorso = SdCapsule2D(p, float2(0.0f, 0.46f), float2(0.0f, 0.74f), 0.115f);
    float dHead  = length(p - float2(0.0f, 0.87f)) - 0.095f;
    float d      = min(min(dLegs, dTorso), dHead);

    // Analytic edge AA: one pixel of falloff in SDF units, then alpha-test.
    float w     = max(fwidth(d), 1e-5f);
    float alpha = 1.0f - smoothstep(-w, w, d);
    clip(alpha - 0.35f);

    // Average albedo = smallest mip (SampleLevel clamps the LOD to the last one).
    float3 base;
    if (push.albedoTextureIndex >= 0) {
        base = bindless_textures[push.albedoTextureIndex]
                   .SampleLevel(sampler_linear_clamp, float2(0.5f, 0.5f), 15.0f).rgb;
    } else {
        base = g_palette[i.visualType % 8];
    }

    // Match the mesh LOD shading (flat lambert + rain darkening) so the LOD1→LOD2 swap
    // does not pop in brightness.
    float3 N   = normalize(i.normal);
    float3 L   = normalize(float3(0.5f, 0.8f, 0.3f));
    float  ndl = saturate(dot(N, L));

    base *= lerp(1.0f, GetScene().rain_wetness.darken, GetRainWetness(N));

    float3 color = base * (0.3f + 0.7f * ndl);
    return float4(color, 1.0f);
}
