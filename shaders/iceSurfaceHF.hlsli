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

// ---- palette (LINEAR space; engine tonemaps/gamma-encodes later) ----
// FRESHWATER ice, not sea ice. The old palette was a saturated cyan-blue (tint 0.22/0.42/0.72,
// glowing 1.05-blue seams) — that reads as thick, salt-free glacial/sea ice photographed against
// a polar sky. A frozen river or lake is a desaturated grey-green-blue: most of its colour comes
// from the water column UNDER it, not from the ice, which is why the darkening-with-depth below
// matters more than the tint does.
static const float3 ICE_DEEP  = float3(0.010, 0.020, 0.024); // water column seen through ice
static const float3 ICE_TINT  = float3(0.24,  0.31,  0.32);  // body tint — pale grey-teal
static const float3 ICE_CRACK = float3(0.62,  0.70,  0.72);  // whitish fracture seams (not glowing)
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

// ---- crack network with a real LOD chain ----------------------------------
// The crack pattern is a procedural voronoi with no mip chain, so a FIXED cell size is wrong at
// both ends: up close a 16 m cell is a bare sheet with a seam every now and then, far away the
// same cell is a few pixels across and turns into aliased noise. This picks the cell size from
// the SCREEN FOOTPRINT so a cell always covers about the same number of pixels, and crossfades
// between the two neighbouring power-of-two scales — the same construction a mip chain uses,
// which is what makes the transition invisible: approaching the ice, seams subdivide into a
// finer mesh; backing away, they merge into a coarser one.
//   pixelWorld : world metres per pixel at this fragment
//   cellPixels : desired on-screen size of one ice cell, in pixels
//   cellMin/Max: clamp of the world cell size (metres), so the pattern stays plausible
float iceCrackLOD(float2 wxz, float pixelWorld, float cellPixels,
                  float cellMin, float cellMax, float thickness)
{
    const float cellWorld = clamp(pixelWorld * cellPixels, cellMin, cellMax);
    // Quantise to octaves of cellMin so the two blended scales are stable in world space
    // (a continuously-varying scale would make the whole pattern crawl with the camera).
    const float lodF    = log2(max(cellWorld / cellMin, 1.0));
    const float lodI    = floor(lodF);
    const float lodFrac = lodF - lodI;

    const float cellA  = cellMin * exp2(lodI);        // finer of the two
    const float cellB  = cellA * 2.0;                 // coarser
    const float crackA = iceCrackEdges(wxz, 1.0 / cellA, thickness);
    const float crackB = iceCrackEdges(wxz + float2(57.0, 13.0), 1.0 / cellB, thickness);
    return lerp(crackA, crackB, lodFrac);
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
                         float fresnelP, float reflStrength, float specP,
                         float maxVisibleDepth, float pixelWorld)
{
    freeze     = saturate(freeze);
    float2 wxz = worldPos.xz;

    // pixelWorld (world metres per pixel) is passed IN, not derived here: this function is
    // called from inside a freeze branch, and screen-space derivatives taken in divergent flow
    // are undefined for the inactive lanes. The callers compute it in uniform flow.
    pixelWorld = max(pixelWorld, 1e-4);

    // DEPTH EXTINCTION. Ice is not a window: the water column below it swallows light exactly
    // like open water does, so a frozen lake goes from near-clear over a shoal to almost black
    // over deep water. Without this every frozen surface was uniformly transparent, which is
    // what made it read as tinted glass laid on the terrain.
    static const float ICE_EXTINCTION_SCALE = 2.2;
    const float bodyOpacity = 1.0 - exp(-max(shoreDepth, 0.0)
                                        / max(maxVisibleDepth, 0.001) * ICE_EXTINCTION_SCALE);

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

    // body: deep -> tint by a slow thickness noise, then DARKENED by the water column below
    float  bodyN = smoothstep(0.2, 0.9, iceFbm(wxz * 0.03));
    float3 col   = lerp(ICE_DEEP, ICE_TINT, bodyN * 0.6);
    col = lerp(col, ICE_DEEP, bodyOpacity);   // deep water under the ice reads dark, not glassy

    // faint refraction of whatever froze under the ice (fades as freeze -> 1 AND with depth:
    // over deep water there is nothing to see through the ice anyway)
    [branch]
    if (GetCamera().texture_refraction_index >= 0 && bodyOpacity < 0.98)
    {
        float2 screenUV = screenPos * GetCamera().internal_resolution_rcp;
        float3 refr = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
                        .SampleLevel(sampler_linear_clamp, saturate(screenUV + N.xz * 0.02), 3.0).rgb;
        float3 seen = refr * ICE_TINT + ICE_DEEP;
        col = lerp(seen, col, saturate(0.35 + 0.65 * freeze));
        col = lerp(col, lerp(col, ICE_DEEP, 0.9), bodyOpacity);
    }

    // trapped air bubbles
    float bub = pow(iceValueNoise(wxz * 1.7), 18.0)
              + pow(iceValueNoise(wxz * 2.3 + 11.0), 18.0);
    col += bub * 0.5 * freeze * detailLOD;

    // cracks — MIP-STYLE LOD instead of two fixed scales (see iceCrackLOD). One cell stays
    // ~90 px on screen, clamped to 5..80 m of world size, and the two neighbouring octaves are
    // crossfaded: walk toward the ice and the seams subdivide, back away and they merge. The
    // old pair (fixed 16 m + 6 m, the fine one faded by distance) was a bare sheet up close and
    // aliased noise far away.
    float gth   = 0.5 + 0.5 * smoothstep(0.2, 0.8, iceFbm(wxz * 0.05));
    float crack = iceCrackLOD(wxz, pixelWorld, 90.0, 5.0, 80.0, 0.05) * gth * freeze;
    // Seams are fractures in the ice, so they show most where the body is dark (deep water).
    col = lerp(col, ICE_CRACK, crack * lerp(0.55, 0.85, bodyOpacity));

    // fresnel sky reflection + sun glint
    float  fres = pow(1.0 - saturate(dot(N, V)), fresnelP) * 0.9 + 0.05;
    float3 R    = reflect(-V, N);
    const bool environment = !UsesExclusiveGI();
    [branch]
    if (environment)
    {
        float3 sky = GetDynamicSkyColor(R, true, false, false);
        if (GetScene().globalprobe >= 0)
        {
            TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
            sky = lerp(sky, (float3)cubemap.SampleLevel(sampler_linear_clamp, R, 2.0).rgb, 0.35);
        }
        col = lerp(col, sky, saturate(fres * reflStrength));
    }

    float3 sunDir   = (float3)GetSunDirection();
    float3 sunColor = saturate((float3)GetSunColor());
    float  sPow     = max(specP * 4.0, 128.0);
    const float3 glint = sunColor * pow(max(dot(R, sunDir), 0.0), sPow) * reflStrength * 0.4 * detailLOD;
    if (environment)
        col += glint;

    // surface snow patches (more coverage the colder it gets)
    float snowMask = smoothstep(0.55, 0.70, iceFbm(wxz * 0.12));
    snowMask = pow(snowMask, 0.5) * saturate(freeze * 1.2);
    col = lerp(col, ICE_SNOW, snowMask * 0.9);

    if (environment)
        col *= max((float3)GetAmbient(N) + 0.25, 0.3);
    else
        col = col * (sunColor * saturate(dot(N, sunDir)) +
                     (float3)GetMoonColor() * saturate(dot(N, GetMoonDirection()))) / PI + glint;

    // alpha: thin clear ice at onset -> near-opaque thick/snowy ice, and opaque wherever the
    // water column under it is deep (Beer-Lambert, same law the liquid surface uses).
    float alpha = lerp(0.40, 0.96, freeze);
    alpha = max(alpha, bodyOpacity * lerp(0.55, 1.0, freeze));
    alpha = max(alpha, snowMask * 0.95);
    alpha *= smoothstep(0.0, 0.4, shoreDepth);          // shore fade
    alpha *= smoothstep(0.0, 0.05, edgeUV.x) * smoothstep(1.0, 0.95, edgeUV.x)
           * smoothstep(0.0, 0.05, edgeUV.y) * smoothstep(1.0, 0.95, edgeUV.y);
    alpha = max(alpha, crack * 0.6);

    return float4(col, saturate(alpha));
}

#endif // WI_ICE_SURFACE_HF
