#ifndef WI_ICE_SURFACE_HF
#define WI_ICE_SURFACE_HF
// ============================================================================
// ICE SURFACE helper — ComputeIceSurface()
// ----------------------------------------------------------------------------
// Frozen-water look for any water surface (dynamic water grid OR the static
// ocean plane), evaluated PER PIXEL and blended against the liquid look by a
// freeze value [0..1]. Takes EXPLICIT params (no CB dependency) so both the
// water PS (WaterSurfaceParams CB) and the ocean PS (CDLODOcean CB) can call it.
// Assumes globals.hlsli + lightingHF.hlsli are already included.
//
// Cheap 2D world-space fields (no screen-space raymarch): deep frozen body +
// glowing voronoi cracks + trapped bubbles + surface snow + fresnel sky.
// Returns pre-fog (color.rgb, alpha); the caller applies fog once after blending.
// ============================================================================

// ---- palette (LINEAR space; engine tonemaps/gamma-encodes later) — bluish ice ----
static const float3 ICE_DEEP  = float3(0.015, 0.045, 0.120); // dark blue frozen depths
static const float3 ICE_TINT  = float3(0.22,  0.42,  0.72);  // body tint — blue
static const float3 ICE_CRACK = float3(0.38,  0.68,  1.05);  // glowing blue crack seams
static const float3 ICE_SNOW  = float3(0.86,  0.92,  1.00);  // surface snow (cool white)

// ---- value noise -----------------------------------------------------------
float iceHash(float2 p)
{
    return frac(sin(dot(p, float2(127.1, 311.7))) * 43758.5453);
}
float iceValueNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = iceHash(i);
    float b = iceHash(i + float2(1, 0));
    float c = iceHash(i + float2(0, 1));
    float d = iceHash(i + float2(1, 1));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}
float iceFbm(float2 p)
{
    float v = 0.0;
    float a = 0.5;
    [unroll]
    for (int i = 0; i < 5; ++i) { v += a * iceValueNoise(p); p *= 1.9; a *= 0.5; }
    return v;
}
// ---- voronoi F1/F2 (crisp cell-border crack edges) -------------------------
float2 iceVoronoiF1F2(float2 x)
{
    float2 n = floor(x);
    float2 f = frac(x);
    float f1 = 8.0;
    float f2 = 8.0;
    [unroll]
    for (int j = -1; j <= 1; ++j)
    [unroll]
    for (int i = -1; i <= 1; ++i)
    {
        float2 g = float2(i, j);
        float2 o = frac(sin(float2(
            dot(n + g, float2(127.1, 311.7)),
            dot(n + g, float2(269.5, 183.3)))) * 43758.5453);
        float2 r = g - f + o;
        float d = dot(r, r);
        if (d < f1)      { f2 = f1; f1 = d; }
        else if (d < f2) { f2 = d; }
    }
    return float2(sqrt(f1), sqrt(f2));
}
float iceCrackEdges(float2 p, float scale, float thickness)
{
    p.x += sin(p.y * 0.20) * 2.0;   // crooked-seam warp
    p.y += sin(p.x * 0.17) * 2.0;
    float2 v = iceVoronoiF1F2(p * scale);
    return 1.0 - smoothstep(0.0, thickness, v.y - v.x);
}

// ============================================================================
// ComputeIceSurface — pre-fog (rgb, alpha). Explicit params:
//   worldPos    : surface world position
//   V           : view dir (normalized, surface->camera)
//   screenPos   : SV_POSITION.xy (pixel coords) for refraction lookup
//   edgeUV      : grid/coverage UV in [0,1] for soft border fade
//   shoreDepth  : water depth (m) for shore fade (use a large value for open sea)
//   freeze      : [0..1] freeze amount
//   fresnelP/reflStrength/specP : lighting params from the caller's own CB
//
// ICE_LEGACY_REFL_SCALE: ice was tuned against the pre-fix water reflection scale (0.70).
// The callers' ocean/waterReflectionStrength is now the PHYSICAL Schlick multiplier and sits
// at 1.0, so passing it straight through would brighten every frozen surface AND its sun glint
// by ~40 % purely as a side effect of fixing liquid-water reflections. Ice runs its own Fresnel
// curve (fresnelP) and was not part of that fix, so every call site feeds this instead.
// ============================================================================
static const float ICE_LEGACY_REFL_SCALE = 0.70;

float4 ComputeIceSurface(float3 worldPos, float3 V, float2 screenPos, float2 edgeUV,
                         float shoreDepth, float freeze,
                         float fresnelP, float reflStrength, float specP)
{
    freeze     = saturate(freeze);
    float2 wxz = worldPos.xz;

    // ── Anti-shimmer LOD (procedural "mip") ──
    // The bump normal, air bubbles, fine cracks and sun glint are high-frequency 2D fields with
    // no texture mips, so they alias into shimmer once the ice is small on screen (flying away).
    // Fade those detail terms with distance so distant ice reads as a calm sheet, not sparkle.
    float iceDist   = length(GetCamera().position - worldPos);
    float detailLOD = saturate(exp(-iceDist * 0.0045)); // 1 near → ~0 by ~700 m

    // subtle surface normal (near-flat; faint bump so it is not a perfect mirror)
    float eps = 0.5;
    float hR  = iceFbm((wxz + float2(eps, 0)) * 0.5);
    float hL  = iceFbm((wxz - float2(eps, 0)) * 0.5);
    float hU  = iceFbm((wxz + float2(0, eps)) * 0.5);
    float hD  = iceFbm((wxz - float2(0, eps)) * 0.5);
    float3 N  = normalize(float3((hL - hR) * 0.3, 1.0, (hD - hU) * 0.3));
    N = normalize(lerp(float3(0, 1, 0), N, 0.5 * detailLOD)); // flatten far → no normal shimmer

    // body: deep -> tint by a slow thickness noise
    float  bodyN = smoothstep(0.2, 0.9, iceFbm(wxz * 0.03));
    float3 col   = lerp(ICE_DEEP, ICE_TINT, bodyN * 0.6);

    // faint refraction of whatever froze under the ice (fades as freeze -> 1)
    [branch]
    if (GetCamera().texture_refraction_index >= 0)
    {
        float2 screenUV = screenPos * GetCamera().internal_resolution_rcp;
        float3 refr = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
                        .SampleLevel(sampler_linear_clamp, saturate(screenUV + N.xz * 0.02), 3.0).rgb;
        col = lerp(refr * ICE_TINT + ICE_DEEP, col, saturate(0.35 + 0.65 * freeze));
    }

    // trapped air bubbles
    float bub = pow(iceValueNoise(wxz * 1.7), 18.0)
              + pow(iceValueNoise(wxz * 2.3 + 11.0), 18.0);
    col += bub * 0.5 * freeze * detailLOD;

    // cracks (two scales), brighter where the ice is thicker. The fine (cr2) scale aliases most
    // at distance → fade it with detailLOD; the coarse (cr1) seams stay visible far away.
    float gth   = 0.5 + 0.5 * smoothstep(0.2, 0.8, iceFbm(wxz * 0.05));
    float cr1   = iceCrackEdges(wxz,                     0.06, 0.05);
    float cr2   = iceCrackEdges(wxz + float2(57.0, 13.0), 0.16, 0.05);
    float crack = saturate(cr1 * 0.9 + cr2 * 0.55 * detailLOD) * gth * freeze;
    col = lerp(col, ICE_CRACK, crack * 0.85);

    // fresnel sky reflection + sun glint
    float  fres = pow(1.0 - saturate(dot(N, V)), fresnelP) * 0.9 + 0.05;
    float3 R    = reflect(-V, N);
    float3 sky  = GetDynamicSkyColor(R, true, false, false);
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        half3 probeColor = cubemap.SampleLevel(sampler_linear_clamp, R, 2.0).rgb;
        sky = lerp(sky, (float3)probeColor, 0.35);
    }
    col = lerp(col, sky, saturate(fres * reflStrength));

    float3 sunDir   = (float3)GetSunDirection();
    float3 sunColor = saturate((float3)GetSunColor());
    float  sPow     = max(specP * 4.0, 128.0);
    col += sunColor * pow(max(dot(R, sunDir), 0.0), sPow) * reflStrength * 0.4 * detailLOD; // glint fades far → no sparkle aliasing

    // surface snow patches (more coverage the colder it gets)
    float snowMask = smoothstep(0.55, 0.70, iceFbm(wxz * 0.12));
    snowMask = pow(snowMask, 0.5) * saturate(freeze * 1.2);
    col = lerp(col, ICE_SNOW, snowMask * 0.9);

    // ambient lift so shadowed ice is not pitch black
    col *= max((float3)GetAmbient(N) + 0.25, 0.3);

    // alpha: thin clear ice at onset -> near-opaque thick/snowy ice
    float alpha = lerp(0.40, 0.96, freeze);
    alpha = max(alpha, snowMask * 0.95);
    alpha *= smoothstep(0.0, 0.4, shoreDepth);          // shore fade
    alpha *= smoothstep(0.0, 0.05, edgeUV.x) * smoothstep(1.0, 0.95, edgeUV.x)
           * smoothstep(0.0, 0.05, edgeUV.y) * smoothstep(1.0, 0.95, edgeUV.y);
    alpha = max(alpha, crack * 0.6);

    return float4(col, saturate(alpha));
}

#endif // WI_ICE_SURFACE_HF
