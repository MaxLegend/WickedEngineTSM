// oceanCDLOD_PS.hlsl — Ocean pixel shader, Seascape shading everywhere
// Wave appearance inspired by "Seascape" by Alexander Alekseev aka TDM, 2014
// https://www.shadertoy.com/view/Ms2SD1  (CC BY-NC-SA 3.0)

// PERF: the ocean uses one shadow lookup for the sun glint and the light entering the water.
// Without these two defines shadowHF takes the full soft path — a 16-tap Vogel disk sampled
// against BOTH the opaque and the transparent shadow atlas, i.e. 32 texture fetches on every
// water pixel at every distance. oceanSurfacePS.hlsl has always declared them; this shader was
// the only water shader in the project that did not. Cost: the shadow edge on water is hard.
#define DISABLE_SOFT_SHADOWMAP
#define DISABLE_TRANSPARENT_SHADOWMAP
#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "ShaderInterop_CDLODOcean.h"
#include "waterSurfaceHF.hlsli"
#include "waterWavesHF.hlsli"
#include "waterReflectionHF.hlsli"
#include "waterNearRefractionHF.hlsli"
#include "waterVolumeLightingHF.hlsli"
#include "lightingHF.hlsli"
#include "oceanCDLOD_Common.hlsli"
#include "iceSurfaceHF.hlsli"
#include "socrepBiomeTintHF.hlsli"
#include "socrepDisplayInverseHF.hlsli"   // planning sketch: display-exact category colour
#include "socrepSketchHF.hlsli"

// Per-cell TEMPERATURE field (°C) — the SAME low-res field the dynamic water uses,
// bound at t1 by SurfaceTerrain::RenderOceanCDLOD. The sea freezes locally at
// oceanFreezePoint (e.g. -20°C), so a warm-biome sea stays liquid while a cold one ices.
StructuredBuffer<float> oceanTempField : register(t1);

float SampleOceanTemp(float2 worldXZ)
{
    float2 uv = (worldXZ - float2(oceanFreezeOriginX, oceanFreezeOriginZ))
              / float2(max(oceanFreezeSizeX, 1.0), max(oceanFreezeSizeZ, 1.0));
    uv = saturate(uv);
    int    dim = max(oceanFreezeFieldDim, 2);
    float2 p   = uv * (float)(dim - 1);
    int2   i0  = (int2)floor(p);
    float2 f   = p - (float2)i0;
    int x0 = clamp(i0.x, 0, dim - 1), z0 = clamp(i0.y, 0, dim - 1);
    int x1 = min(x0 + 1, dim - 1),    z1 = min(z0 + 1, dim - 1);
    float a = oceanTempField[z0 * dim + x0];
    float b = oceanTempField[z0 * dim + x1];
    float c = oceanTempField[z1 * dim + x0];
    float d = oceanTempField[z1 * dim + x1];
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

// ─── Seascape wave constants ──────────────────────────────────────────────────
// SEA_HEIGHT / SEA_CHOPPY are only the fallback for a zeroed CB now: the live values come from the
// wind (oceanNormalHeight / oceanNormalChoppy), and so does the clock (oceanNormalTime, integrated
// on the CPU — the old SEA_SPEED 0.8 lives there as the base rate the wind multiplies).
static const int    SEA_ITER   = 5;
static const float  SEA_HEIGHT = 0.6;
static const float  SEA_CHOPPY = 4.0;
static const float  SEA_FREQ   = 0.16;
static const float  SEA_PI     = 3.141592653;
static const int    SEA_MID_ITER = 2; // fallback mid-tier octave count for a zeroed CB

// Build the shared wave parameter block (waterWavesHF.hlsli). pixelWorld and warpOffset are
// per-pixel and must be computed by the caller in uniform flow — see WaterWaveParams.
// nearWeight comes from WaterWaveTierWeights (note 6 there): 1 = full chain, 0 = mid chain.
WaterWaveParams OceanWaveParams(float pixelWorld, float2 warpOffset, float nearWeight)
{
    WaterWaveParams p;
    // Octave count is CB-driven now (SEA_ITER is only the fallback for a zeroed CB). Clamped so a
    // bad value cannot either flatten the sea or spin the loop into a per-pixel disaster.
    p.iterations = (oceanWaveIterations > 0) ? clamp(oceanWaveIterations, 1, 6) : SEA_ITER;
    // WIND (socrep 2026-10-05): a calm sea keeps only a low ripple, a storm gets tall sharp crests.
    p.height     = (oceanNormalHeight > 0.0) ? oceanNormalHeight : SEA_HEIGHT;
    p.choppy     = (oceanNormalChoppy > 0.0) ? oceanNormalChoppy : SEA_CHOPPY;
    p.freq       = SEA_FREQ;
    p.warpOffset = warpOffset;
    p.dualRatio  = oceanWaveDualRatio;
    p.dualAmount = oceanWaveDualAmount;
    p.pixelWorld = pixelWorld;
    p.lodScale   = oceanWaveLodScale;
    p.midIterations = clamp((oceanWaveMidIterations > 0) ? oceanWaveMidIterations : SEA_MID_ITER,
                            1, p.iterations);
    p.nearWeight = nearWeight;
    // Dual chain is near-tier only, so this one factor decides whether it exists at all.
    p.nearDistort = saturate(oceanNearAntiTiling);
    // Downwind travel of the whole chain, finer octaves slower (waterWavesHF note 7).
    p.travel = oceanWindDrift;
    // Swell groups are a property of the SEA, not of the camera (2026-10-06): fixed in the world,
    // so zooming no longer calms or roughens a patch of water.
    p.envelopeFixed = 1.0;
    return p;
}

// ─── Specular anti-aliasing (socrep 2026-10-04) ───────────────────────────────
// The sun glint is pow(dot(R, L), sPow >= 256): an R-lobe ~3.6 deg wide. A wave normal that changes
// faster than that between two pixels makes each pixel either hit the lobe or miss it, every frame
// anew as the waves scroll — single-pixel flashes all over the sea. And where the wave LOD flattens
// the normal the slopes are simply gone, so the far sea had one sharp mirror spot of the sun.
// Both are fixed the same way: the slope variance the pixel cannot show is moved INTO the lobe
// (Toksvig / Kaplanyan-Hoffman). For a Phong R-lobe, pow(cos 2θ, n) ≈ exp(-2nθ²), i.e. a Gaussian
// in normal tilt with variance 1/(4n), so  n_eff = 1 / (1/n + 4·σ²).
// Variance from screen derivatives of N — clamped so a silhouette spike cannot blank the glint.
// Scale 1.0 = Kaplanyan's 0.25·(|dN/dx|²+|dN/dy|²) per axis (pass 1 had 2.0: double-counted,
// every near sparkle was smeared 2x wider and 2x dimmer than needed).
static const float OCEAN_SPEC_AA_SCALE = 1.0;
static const float OCEAN_SPEC_AA_MAX   = 0.03;
// Slope variance of the octaves the wave LOD has dropped, reached at the flat-mirror footprint
// (σ ≈ 0.1). This is what turns the far sun into a glitter PATH instead of a pin-point that
// jumps between pixels. Pass 1 had 0.02 (far exponent ~12) — a patch so wide it read as no glint.
static const float OCEAN_UNRESOLVED_SLOPE_VAR = 0.01;
// Fresnel floor of the glint. The averaged normal gives F ≈ 0.02 looking down, but the glint is
// made by sub-pixel facets tilted toward the sun; this stands in for them (and is the knob that
// keeps a noon glint seen from above readable).
static const float OCEAN_GLINT_FRESNEL_FLOOR = 0.05;
// Footprint (m/px) where the finest octave is still fully resolved — the log ramp of lost
// variance starts here.
static const float OCEAN_RESOLVED_FOOTPRINT = 0.01;

float OceanEffectiveSpecPower(float basePow, float slopeVar)
{
    return 1.0 / (1.0 / max(basePow, 1.0) + 4.0 * slopeVar);
}

// ─── Underwater terrain ripple (adapted from Ajarus water shader) ─────────────
static const float  RIPPLE_SPEED     = 0.20;
static const float  RIPPLE_SPEED_X   = 0.30;
static const float  RIPPLE_SPEED_Y   = 0.30;
static const float  RIPPLE_EMBOSS    = 0.50;
static const float  RIPPLE_INTENSITY = 2.40;
static const int    RIPPLE_STEPS     = 8;
static const float  RIPPLE_FREQ      = 3.0;
static const int    RIPPLE_ANGLE     = 7;
static const float  RIPPLE_DELTA     = 60.0;
static const float  RIPPLE_WORLD_SCALE = 0.05;   // ripple domain units per world metre (1 unit = 20 m)
// Beer-Lambert extinction scale: at opticalDepth == oceanMaxVisibleDepth → alpha ≈ 0.97
static const float  OCEAN_EXTINCTION_SCALE = 3.0;
// Shore soft-edge: alpha fades to 0 over this many metres of water depth
static const float  SHORE_FADE_WIDTH       = 2.0;

// ─── Ripple wave pattern (sum of rotated cosines, Ajarus method) ──────────────
float rippleWave(float2 coord, float t)
{
    const float dTheta = 2.0 * SEA_PI / float(RIPPLE_ANGLE);
    float c = 0.0;
    [unroll]
    for (int i = 0; i < RIPPLE_STEPS; i++)
    {
        float  theta = dTheta * float(i);
        float2 adjc  = coord;
        adjc.x += cos(theta) * t * RIPPLE_SPEED + t * RIPPLE_SPEED_X;
        adjc.y -= sin(theta) * t * RIPPLE_SPEED - t * RIPPLE_SPEED_Y;
        c += cos((adjc.x * cos(theta) - adjc.y * sin(theta)) * RIPPLE_FREQ) * RIPPLE_INTENSITY;
    }
    return cos(c);
}

// ─── Seascape water color ─────────────────────────────────────────────────────
// Sky-lit FACTOR for the water body (not radiance) — see the kOceanAmbientRef note inside.
// Hoisted out of seaGetColor (2026-09-19) because the shore foam needs the same term: the foam
// used to be painted as an UNLIT constant (0.94, 0.97, 1.0), i.e. it stayed noon-white at night
// and in every shadow, which is the "glowing surf line" seen from afar after dusk.
float3 OceanAmbientFactor(float3 N)
{
    // GetAmbient() returns radiance — the sky probe plus the flat weather.ambient — and this
    // used to be a bare saturate(). That was a latent bug: the old flat ambient alone peaked at
    // 0.65, so the sum cleared 1.0 all day and the clamp pinned this term to a CONSTANT 1.0. The
    // ocean therefore never tracked the sky at all, and the moment weather.ambient was rebalanced
    // down (GetAmbientForTime noon 0.65 -> 0.21) the clamp stopped saturating and the sea
    // collapsed into a flat dark navy slab. Normalising against a daylight reference restores the
    // intended "how lit is the sky" meaning: full daylight still saturates to 1.0 (as before),
    // while dusk and night now genuinely dim.
    // Keep kOceanAmbientRef in step with GetAmbientForTime's daytime peak in GameState.cpp.
    const float kOceanAmbientRef = 0.25;
    return max(saturate((float3)GetAmbient(N) / kOceanAmbientRef), 0.03);
}

float3 seaGetColor(
    float3 worldPos,
    float3 N,
    float3 V,
    float3 sunDir,  float3 sunColor,
    float3 moonDir, float3 moonColor,
    float  shadowTerm,
    float3 underwaterColor,
    float3 volumeColor,
    float2 pixelPos,
    float  dist,
    float3 ambient,     // OceanAmbientFactor(N) * sceneAO, computed by the caller
    float  sceneAO,     // camera AO buffer at this pixel (1 = unoccluded)
    float  specSlopeVar, // unresolved + sub-pixel slope variance (specular AA), from main
    out float glintLum)  // luminance of the sun+moon glint, for the alpha floor in main
{
    // PHYSICAL Schlick Fresnel for an air/water interface (F0 = 0.02).
    //
    // The previous pair — min(f*f*f, 0.5) then max(f, 0.06) — is why the sea never reflected
    // anything. At a strategy-camera angle (~40 deg above the surface) dot(N,V) is ~0.65, so
    // the cube term lands at ~0.04 and the 0.06 floor pinned the blend to SIX PERCENT, flat,
    // across the whole visible sea. The 0.5 cap then removed exactly the grazing-angle range
    // where real water turns into a mirror of the sky — the bright band toward the horizon
    // that reads as "water" in every reference photo. Schlick with no cap and no floor gives
    // ~2 % looking straight down (correct: water really is nearly non-reflective there) and
    // ramps to 1.0 at the horizon.
    float fresnel = fresnelSchlick(saturate(dot(N, V)), 0.02);

    float3 R = reflect(-V, N);

    // --- Sky / probe: the fallback, and the only source for rays that leave the screen ---
    // Sun disc OFF (socrep 2026-10-04): the sun is the analytic, anti-aliased specular lobe at the
    // end of this function. The disc is a ~0.5 deg HDR spot and on a wavy normal a pixel either
    // hits it or not — the per-pixel flashes that read as the glint "flickering by itself".
    const bool environment = !UsesExclusiveGI();
    float3 reflected = environment ? GetDynamicSkyColor(R, false, false, false) : 0.0;
    [branch]
    if (environment && GetScene().globalprobe >= 0)
    {
        TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        // Blur the probe with distance: a far tile covers many wave periods, so its reflection is
        // an AVERAGE over them, not a mirror. Doing it on the reflection (here) rather than on the
        // normal is what lets the per-octave wave LOD in main keep the long swells intact.
        float probeMip = 2.0 + saturate(dist * 0.0006) * 3.0;
        half3 probeColor = cubemap.SampleLevel(sampler_linear_clamp, R, probeMip).rgb;
        reflected = lerp(reflected, (float3)probeColor, 0.35);
    }

    // --- SCREEN-SPACE AO. Every other surface in the frame (terrain, roads, meshes, snow)
    // scales its occlusion by the camera AO buffer; the sea did not, so water in a bay, under
    // a pier or beside a cliff was lit as open sea and read as a flat sheet pasted over the
    // scene. The caller samples it (main needs it for the foam too) so it can dim BOTH the
    // ambient body colour below and the ambient half of the reflection (sky + probe) — never
    // SSR/planar, which are real captures.
    reflected *= lerp(1.0, sceneAO, 0.8);

    // --- Screen-space reflection: terrain, buildings, trees — everything actually on screen.
    // Falls back to the sky above wherever the ray misses or leaves the frame.
    //
    // PERF: gated by VIEW distance (oceanSSRFadeDistance). The open sea fills most of the frame at
    // a city-builder camera angle, and every one of those pixels was paying for a 24-step march
    // whose result, out at the horizon, is a fogged sub-pixel smear the planar/probe fallback
    // already covers. 0 = no gate (previous behaviour).
    const float ssrDistFade = (oceanSSRFadeDistance > 0.0)
        ? 1.0 - smoothstep(oceanSSRFadeDistance * 0.7, oceanSSRFadeDistance, dist)
        : 1.0;
    [branch]
    if (environment && oceanSSRSteps > 0 && ssrDistFade > 0.001)
    {
        WaterSSRResult ssr = WaterScreenSpaceReflection(
            worldPos, R, pixelPos,
            oceanSSRMaxDistance, oceanSSRThickness, (uint)oceanSSRSteps);
        reflected = lerp(reflected, ssr.color, ssr.confidence * ssrDistFade);
    }

    // --- Planar reflection: the real mirror, applied LAST so it wins over SSR.
    // SSR can only return fragments that were already on screen, so a mountain reflects as a
    // smear of whatever the main view happened to show of it and anything above the top of the
    // frame reflects as nothing. The planar pass re-renders the scene from the mirrored camera,
    // so the whole silhouette is there. The ocean sits exactly on the reflection plane, hence
    // planeTolerance = 0 (no off-plane fade needed).
    //
    // DISTANCE LOD (oceanPlanarFadeDistance / oceanPlanarMaxLod): the mirror is rendered at a
    // FIXED fraction of the screen, so the further the water the fewer reflection texels there
    // are per surface metre — mip 0 out there is undersampling that shimmers and crawls. The mip
    // read ramps up with distance and reaches oceanPlanarMaxLod at oceanPlanarFadeDistance.
    //
    // THE FAR CASCADE IS ALWAYS ON (socrep 2026-09-12). The sample used to be DROPPED at the fade
    // distance (weight 1 -> 0 over its last quarter), handing the far sea to the probe/sky
    // reflection. That hand-off was visible: a mirror that stops at N km reads as "the water out
    // there does not reflect", however soft the ramp. So the weight no longer fades — beyond the
    // fade distance the TOP MIP of the reflection chain (the coarsest cascade, a distance-blurred
    // average of the mirrored scene) is kept at full strength all the way to the horizon. The
    // fade distance is now purely the point where the mip ramp saturates. The CPU side matches:
    // the pass ladder holds its coarsest divider past its far distance instead of skipping the
    // pass — see GameState::UpdateWaterPlanarReflectionRequest.
    [branch]
    if (environment && oceanPlanarStrength > 0.001)
    {
        const float planarLod = (oceanPlanarFadeDistance > 0.0)
            ? oceanPlanarMaxLod * saturate(dist / oceanPlanarFadeDistance)
            : 0.0;
        const float4 planar = WaterPlanarReflection(worldPos, N, oceanPlanarDistortion, 0.0, planarLod);
        reflected = lerp(reflected, planar.rgb, planar.a * oceanPlanarStrength);
    }

    // Wrapped diffuse — subsurface scatter stays visible at grazing angles
    float sunDiff  = pow(saturate(dot(N, sunDir)  * 0.4 + 0.6), 80.0) * shadowTerm;
    float moonDiff = pow(saturate(dot(N, moonDir) * 0.4 + 0.6), 80.0);

    float3 seaWater  = oceanWaterColor.rgb;
    // `ambient` = OceanAmbientFactor(N) * sceneAO, handed in by main (shared with the foam).
    float3 color = volumeColor;
    [branch]
    if (environment)
    {
        float3 refracted = underwaterColor * ambient;
        refracted += sunDiff  * saturate(sunColor)  * seaWater * 0.12;
        refracted += moonDiff * saturate(moonColor) * seaWater * 0.06;
        color = lerp(refracted, reflected, saturate(fresnel * oceanReflectionStrength));
        float atten = max(1.0 - dist * dist * 0.000004, 0.0);
        color += seaWater * (worldPos.y - oceanLevelY) * 0.05 * atten;
    }

    // Specular — tight Phong R-lobe, ANTI-ALIASED (socrep 2026-10-04): the exponent is widened by
    // the slope variance the pixel cannot resolve (OceanEffectiveSpecPower), and the normalisation
    // follows the widened exponent, so the glint keeps its energy and spreads into a stable patch
    // instead of flashing pixels. That is also why the old distance fade
    // exp(-(dist-300)*0.0008) is gone: it existed only to hide the aliasing, and it erased the
    // far glitter path along with it.
    // Scaled by oceanSpecularStrength, NOT oceanReflectionStrength: the latter is now the
    // physical Fresnel multiplier and sits at 1.0, which would have made the sun glitter 40 %
    // brighter as a side effect of fixing the reflections.
    //
    // HDR GLINT (socrep 2026-10-04, pass 2 — "the glint vanished"). The term used to be
    // saturate(sunColor) * (n+8)/(8π) * 0.22: the sun's colour CLAMPED to 1 although
    // GetSunColor() carries the light intensity (~3 at noon), times a Blinn-Phong normalisation on
    // an R-lobe (4x too small). That was tolerable only because the sky's own sun disc (HDR,
    // thousands) sat on top of it — and pass 1 removed that disc, so what was left was a dim
    // smudge. Now it is radiance-consistent: sun irradiance (HDR) x Phong R-lobe normalisation
    // (n+2)/(2π) x Fresnel, with a floor standing in for the sub-pixel facets that face the
    // sun more steeply than the averaged normal (OCEAN_GLINT_FRESNEL_FLOOR).
    const float sPowBase = max(oceanSpecularPower * 8.0, 256.0);
    const float glintF   = fresnel + OCEAN_GLINT_FRESNEL_FLOOR;
    float sPow = OceanEffectiveSpecPower(sPowBase, specSlopeVar);
    float sNrm = (sPow + 2.0) / (2.0 * SEA_PI);
    const float3 sunGlint = sunColor * pow(max(dot(R, sunDir), 0.0), sPow) * sNrm * glintF
                          * shadowTerm * oceanSpecularStrength;

    float mPow = OceanEffectiveSpecPower(max(sPowBase * 0.15, 32.0), specSlopeVar);
    float mNrm = (mPow + 2.0) / (2.0 * SEA_PI);
    const float3 moonGlint = moonColor * pow(max(dot(R, moonDir), 0.0), mPow) * mNrm * glintF
                           * oceanSpecularStrength;

    color += sunGlint + moonGlint;
    // Glint is reflected at the INTERFACE — the caller floors the alpha with it so shallow,
    // nearly transparent water still shows the sun.
    glintLum = dot(sunGlint + moonGlint, float3(0.2126, 0.7152, 0.0722));

    return color;
}

// ─── Main ────────────────────────────────────────────────────────────────────
[earlydepthstencil]
float4 main(OceanPixelInput input) : SV_TARGET
{
    // ── DEBUG WIREFRAME (oceanWireframe != 0) ─────────────────────────────────
    // Flat colour keyed by the node's CDLOD level, before ANY shading and before the depth
    // discard: what is on screen is exactly the geometry the quadtree emitted (the C++ side draws
    // this with a WIREFRAME-fill PSO). Nodes over land never get here — they are removed by the
    // coverage cull before the vertex shader — and lines under the terrain are hidden by the
    // depth test, so the picture is "the sea mesh as rasterised".
    [branch]
    if (oceanWireframe != 0)
    {
        static const float3 kLodPalette[8] = {
            float3(1.00, 0.15, 0.15),   // LOD0 red     — full terrain density (4 m quads)
            float3(1.00, 0.55, 0.10),   // LOD1 orange  — 8 m
            float3(1.00, 1.00, 0.15),   // LOD2 yellow  — 16 m
            float3(0.20, 1.00, 0.25),   // LOD3 green   — 32 m
            float3(0.20, 0.95, 1.00),   // LOD4 cyan    — 64 m
            float3(0.25, 0.40, 1.00),   // LOD5 blue    — 128 m
            float3(0.80, 0.30, 1.00),   // LOD6 violet  — 256 m
            float3(1.00, 1.00, 1.00),   // LOD7 white   — 512 m
        };
        return float4(kLodPalette[min(input.lodLevel, 7u)], 1.0);
    }

    // Per-pixel depth from heightmap — eliminates staircase from vertex-interpolated depth.
    // Falls back to oceanMaxVisibleDepth in open ocean (no heightmap or outside terrain bounds).
    // tUV / terrainUVValid are HOISTED out of the branch: the shore-foam block far below now
    // computes the terrain slope from this same texel (it used to arrive interpolated from the
    // VS, at a cost of 3 heightmap fetches per vertex over the entire sea — see
    // oceanCDLOD_Common.hlsli). Keeping the UV alive costs 2 registers; recomputing it there
    // would cost the same math twice.
    float  pixelDepth     = oceanMaxVisibleDepth;
    float2 tUV            = float2(0.0, 0.0);
    float  terrainEnc     = 0.0;   // the centre heightmap sample, kept for the foam slope below
    int    terrainEncMap  = oceanTerrainHeightmapIndex; // the map terrainEnc came from (foam taps the same)
    bool   terrainUVValid = false;
    [branch]
    if (oceanTerrainHeightmapIndex >= 0)
    {
        tUV = float2(
            (input.worldPos.x - terrainOriginX) * terrainInvSizeX,
            (input.worldPos.z - terrainOriginZ) * terrainInvSizeZ);
        terrainUVValid = all(saturate(tUV) == tUV);
        [branch]
        if (terrainUVValid)
        {
            terrainEnc     = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)]
                                 .SampleLevel(sampler_linear_clamp, tUV, 0);
            float terrainY = terrainYMin + terrainEnc * terrainYRange;
            pixelDepth     = clamp(oceanLevelY - terrainY, 0.0, oceanMaxVisibleDepth);

            // ── SHORELINE REFINEMENT (socrep 2026-10-05) ──────────────────────────────────
            // The 512^2 mirror is 32 m/texel on a 16 km map (128 m on a 65 km one): bilinear across
            // such texels drew the coast tens of metres off the real one, and it was the depth this
            // shader DISCARDED by — the gap between the sea and a rock or a beach. Wherever the
            // mirror does not already say "open sea" (clamped to oceanMaxVisibleDepth), re-read the
            // depth from the terrain's own full-resolution heightmap (same uv, same encode). Open
            // sea is skipped, so the extra fetch (and its cache misses on a mip-less 4k map) is paid
            // only along coasts.
            [branch]
            if (oceanTerrainFullHeightmapIndex >= 0 && pixelDepth < oceanMaxVisibleDepth)
            {
                terrainEnc    = bindless_textures_float[descriptor_index(oceanTerrainFullHeightmapIndex)]
                                    .SampleLevel(sampler_linear_clamp, tUV, 0);
                terrainEncMap = oceanTerrainFullHeightmapIndex;
                pixelDepth    = clamp(oceanLevelY - (terrainYMin + terrainEnc * terrainYRange),
                                      0.0, oceanMaxVisibleDepth);
            }
        }
    }

    float3 V        = normalize(GetCamera().position - input.worldPos);
    float  dist     = length(GetCamera().position - input.worldPos);
    float2 screenUV = input.pos.xy * GetCamera().internal_resolution_rcp;

    // ── VISIBLE WATER COLUMN from the scene depth buffer (socrep 2026-10-05: hoisted, and it now
    //    also decides the DISCARD) ───────────────────────────────────────────────────────────────
    // The opaque surface behind this pixel is reconstructed from texture_lineardepth (terrain
    // included): along the same view ray, by similar triangles, it lies dist*sceneZ/waterZ from the
    // camera, and its vertical distance below this (wave-displaced) water point is
    // (that - dist)*V.y. It is exactly 0 at the rendered intersection.
    // A sea fragment only reaches this shader if it PASSED the depth test, i.e. it lies in front of
    // the rendered terrain — so "the heightmap says this point is dry" can only be wrong about what
    // is on screen (a coarse/morphed far CDLOD level, the mirror's resolution). The old
    // `pixelDepth < 0.001 -> discard` cut the sea exactly there: a strip of bare seabed between the
    // water and the coast. With a valid scene sample the rendered geometry is the judge; the
    // heightmap rule remains only where there is no scene behind the pixel (sky, outside the map,
    // camera under the surface) — which is also the guard if the terrain ever misses the prepass.
    bool  sceneValid    = false;
    float sceneVertical = 0.0;
    [branch]
    if (GetCamera().texture_lineardepth_index >= 0 && V.y > 0.001)
    {
        const float sceneZ = texture_lineardepth.SampleLevel(sampler_point_clamp, screenUV, 0) * GetCamera().z_far;
        const float waterZ = mul(GetCamera().view, float4(input.worldPos, 1.0)).z;
        [branch]
        if (sceneZ < GetCamera().z_far * 0.99 && waterZ > 1e-3)
        {
            const float sceneRay = dist * sceneZ / waterZ;
            sceneVertical = max(sceneRay - dist, 0.0) * V.y;
            sceneValid    = true;
        }
    }
    // Use the rendered intersection for both coverage and its screen-space width.
    const float shoreDepth = sceneValid ? sceneVertical : pixelDepth;
    const float shoreDepthPerPixel = fwidth(shoreDepth) / max(input.shadingRateScale, 1.0);
    const float sketchDepthPx = fwidth(pixelDepth);
    if (shoreDepth < 0.001)
        discard;

    // ── PLANNING SKETCH — same contract as waterSurfacePS ─────────────────────
    // Flat display-exact category colour, alpha = a screen-width shore ramp (the filter draws
    // the shoreline where this colour stops). Derivative in uniform flow, before the branch.
    [branch]
    if (oceanSketchMode != 0)
    {
        const float shoreBand = max(sketchDepthPx * 2.5, 0.02);
        const float aSketch   = smoothstep(0.0, shoreBand, pixelDepth);
        return float4(SocrepDisplayToScene(SKETCH_CAT_WATER_RGB, oceanSketchExposure, oceanSketchTonemap),
                      aSketch);
    }

    float cosViewAngle = max(abs(V.y), 0.15);
    float opticalDepth = pixelDepth / cosViewAngle;
    const bool environment = !UsesExclusiveGI();

    // ── Lighting ──────────────────────────────────────────────────────────────
    float3 sunDir    = (float3)GetSunDirection();
    float3 sunColor  = (float3)GetSunColor();
    float3 moonDir   = (float3)GetMoonDirection();
    float3 moonColor = (float3)GetMoonColor();

    // ── Normal ────────────────────────────────────────────────────────────────
    // Screen-space footprint + domain warp: both are per-pixel, both MUST be evaluated here in
    // uniform control flow (ddx/ddy) and then handed to every wave evaluation of this pixel.
    // Divided by the VRS rate of this node's draw: under RATE_2X2 the derivatives span two pixels,
    // and an uncorrected footprint would shift every wave LOD at the VRS partition line (a seam
    // that only became visible once the mid wave tier kept waves alive past ~1 km).
    const float  pixelWorld = WaterWavePixelFootprint(input.worldPos) / max(input.shadingRateScale, 1.0);
    // Wind clock (CPU-integrated, ShaderInterop_CDLODOcean.h): its RATE follows the wind.
    const float  waveTime   = 1.0 + oceanNormalTime;

    // The old distance term (exp(-dist*0.002), later floored at 0.30) scaled the FINISHED normal,
    // which is the wrong place: it cannot tell a 40 m swell from a 20 cm ripple, so it either
    // erased both (glassy mirror far out) or kept both (the sub-pixel octaves alias into moire —
    // the "water lost its mipmaps" look). The per-octave LOD inside WaterWaveHeight does the
    // honest thing instead: each octave is weighted by how many pixels its own period spans, so
    // long swells survive to the horizon and only the octaves that cannot be represented are
    // dropped. eps still grows with distance so the finite difference matches the footprint.
    //
    // WHOLE-CHAIN LOD on top of that (oceanWaveFadeFootprint): the per-octave rule alone never
    // fires for octave 0 inside the draw distance (a 39 m period is still several pixels wide at
    // 10 m/px), so on a wide shot the far sea kept paying the full chain — three WaterWaveHeight
    // evaluations, each a 5-octave loop — to draw a periodic lattice nobody can read as waves.
    // Past the footprint the surface converges to flat and the whole chain is skipped; the
    // reflection blur (probe mip + planar mip above) stands in for the lost roughness.
    //
    // THREE TIERS (waterWavesHF note 6): oceanWaveFadeFootprint now ends the NEAR tier only; up
    // to oceanWaveMidFootprint the sea keeps a coarse mid chain (first oceanWaveMidIterations
    // octaves, no dual chain) so the glitter does not stop at a ring ~110 m out, and only past
    // it does the surface go to the flat mirror.
    const WaterWaveTiers waveTiers = WaterWaveTierWeights(pixelWorld, oceanWaveFadeFootprint,
                                                          oceanWaveMidFootprint);
    float  waveH0 = 0.0; // centre wave height, reused by the foam block (see WaterWaveNormal)
    float3 N      = float3(0.0, 1.0, 0.0);
    [branch]
    if (waveTiers.alive > 0.001)
    {
        // Warp is per-pixel but takes no derivatives, so it lives inside the gate — skipping the
        // chain must skip its inputs too, or the "cheap" tier still pays two noise taps.
        //
        // VIEW-INDEPENDENT WARP (socrep 2026-10-06 — "the wave picture floats when I move the
        // camera"). The warp is a POSITIONAL displacement of the whole wave field (up to
        // oceanWaveWarpAmount metres). Its amplitude used to be keyed on the screen footprint twice:
        // the 2026-10-04 near gate (x (1 - nearWeight), i.e. zero up close, full past SEA WAVE
        // FLATTEN) and WaterWaveWarp's far boost (up to x3.5 with pixelWorld). A world point's
        // footprint changes with every camera move or turn, so its warp offset changed with it and
        // the crests slid across the water as the view moved — the distortion the user traced to the
        // FLATTEN slider (it sets where the near gate ramps). A displacement may only be a function
        // of the WORLD: the configured amount, everywhere, no boost (pixelWorld = 0 disables it).
        // A static gentle bend cannot be seen as a bend; only a moving one could.
        const float2 waveWarp = WaterWaveWarp(input.worldPos.xz, oceanWaveWarpAmount,
                                              oceanWaveWarpFrequency, 0.0);
        const WaterWaveParams waveParams = OceanWaveParams(pixelWorld, waveWarp, waveTiers.nearWeight);
        const float  seaEps = max(0.1, pixelWorld * 1.5);
        const float3 waveN  = WaterWaveNormal(input.worldPos.xz, waveTime, seaEps, waveParams, waveH0);
        N       = normalize(lerp(float3(0.0, 1.0, 0.0), waveN, waveTiers.alive));
        waveH0 *= waveTiers.alive; // foam crest pulse must fade with the waves that drive it
    }

    // ── Specular AA input (see OceanEffectiveSpecPower) ──────────────────────
    // Uniform flow (derivatives): N is defined on every lane after the branch above.
    // 1) sub-pixel: how much N changes across this pixel's quad;
    // 2) unresolved: the slope variance of the octaves the LOD has already dropped — a log ramp
    //    from OCEAN_RESOLVED_FOOTPRINT to the flat-mirror footprint (one octave dies per ~x3.8).
    const float3 dNdx = ddx(N);
    const float3 dNdy = ddy(N);
    const float  nVarScreen = min(OCEAN_SPEC_AA_SCALE * 0.25 * (dot(dNdx, dNdx) + dot(dNdy, dNdy)),
                                  OCEAN_SPEC_AA_MAX);
    const float  flatFootprint = (oceanWaveFadeFootprint > 0.0)
        ? 2.0 * max(oceanWaveMidFootprint, oceanWaveFadeFootprint) : 4.0;
    const float  lostFrac = saturate(log2(pixelWorld / OCEAN_RESOLVED_FOOTPRINT)
                                   / max(log2(flatFootprint / OCEAN_RESOLVED_FOOTPRINT), 0.5));
    // Squared: the octaves that die first are the finest and carry the least slope variance
    // (~0.84x the previous octave each), so the loss is back-loaded toward the mirror tier.
    const float  specSlopeVar = nVarScreen + OCEAN_UNRESOLVED_SLOPE_VAR * lostFrac * lostFrac;

    // ── Shadow ────────────────────────────────────────────────────────────────
    float shadowTerm = 1.0;
    [loop]
    for (uint lightIdx = directional_lights().first_item();
             lightIdx < directional_lights().end_item(); ++lightIdx)
    {
        ShaderEntity light = load_entity(lightIdx);
        if (!light.IsCastingShadow()) continue;
        [loop]
        for (min16uint cascade = 0; cascade < light.GetShadowCascadeCount(); ++cascade)
        {
            const float4x4 casc_proj = load_entitymatrix(light.GetMatrixIndex() + cascade);
            float3 spos = mul(casc_proj, float4(input.worldPos, 1.0)).xyz;
            float3 suv  = clipspace_to_uv(spos);
            if (is_saturated(suv))
            {
#ifdef DISABLE_SOFT_SHADOWMAP
                shadowTerm = (float)shadow_2D(light, spos.z, suv.xy, cascade).x;
#else
                shadowTerm = (float)shadow_2D(light, spos.z, suv.xy, cascade, uint2(input.pos.xy)).x;
#endif
                break;
            }
        }
        break;
    }

    // ── Underwater color ──────────────────────────────────────────────────────
    // Three bands (shore → shallow → deep) driven by the TRUE water depth, not the optical
    // one: the turquoise shelf a reference photo shows at the waterline is a function of how
    // much water is above the sand, and opticalDepth stretches with the view angle, which made
    // the band vanish the moment the camera tilted down.
    // ── Biome tint (socrepBiomeTintHF) ────────────────────────────────────────
    // Same split as waterSurfacePS: the BODY colours take the biome palette in full, the
    // light refracted through the water takes half, reflection/foam/specular none. tUV is
    // the terrain uv already computed for the shore depth; outside the terrain (open sea
    // beyond the map) it is clamped, so the far sea keeps the colour of the nearest edge
    // instead of snapping back to the untinted palette.
    const float3 biomeTint = EvalBiomeTint(oceanBiomeMapIndex, tUV,
                                           oceanBiomeTint0, oceanBiomeTint1,
                                           oceanBiomeTint2, oceanBiomeTint3,
                                           oceanBiomeTintStrength);
    const float4 tintedWater = float4(oceanWaterColor.rgb * biomeTint, oceanWaterColor.a);
    const float4 tintedDeep  = float4(oceanDeepWaterColor.rgb * biomeTint, oceanDeepWaterColor.a);
    const float3 refractTint = lerp(float3(1, 1, 1), biomeTint, 0.5);

    float4 baseWaterColor  = calculateWaterColor3(
        pixelDepth, oceanShoreColor.rgb * biomeTint, oceanShoreColor.a,
        tintedWater, tintedDeep, oceanMaxVisibleDepth);
    float3 underwaterColor = baseWaterColor.rgb;

    // Ripple caustics — always active in shallow water, regardless of refraction.
    // shallowVis → 0 once opticalDepth exceeds 40 % of the max visible depth.
    float  shallowVis   = 1.0 - saturate(opticalDepth / (oceanMaxVisibleDepth * 0.4));
    float2 rippleOffset = float2(0.0, 0.0);
    [branch]
    if (shallowVis > 0.001)
    {
        // WORLD-space domain (socrep 2026-10-06). It was screenUV, i.e. the caustic pattern was
        // painted on the SCREEN: it slid across the seabed with every pan and spun with every turn
        // of the camera — part of "the water picture floats with the camera". RIPPLE_WORLD_SCALE
        // keeps the cell size of the old look at a typical coastal framing (~20 m per unit).
        float  rTime = oceanTime * 1.3;
        float2 rc    = input.worldPos.xz * RIPPLE_WORLD_SCALE;
        float  rcc1  = rippleWave(rc, rTime);
        float2 rUV2  = rc + float2(1.0 / RIPPLE_DELTA, 0.0);
        float  rdx   = RIPPLE_EMBOSS * (rcc1 - rippleWave(rUV2, rTime)) / RIPPLE_DELTA;
        rUV2         = rc + float2(0.0, 1.0 / RIPPLE_DELTA);
        float  rdy   = RIPPLE_EMBOSS * (rcc1 - rippleWave(rUV2, rTime)) / RIPPLE_DELTA;
        rippleOffset = float2(rdx, rdy) * 5.0 * shallowVis;

        // Light caustic brightening on the water body color — always visible
        float caustic = pow(saturate(rcc1 * 0.5 + 0.5), 3.0);
        underwaterColor *= 1.0 + caustic * 0.45 * shallowVis;
    }

    // PERF (depth gate): what comes back from the refraction fetch is immediately weighted by
    // calculateExtinction() == exp(-opticalDepth * oceanExtinctionColor). Past the depth where the
    // SLOWEST-decaying channel drops under one 8-bit step the sample cannot change the pixel by a
    // representable amount, so the fetch (a full rtSceneCopy read + a UV perturb + the blend) is
    // pure waste — and on a city-builder camera that is nearly EVERY water pixel on screen: the
    // gate below fires at ~7.9 m with the shipped extinction (0.70,0.80,0.90) while the open sea
    // sits at oceanMaxVisibleDepth == 25 m. The cutoff is derived from the CB rather than hardcoded
    // so retuning the extinction colour moves it automatically; ln(255) = 5.545.
    const float refrCutoff = 5.545 / max(min(min(oceanExtinctionColor.r, oceanExtinctionColor.g),
                                             oceanExtinctionColor.b), 0.02);
    const float2 refrOffset = (N.xz * oceanRefractionStrength * 0.1 + rippleOffset) * saturate(shoreDepth);
    [branch]
    if (environment && oceanRefractionStrength > 0.001 && opticalDepth < refrCutoff &&
        GetCamera().texture_refraction_index >= 0)
    {
        float3 refracted = SampleWaterSceneRefraction(GetCamera().texture_refraction_index,
                                                      screenUV, refrOffset, input.pos.z);
        float3 extinction = calculateExtinction(opticalDepth, oceanExtinctionColor);
        underwaterColor   = refracted * refractTint * extinction + baseWaterColor.rgb * (1.0 - extinction);
    }

    // ── Ambient factor + screen-space AO (shared by the body shading and the foam) ─────
    float sceneAO = 1.0;
    [branch]
    if (GetCamera().texture_ao_index >= 0)
    {
        sceneAO = (float)bindless_textures_half4[descriptor_index(GetCamera().texture_ao_index)]
                    .SampleLevel(sampler_linear_clamp, screenUV, 0).r;
    }
    const float reflectionWeight = saturate(fresnelSchlick(saturate(dot(N, V)), 0.02) * oceanReflectionStrength);
    float3 ambient;
    WaterColumnLighting waterColumn = (WaterColumnLighting)0;
    [branch]
    if (environment)
        ambient = OceanAmbientFactor(N) * sceneAO;
    else
    {
        ambient = WaterVolumeIndirect(input.worldPos) * lerp(sceneAO, 1.0, saturate(shoreDepth * 0.5));
        waterColumn = ShadeWaterColumn(min(shoreDepth, oceanMaxVisibleDepth), oceanExtinctionColor,
                                       baseWaterColor.rgb, V.y, reflectionWeight, shadowTerm, ambient,
                                       sunDir, sunColor, moonDir, moonColor);
    }

    // ── Seascape shading everywhere ───────────────────────────────────────────
    float  glintLum   = 0.0;
    float3 finalColor = seaGetColor(
        input.worldPos, N, V,
        sunDir, sunColor, moonDir, moonColor,
        shadowTerm, underwaterColor, waterColumn.color,
        input.pos.xy, dist,
        ambient, sceneAO, specSlopeVar, glintLum);

    // ── Alpha — Beer-Lambert extinction ───────────────────────────────────────
    // 1 - exp(-k*x): at x=0 → fully transparent; at x=maxDepth → ~0.97 opaque.
    float beerAlpha = 1.0 - exp(-opticalDepth / max(oceanMaxVisibleDepth, 0.001) * OCEAN_EXTINCTION_SCALE);
    float alpha = environment ? max(saturate(beerAlpha), saturate(pixelDepth) * 0.3) : waterColumn.opacity;
    // Reflectance alpha floor. A water surface reflects at its INTERFACE, so the reflected
    // share of the pixel is opaque no matter how little water is underneath. Without this the
    // Beer-Lambert alpha multiplied the grazing-angle mirror band away exactly where it is
    // strongest — over shallow shelves and out toward the horizon, where opticalDepth is small
    // — and the Fresnel fix above would have stayed invisible there.
    if (environment)
        alpha = max(alpha, reflectionWeight);
    // Same reasoning for the sun glint: it is interface reflection, so it is opaque too.
    alpha  = max(alpha, saturate(glintLum));

    // Geometric coverage bounds the opacity of the liquid, foam and refracted scene.
    float coverage = saturate(1.0 - (dist - GetCamera().z_far * 0.7) / (GetCamera().z_far * 0.3));
    coverage *= smoothstep(0.0, 0.05, input.uv.x) * smoothstep(1.0, 0.95, input.uv.x)
              * smoothstep(0.0, 0.05, input.uv.y) * smoothstep(1.0, 0.95, input.uv.y);
    // ── TRUE SHORE DEPTH from the scene depth buffer ──────────────────────────────────────────
    // The visible waterline is cut by the DEPTH TEST against the real terrain mesh, so every shore
    // fade below runs on the water column measured against that mesh (sceneVertical, computed at
    // the top of main): it reaches exactly 0 at the rendered intersection, and objects standing in
    // the water (piers, pillars) get the same soft contact edge.
    // 2026-10-05: no longer min(pixelDepth, sceneVertical). With the min, a heightmap that thought
    // the point dry (coarse far CDLOD level, mirror resolution) zeroed the alpha of water the camera
    // plainly sees over the seabed — the same gap as the old discard, only transparent instead of
    // cut. The heightmap is the fallback only where there is no scene sample.

    // Smooth shore edge: fades alpha from 0 to 1 over SHORE_FADE_WIDTH metres
    coverage *= smoothstep(0.0, SHORE_FADE_WIDTH, shoreDepth);

    // ── Shore foam — random patches at the ocean-terrain boundary ─────────────
    // PERF: distance-gated (oceanFoamFadeDistance) and the crest pulse reuses waveH0 from
    // WaterWaveNormal — the old WaterWaveHeight call here was a whole extra octave chain for a
    // value already computed one screen of code above.
    // SCREEN-WIDTH FLOOR (same reasoning as waterSurfacePS): oceanFoamThreshold is a DEPTH, so
    // the band's width on screen is (threshold / slope) and it goes sub-pixel exactly where the
    // camera usually is — far away. shoreDepthPerPixel is the depth one pixel spans, so scaling
    // it by the wanted pixel width keeps the surf line readable at any distance/slope.
    // Clamped for the same reason as the water PS: a silhouette in the quad spikes fwidth and
    // would grow the band into a halo instead of a shoreline.
    const float kFoamMinPixels = 2.5;
    const float foamThr = clamp(shoreDepthPerPixel * kFoamMinPixels,
                                oceanFoamThreshold, oceanFoamThreshold * 6.0);
    // shoreDepth (scene depth buffer), not pixelDepth: the surf hugs the waterline that is
    // actually rendered instead of the coarse depth map's idea of it.
    float foamDepthFade = saturate(1.0 - shoreDepth / max(foamThr, 0.001));
    // Distance gate drops only the FBM detail now, not the foam: far shorelines keep a clean rim.
    const float foamDistFade = (oceanFoamFadeDistance > 0.0)
        ? 1.0 - smoothstep(oceanFoamFadeDistance * 0.75, oceanFoamFadeDistance, dist)
        : 1.0;
    // The finest foam noise has a period of about 1.1 m. Fade it as it approaches subpixel size.
    const float foamDetail = min(foamDistFade, 1.0 - smoothstep(0.33, 0.825, pixelWorld));
    [branch]
    if (foamDepthFade > 0.001 && oceanFoamIntensity > 0.001)
    {
        // Flat rim — the far-field look. THINNER than the near-field average on purpose
        // (0.80 -> 0.55): past the FBM gate every pixel of the band used to get the full 0.80,
        // while the near field averages the noise (mean ~0.55) — so the surf line got visibly
        // BRIGHTER the moment it was far enough to lose its detail, and read as a glowing
        // white outline from any strategy-camera distance.
        const float kFoamRimFar = 0.55;
        float foamNoise = kFoamRimFar;
        [branch]
        if (foamDetail > 0.001)
        {
            float2 worldXZ = input.worldPos.xz;
            float  ft      = oceanTime * 0.35;

            // Two-scale FBM: slow large drift + faster fine texture
            float noiseA = fbm(worldXZ * 0.20 + float2( ft,        ft * 0.55), 3);
            float noiseB = fbm(worldXZ * 0.45 + float2(-ft * 0.70, ft * 0.30), 2);
            foamNoise = lerp(kFoamRimFar, saturate(noiseA * 0.55 + noiseB * 0.45 + 0.25), foamDetail);
        }

        // Sync with wave crests: foam surges when a crest reaches the shore
        // Keyed on the LIVE ripple height: a calm sea's ripples barely pulse the surf, a storm's do.
        const float pulseH = (oceanNormalHeight > 0.0) ? oceanNormalHeight : SEA_HEIGHT;
        float wavePulse = smoothstep(0.0, pulseH * 0.6, waveH0) * foamDetail;

        // Terrain slope at the waterline. This USED to arrive as an interpolated VS output, which
        // meant three heightmap SampleLevel calls on every vertex of the whole sea to serve a term
        // read only inside this branch — a band a couple of metres of depth wide. Here it is TWO
        // taps (the centre one is terrainEnc, already fetched for pixelDepth), on foam pixels
        // only, and per-pixel rather than a 32x32-grid interpolation of the slope.
        float depthGradient = 0.0;
        [branch]
        if (terrainUVValid)
        {
            // Same map the centre tap terrainEnc came from (the full-res one near coasts since
            // 2026-10-05) — mixing the two would turn their resolution difference into "slope".
            const float gStep = 0.005;
            const float hXn = bindless_textures_float[NonUniformResourceIndex(descriptor_index(terrainEncMap))]
                                  .SampleLevel(sampler_linear_clamp, tUV + float2(gStep, 0), 0);
            const float hZn = bindless_textures_float[NonUniformResourceIndex(descriptor_index(terrainEncMap))]
                                  .SampleLevel(sampler_linear_clamp, tUV + float2(0, gStep), 0);
            const float dX = abs(hXn - terrainEnc) * terrainYRange;
            const float dZ = abs(hZn - terrainEnc) * terrainYRange;
            depthGradient  = saturate(max(dX, dZ) * 1.5);
        }

        // Steeper terrain gradient → sharper, more persistent foam band
        float edgeSharp = smoothstep(0.0, 0.7, foamDepthFade)
                        * (1.0 + depthGradient * 2.0);

        float foamAmt = saturate((foamNoise * 0.65 + wavePulse * 0.35) * edgeSharp)
                      * oceanFoamIntensity;

        // LIT foam. The colour used to be the bare albedo (0.94, 0.97, 1.0) — no sun, no sky,
        // no shadow — so the surf stayed noon-white at midnight and inside every cliff shadow
        // while the sea around it went dark: a glowing outline of the coast. Foam is a diffuse
        // white sheet on the surface, so it is lit like the water BODY next to it: the same
        // AO-scaled sky factor (1.0 at noon, ~0.03..0.1 at night), plus the shadowed wrapped
        // sun and the moon, in the same LDR-saturated units seaGetColor uses. Saturated so the
        // noon look is unchanged (factor 1.0) and the foam can never exceed its albedo.
        const float  foamSun  = saturate(dot(N, sunDir)  * 0.5 + 0.5) * shadowTerm;
        const float  foamMoon = saturate(dot(N, moonDir) * 0.5 + 0.5);
        const float3 foamLight = saturate(ambient
                                        + saturate(sunColor)  * foamSun  * 0.35
                                        + saturate(moonColor) * foamMoon * 0.15);
        const float3 foamColor = float3(0.94, 0.97, 1.0) * foamLight;

        WaterCompositeFoam(finalColor, alpha, foamColor, foamAmt * foamDepthFade);
    }

    // ── FINAL shore fade — the soft waterline ────────────────────────────────
    // This ramp uses the width of the foam band so the surf and the water thin together.
    // FAR SHORE SOFTENING (socrep 2026-10-04). The band above is ~2.5 px wide by construction, so a
    // coast seen from afar is a cut line between sand and sea — real shelves fade over a visible
    // stretch of shallow water. Once the wave detail is no longer resolved (from the end of the
    // near wave tier to the flat-mirror footprint) the ramp widens to oceanShoreFarSoftPx SCREEN
    // pixels: shoreDepthPerPixel is VRS-corrected like pixelWorld, so
    // N pixels of it is an N-pixel gradient at any distance and slope. Capped in DEPTH so a cliff
    // stays a cliff, and broken by a ~70 m noise so the softened edge is ragged, not a blur.
    // Pass 2: the ramp runs on shoreDepth (scene depth buffer) — on pixelDepth it never reached 0
    // where the terrain mesh really cuts the water, which is why pass 1 changed nothing visible.
    float shoreBand = (oceanShoreFadeScale > 0.0) ? foamThr * oceanShoreFadeScale : 0.0;
    [branch]
    if (oceanShoreFarSoftPx > 0.0)
    {
        const float kShoreFarMaxBand = 8.0; // metres of water depth
        const float farRamp = smoothstep(2.0 * oceanWaveFadeFootprint, flatFootprint, pixelWorld);
        [branch]
        if (farRamp > 0.001)
        {
            const float ragged     = 0.65 + 0.70 * saturate(WaterWaveNoise(input.worldPos.xz * 0.015) * 0.5 + 0.5);
            const float farBand    = min(shoreDepthPerPixel * oceanShoreFarSoftPx, kShoreFarMaxBand) * ragged * farRamp;
            shoreBand = max(shoreBand, farBand);
        }
    }
    [branch]
    if (shoreBand > 0.0)
        coverage *= smoothstep(0.0, max(shoreBand, 0.01), shoreDepth);

    float4 result = float4(finalColor, alpha * coverage);
    const float refractionCoverage = (1.0 - alpha) * coverage;

    // ── Near-field refraction (waterNearRefractionHF) ─────────────────────────
    // The sea's base normal is flat up, so the whole tilt of N is wave slope. shoreDepth is the
    // RENDERED water column (0 at the visible waterline) → no shift there → seamless shoreline.
    WaterNearRefraction nearRefr = (WaterNearRefraction)0;
    [branch]
    if (environment || max3(waterColumn.transmission) > kWaterMinTransmission)
        nearRefr = SampleWaterNearRefraction(
            oceanNearRefrIndex, input.worldPos, input.pos.z, screenUV,
            -N.xz / max(N.y, 0.2), shoreDepth, dist,
            oceanNearRefrDistance, oceanNearRefrStrength, GetTime());
    if (!environment)
        TintWaterVolumeRefraction(nearRefr, waterColumn.transmission, screenUV,
                                  refrOffset, input.pos.z, oceanRefractionStrength, refractTint);

    // ── Sea ice — drifting floes (NOT a solid sheet) ──
    // Freeze locally at oceanFreezePoint, then break the cover into FLOES via a slow large-scale
    // noise mask so open-water "leads" remain between ice patches — unlike the dynamic-water ice
    // (lakes), which freezes solid. Colder water (freeze→1) grows the coverage toward a closed sheet.
    [branch]
    if (oceanTempFieldValid != 0)
    {
        float T      = SampleOceanTemp(input.worldPos.xz);
        float freeze = saturate((oceanFreezePoint - T) / max(oceanFreezeBand, 0.001));
        [branch]
        if (freeze > 0.001)
        {
            // Two-scale, slowly-advected floe mask: large slabs + ragged edges.
            float2 fc       = input.worldPos.xz;
            float  drift    = oceanTime * 0.01;
            float  floeN    = fbm(fc * 0.012 + drift, 4) * 0.7
                            + fbm(fc * 0.045 - drift, 3) * 0.3;
            // Threshold drops as it gets colder → more/closing ice; soft ragged floe edges.
            float  floeMask = smoothstep(0.40, 0.60, floeN + freeze * 0.30);
            float  effFreeze = freeze * floeMask;
            [branch]
            if (effFreeze > 0.001)
            {
                float4 ice = ComputeIceSurface(input.worldPos, V, input.pos.xy, input.uv,
                                               pixelDepth, effFreeze,
                                               oceanFresnelPower, ICE_LEGACY_REFL_SCALE, oceanSpecularPower,
                                               oceanMaxVisibleDepth, pixelWorld);
                result = lerp(result, ice, effFreeze);
                nearRefr.weight *= 1.0 - effFreeze; // floes do not wobble
            }
        }
    }

    // ── Fog / horizon haze ────────────────────────────────────────────────────
    // -V: GetFog takes the RAY direction (camera -> point); V here is point -> camera.
    half4 fogPart = GetFog(dist, GetCamera().position, -V);
    result.rgb    = lerp(result.rgb, fogPart.rgb, fogPart.a);

    // Near-field distorted see-through — after fog (the scene copy is already fogged).
    result = WaterCompositeNearRefraction(result, nearRefr, refractionCoverage);

    return saturateMediump(result);
}
