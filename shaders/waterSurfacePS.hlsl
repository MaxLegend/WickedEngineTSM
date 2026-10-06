#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"
#include "waterWavesHF.hlsli"
#include "waterFlowWavesHF.hlsli"
#include "waterReflectionHF.hlsli"
#include "waterNearRefractionHF.hlsli"
#include "lightingHF.hlsli"
#include "iceSurfaceHF.hlsli"
#include "socrepBiomeTintHF.hlsli"
#include "socrepDisplayInverseHF.hlsli"   // planning sketch: display-exact category colour
#include "socrepSketchHF.hlsli"

Texture2D<half4>  texture_waterFlow   : register(t1); // .x=depth, .y=freeze state, .zw=velXZ
Texture2D<float>  texture_waterHeight : register(t0);

// =============================================================================
// SEASCAPE WAVE SYSTEM
// The octave chain itself now lives in waterWavesHF.hlsli, shared with oceanCDLOD_PS — the two
// copies had already drifted apart (different iteration counts, amplitudes and frequencies), so
// a lake and the sea a hundred metres away read as two unrelated materials. Only the tuning
// constants stay local.
// =============================================================================
static const int      WTR_ITER   = 4;
static const float    WTR_HEIGHT = 0.35;
static const float    WTR_CHOPPY = 3.0;
static const float    WTR_SPEED  = 0.7;
static const float    WTR_FREQ   = 0.35;
static const float    WTR_PI     = 3.141592653;

// Base ripple amplitude the CB's waterFlowWaveStrength multiplies, in metres of wave height.
// Kept as a constant rather than exposed directly so the slider reads as a 0..2 "intensity"
// instead of a metre value whose useful range nobody can guess. Only the finite-difference
// NORMAL is built from it — the surface geometry is the simulation's, never displaced.
static const float    WTR_FLOW_BASE_AMPLITUDE = 0.45;
// How much of the grid normal the wave normal is allowed to replace. The legacy chain used
// 0.5; the flow field already scales its own amplitude by how much the water is moving, so it
// can be blended harder without turning a still lake into chop.
static const float    WTR_FLOW_NORMAL_BLEND   = 0.60;

WaterWaveParams FreshWaveParams(float pixelWorld, float2 warpOffset)
{
    WaterWaveParams p;
    // CB-driven octave count (WTR_ITER is the fallback for a zeroed CB) — see the ocean PS.
    p.iterations = (waterWaveIterations > 0) ? clamp(waterWaveIterations, 1, 6) : WTR_ITER;
    p.height     = WTR_HEIGHT;
    p.choppy     = WTR_CHOPPY;
    p.freq       = WTR_FREQ;
    p.warpOffset = warpOffset;
    p.dualRatio  = waterWaveDualRatio;
    p.dualAmount = waterWaveDualAmount;
    p.pixelWorld = pixelWorld;
    p.lodScale   = waterWaveLodScale;
    // Single-tier chain: the ocean's mid-tier fields (waterWavesHF note 6) set to "full near
    // chain", which is exactly the old evaluation. Dynamic water has no mid tier.
    p.midIterations = p.iterations;
    p.nearWeight = 1.0;
    p.nearDistort = 1.0; // dynamic water keeps its dual chain (the near-field gate is ocean-only)
    p.travel = float2(0.0, 0.0); // wind travel (waterWavesHF note 7) is ocean-only
    p.envelopeFixed = 0.0;       // legacy footprint-driven envelope (dynamic water unchanged)
    return p;
}

// =============================================================================
// LIQUID WATER SHADING — returns pre-fog (rgb, alpha). Caller applies fog once.
// =============================================================================
float4 ComputeWaterSurface(WaterPSInput input, float ppDepth, float2 flowVel,
                           out WaterNearRefraction nearRefr)
{
    float2 pixelUV = input.uv;
    float  edgeBlend = smoothstep(0.0, 1.0, saturate(ppDepth / 0.2));

    // Freshwater tint: a nudge toward muted green-teal so a river does not read as sea water.
    // The blend used to be a hardcoded 0.5 toward a hardcoded target ON TOP of a completely
    // different configured base colour, which is precisely why lakes and the ocean looked like
    // two unrelated liquids. Both now start from the same dark palette in water.json and the
    // blend is waterFreshTint (default 0.25), so the two only differ by the amount asked for.
    const float3 freshWater = float3(0.030, 0.070, 0.055); // muted green-teal, same value range
    const float  freshT = saturate(waterFreshTint);
    float4 wColor = float4(saturate(lerp(waterColor.rgb,     freshWater,        freshT)), waterColor.a);
    float4 wDeep  = float4(saturate(lerp(deepWaterColor.rgb, freshWater * 0.55, freshT)), deepWaterColor.a);

    // ── Biome tint ───────────────────────────────────────────────────────────
    // The BODY colours (shallow / deep / shore band) take the tint in full — that is the
    // water's own colour, and it is what reads as "tropical turquoise" vs "polar steel". The
    // light refracted THROUGH the water takes half of it: the ground under a clear shelf still
    // has to look like the ground. Reflection, foam and specular are left alone — the sky is
    // the same sky in every biome. Uses the heightmap uv, so it costs nothing extra to address.
    const float2 biomeUV   = (input.worldPos.xz - waterTerrainWorldMin) / waterTerrainWorldSize;
    const float3 biomeTint = EvalBiomeTint(waterBiomeMapIndex, biomeUV,
                                           waterBiomeTint0, waterBiomeTint1,
                                           waterBiomeTint2, waterBiomeTint3,
                                           waterBiomeTintStrength);
    wColor.rgb *= biomeTint;
    wDeep.rgb  *= biomeTint;
    const float3 shoreTintRGB = waterShoreColor.rgb * biomeTint;
    const float3 refractTint  = lerp(float3(1, 1, 1), biomeTint, 0.5);

    float3 V    = input.GetViewDir();
    float  dist = input.GetDistance();

    float cosViewAngle = max(abs(V.y), 0.15);
    float opticalDepth = ppDepth / cosViewAngle;
    float2 screenUV    = input.pos.xy * GetCamera().internal_resolution_rcp;

    // ── Lighting ─────────────────────────────────────────────────────────────
    float3 sunDir    = (float3)GetSunDirection();
    float3 sunColor  = (float3)GetSunColor();
    float3 moonDir   = (float3)GetMoonDirection();
    float3 moonColor = (float3)GetMoonColor();

    // ── Surface normal ───────────────────────────────────────────────────────
    // Two mutually exclusive wave systems, picked by waterFlowWaveMode (a CB value, so the
    // branch is uniform across the draw and only one path is ever executed):
    //   1 = FLOW-DRIVEN ripples built from the simulation's own per-cell velocity. This is
    //       the default and the reason this block was rewritten — see waterFlowWavesHF.hlsli.
    //   0 = the legacy Seascape octave chain shared with the ocean, kept only so the two can
    //       be compared side by side from the WATER panel.
    // pixelWorld and the warp offset are per-pixel and must be taken in UNIFORM flow.
    const float  pixelWorld = WaterWavePixelFootprint(input.worldPos);
    const float  waveTime   = 1.0 + time * WTR_SPEED;
    const float3 gridN      = normalize(input.normal);

    float  waveH0     = 0.0; // centre wave height, reused by the foam crest pulse below
    float  waveCrestH = max(WTR_HEIGHT * 0.6, 0.01); // height at which the crest pulse saturates
    float3 N          = gridN;

    [branch]
    if (waterFlowWaveMode != 0)
    {
        // ── FLOW-DRIVEN ──────────────────────────────────────────────────────
        // The still/moving split. `flowVel` is the bilinearly interpolated per-cell velocity
        // of the shallow-water solver; a cell whose 8 neighbours sit at the same water level
        // produces no net outflow, so its velocity decays toward zero and this lands on 0 —
        // which is exactly the "lake ⇒ level mirror" case. The ramp is a smoothstep, not a
        // test, so a settling pond calms down over a second instead of snapping flat.
        const float  flowSpeed  = length(flowVel);
        const float  fullSpeed  = max(waterFlowFullSpeed, waterFlowStillSpeed + 1e-4);
        const float  flowAmount = smoothstep(waterFlowStillSpeed, fullSpeed, flowSpeed);
        const float2 flowDir    = (flowSpeed > 1e-6) ? (flowVel / flowSpeed) : float2(0.0, 1.0);

        // LOD from the RIPPLE's own feature size, not the ocean's swell footprint — the
        // ripples are the only readable evidence that the water is moving.
        const float rippleScale = max(waterFlowWaveScale, 0.01);
        const float flowLod     = WaterFlowWaveDetailLOD(pixelWorld, rippleScale);

        const float amp = WTR_FLOW_BASE_AMPLITUDE * max(waterFlowWaveStrength, 0.0);
        waveCrestH = max(amp * 0.6, 0.01);

        [branch]
        if (flowLod > 0.001 && amp > 1e-5)
        {
            WaterFlowWaveParams fp;
            fp.dir            = flowDir;
            fp.amount         = flowAmount;
            fp.scale          = rippleScale;
            fp.amplitude      = amp;
            fp.stillAmp       = amp * saturate(waterFlowStillAmount);
            // Ripple FEATURES travelled per cycle, uniform for the whole draw. Deliberately not
            // a function of flowSpeed — see note 3 in waterFlowWavesHF.hlsli for the fold that
            // caused ("ripples build up distortion, then snap back").
            fp.travelFeatures = waterFlowTravel;
            fp.time           = time;

            const float  flowEps = max(0.05, pixelWorld * 1.5);
            const float3 flowN   = WaterFlowWaveNormal(input.worldPos.xz, flowEps, fp, waveH0);
            N       = normalize(lerp(gridN, flowN, WTR_FLOW_NORMAL_BLEND * edgeBlend * flowLod));
            // Crest foam must fade with the waves that drive it AND must not appear on still
            // water at all — waveH0 already carries flowAmount through fp.amplitude.
            waveH0 *= flowLod;
        }
    }
    else
    {
        // ── LEGACY SEASCAPE (A/B only) ───────────────────────────────────────
        // Per-octave LOD replaces the old whole-normal distance fade — see the long note in
        // oceanCDLOD_PS. Past waterWaveFadeFootprint metres per pixel no octave of the chain
        // is representable, so the surface falls back to the interpolated grid normal and the
        // three WaterWaveHeight evaluations are skipped outright.
        const float waveLod = WaterWaveDetailLOD(pixelWorld, waterWaveFadeFootprint);
        [branch]
        if (waveLod > 0.001)
        {
            // pixelWorld = 0: no footprint-driven warp boost. The warp DISPLACES the wave field, and a
            // view-dependent displacement makes the crests slide when the camera moves (2026-10-06,
            // same fix as oceanCDLOD_PS).
            const float2 waveWarp = WaterWaveWarp(input.worldPos.xz, waterWaveWarpAmount,
                                                  waterWaveWarpFrequency, 0.0);
            const WaterWaveParams waveParams = FreshWaveParams(pixelWorld, waveWarp);
            const float  seaEps = max(0.05, pixelWorld * 1.5);
            const float3 waveN  = WaterWaveNormal(input.worldPos.xz, waveTime, seaEps, waveParams, waveH0);
            N       = normalize(lerp(gridN, waveN, 0.5 * edgeBlend * waveLod));
            waveH0 *= waveLod; // foam crest pulse must fade with the waves that drive it
        }
    }

    // ── Ambient ───────────────────────────────────────────────────────────────
    // Sky-lit factor, NOT radiance — same latent bug as oceanCDLOD_PS.hlsl (see the long comment
    // there). A bare saturate(GetAmbient()) was permanently pinned to 1.0 while the flat
    // weather.ambient peaked at 0.65, so this term was a constant; after the ambient rebalance
    // (noon 0.65 -> 0.21) it stopped saturating and placed water went flat and dark. Normalise
    // against the same daylight reference so daylight saturates as before and dusk/night dim.
    const float kWaterAmbientRef = 0.25;
    float3 ambient = max(saturate((float3)GetAmbient(N) / kWaterAmbientRef), 0.03);

    // ── SCENE INTEGRATION (replaces the terrain wetmap) ──────────────────────
    // 1. SCREEN-SPACE AO. Terrain, roads, snow and every mesh already scale their occlusion by
    //    the camera's AO buffer; water was the one surface that ignored it, so a river in a
    //    gorge or a pool under a bridge was lit exactly like open water and floated visually
    //    above the scene. Same fetch the snow/road PS use (the buffer is the AO of the opaque
    //    geometry behind the transparent water, i.e. of the very banks that should occlude it).
    // 2. CONTACT BAND. The last waterContactDepth metres of depth are darkened toward the
    //    shore — the shadow every real body of water has where it meets the bank. This is the
    //    part the wetmap used to fake by staining the terrain, except it now lands exactly on
    //    the per-pixel shoreline instead of on the far coarser terrain vertices.
    float sceneAO = 1.0;
    [branch]
    if (GetCamera().texture_ao_index >= 0)
    {
        sceneAO = (float)bindless_textures_half4[descriptor_index(GetCamera().texture_ao_index)]
                    .SampleLevel(sampler_linear_clamp, screenUV, 0).r;
    }
    const float contactShade = (waterContactDepth > 0.001)
        ? 1.0 - waterContactStrength * (1.0 - saturate(ppDepth / waterContactDepth))
        : 1.0;

    ambient *= sceneAO;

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
    // Same three-band model as the ocean (shore → shallow → deep) driven by the TRUE depth, so a
    // lake shelf and a sea shelf shade identically instead of by two different formulas.
    float4 baseWC      = calculateWaterColor3(ppDepth, shoreTintRGB, waterShoreColor.a,
                                              wColor, wDeep, maxVisibleDepth);
    float3 underwaterC = baseWC.rgb * ambient;

    [branch]
    if (refractionStrength > 0.001 && GetCamera().texture_refraction_index >= 0)
    {
        // Same 0.1 scale the ocean PS applies, so one refractionStrength value means the same
        // physical offset in both systems (it was missing here — a lake at the shared default
        // refracted 10x harder than the sea).
        float2 refrUV     = saturate(screenUV + N.xz * refractionStrength * 0.1);
        float3 refracted  = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
                               .SampleLevel(sampler_linear_clamp, refrUV, 2.0).rgb;
        float3 extinction = calculateExtinction(opticalDepth, extinctionColor);
        underwaterC       = refracted * refractTint * extinction + underwaterC * (1.0 - extinction);
    }

    // ── Near-field refraction (waterNearRefractionHF) ─────────────────────────
    // Only the WAVE part of the slope distorts: the grid normal is the river's macro tilt, which
    // is static and would just shift the bed by a constant instead of making it wobble.
    {
        const float2 waveSlope = -N.xz / max(N.y, 0.2) + gridN.xz / max(gridN.y, 0.2);
        nearRefr = SampleWaterNearRefraction(waterNearRefrIndex, input.worldPos, input.pos.z,
                                             screenUV, waveSlope, ppDepth, dist,
                                             waterNearRefrDistance, waterNearRefrStrength,
                                             GetTime()); // real time: the wobble must not speed up with the calendar
    }

    // ── Shading ───────────────────────────────────────────────────────────────
    // PHYSICAL Schlick Fresnel (F0 = 0.02) — see the long note in oceanCDLOD_PS::seaGetColor.
    // The old min(f^3, 0.5) pinned lakes/rivers to a few percent of sky at every practical
    // camera angle and cut off exactly the grazing range where water becomes a mirror.
    float fresnel = fresnelSchlick(saturate(dot(N, V)), 0.02);

    float3 R = reflect(-V, N);
    // Sun disc OFF in the sky fallback (socrep 2026-10-04): the sun is already the analytic
    // specular term below. The disc is a ~0.5 deg HDR spot, so on a wavy normal it lands in a
    // pixel or misses it — single-pixel flashes that read as the glint "flickering".
    float3 reflected = GetDynamicSkyColor(R, false, false, false);
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        // Distance-driven probe mip — blur the REFLECTION with distance instead of the normal,
        // so the per-octave wave LOD above can keep the long waves all the way out.
        float probeMip = 2.0 + saturate(dist * 0.0015) * 3.0;
        half3 probeColor = cubemap.SampleLevel(sampler_linear_clamp, R, probeMip).rgb;
        reflected = lerp(reflected, (float3)probeColor, 0.35);
    }

    // Occlude the AMBIENT part of the reflection (sky + probe): a sheltered pool must not mirror
    // the full open sky. Applied at 80% strength so a fully occluded pixel still keeps a little
    // sky — and applied BEFORE SSR/planar, which are real captures of the surrounding scene and
    // must not be dimmed twice.
    reflected *= lerp(1.0, sceneAO, 0.8);

    // Screen-space reflection of the banks, buildings and trees around the water body.
    // Misses fall back to the sky above.
    //
    // PERF: gated by VIEW distance (waterSSRFadeDistance), not just by ssrSteps. The march is the
    // single most expensive branch in this shader — stepCount projections plus a depth fetch each,
    // then 4 refine iterations — and it buys nothing on water that is a few pixels tall at the
    // other end of the lake: the reflection there is fogged, sub-pixel, and already covered by the
    // planar/probe fallback. 0 = no gate (previous behaviour).
    const float ssrDistFade = (waterSSRFadeDistance > 0.0)
        ? 1.0 - smoothstep(waterSSRFadeDistance * 0.7, waterSSRFadeDistance, dist)
        : 1.0;
    [branch]
    if (waterSSRSteps > 0 && ssrDistFade > 0.001)
    {
        WaterSSRResult ssr = WaterScreenSpaceReflection(
            input.worldPos, R, input.pos.xy,
            waterSSRMaxDistance, waterSSRThickness, (uint)waterSSRSteps);
        reflected = lerp(reflected, ssr.color, ssr.confidence * ssrDistFade);
    }

    // Planar reflection, applied last so it wins over SSR. The reflection plane is the OCEAN
    // level, and a simulated water surface can sit anywhere above it, so the sample is faded out
    // by how far this pixel's surface is from that plane (planeTolerance) — an off-plane planar
    // sample is geometrically wrong, not merely imprecise. Lakes near sea level get the full
    // mirror; a mountain river falls back to SSR + sky.
    //
    // DISTANCE LOD, identical model to the ocean (see oceanCDLOD_PS): the mip read ramps up to
    // waterPlanarMaxLod because a far pixel's reflection is an average over many square metres of
    // the mirrored scene, and saturates there. THE FAR CASCADE IS ALWAYS ON (socrep 2026-09-12):
    // the sample is no longer dropped past waterPlanarFadeDistance — the top mip is kept at full
    // weight to the horizon, so distant water still reads as reflective instead of switching to
    // the probe/sky at a visible line. Only the plane-tolerance and frame-border confidences
    // (inside WaterPlanarReflection) still attenuate it.
    [branch]
    if (waterPlanarStrength > 0.001)
    {
        const float planarLod = (waterPlanarFadeDistance > 0.0)
            ? waterPlanarMaxLod * saturate(dist / waterPlanarFadeDistance)
            : 0.0;
        const float4 planar = WaterPlanarReflection(input.worldPos, N, waterPlanarDistortion, 4.0, planarLod);
        reflected = lerp(reflected, planar.rgb, planar.a * waterPlanarStrength);
    }

    float sunDiff  = pow(saturate(dot(N, sunDir)  * 0.4 + 0.6), 80.0) * shadowTerm;
    float moonDiff = pow(saturate(dot(N, moonDir) * 0.4 + 0.6), 80.0);

    float3 seaWater = wColor.rgb;
    float3 litWater = underwaterC;
    litWater += sunDiff  * saturate(sunColor)  * seaWater * 0.12;
    litWater += moonDiff * saturate(moonColor) * seaWater * 0.06;

    float3 finalColor = lerp(litWater, reflected, saturate(fresnel * reflectionStrength));

    // Specular — tight Blinn-Phong, fades at distance to prevent aliased shimmer.
    // Scaled by waterSpecularStrength, NOT reflectionStrength: the latter is now the physical
    // Fresnel multiplier and sits at 1.0, which would otherwise brighten the glint as a side
    // effect of the reflection fix.
    float3 sunColorLDR = saturate(sunColor);
    float sPow  = max(specularPower * 8.0, 256.0);
    float sNrm  = (sPow + 8.0) / (WTR_PI * 8.0);
    float specDistFade = exp(-max(dist - 30.0, 0.0) * 0.01);
    finalColor += sunColorLDR * pow(max(dot(R, sunDir), 0.0), sPow) * sNrm * 0.15
                  * shadowTerm * waterSpecularStrength * specDistFade;

    float mPow = max(sPow * 0.15, 32.0);
    float mNrm = (mPow + 8.0) / (WTR_PI * 8.0);
    finalColor += saturate(moonColor) * pow(max(dot(R, moonDir), 0.0), mPow) * mNrm * 0.05
                  * waterSpecularStrength * 0.25 * specDistFade;

    // ── Contact band at the waterline ────────────────────────────────────────
    // Darkens the shallowest strip (see the SCENE INTEGRATION note above). The alpha floor is
    // what makes it visible at all: right at the edge the water is nearly transparent, so a
    // colour-only darkening would be multiplied away by the Beer-Lambert alpha below.
    finalColor *= contactShade;

    // ── Shore foam — осветляет мелководные края ──────────────────────────────
    // PERF: two FBM evaluations (5 gradient-noise taps, each 4 sin-hashes) for a detail that is
    // sub-pixel past a couple of hundred metres — gated by BOTH a view-distance cost gate and a
    // screen-footprint correctness gate (see foamNoiseLod below; the footprint one is what
    // removes the crawling speckle on distant shallow water).
    // The crest pulse now reuses waveH0 from WaterWaveNormal instead of running a FOURTH octave
    // chain for the same value.
    static const float SHORE_FADE_WIDTH = 0.5; // м — плавный вход у берега
    // SCREEN-WIDTH FLOOR. foamThreshold is a DEPTH, so the width of the foam band on screen is
    // (threshold / slope) — on a steep bank, or simply far away, that collapses below one pixel
    // and the shoreline loses its outline. In a city-builder the water is mostly seen from far
    // away, which is exactly where it used to disappear. fwidth(ppDepth) is how much depth one
    // pixel spans here, so multiplying it by the wanted pixel width gives the depth range that
    // keeps the band that many pixels wide at ANY distance and on any slope.
    // Clamped to a few times the authored threshold: fwidth is a screen-space derivative, so a
    // silhouette in the quad (a tree trunk, a wall) can spike it and would otherwise blow the
    // band out into a halo around that object. The floor is a readability fix, not a licence to
    // grow without bound.
    const float kFoamMinPixels = 2.5;
    const float depthPerPixel  = fwidth(ppDepth);
    const float foamThr        = clamp(depthPerPixel * kFoamMinPixels,
                                       foamThreshold, foamThreshold * 6.0);
    float foamDepthFade = saturate(1.0 - ppDepth / max(foamThr, 0.001));
    // The distance gate only drops the two FBM evaluations (a sub-pixel detail), NOT the foam
    // itself: past it the band becomes a clean, even rim instead of vanishing. It is a COST
    // gate — the correctness gate is the footprint one below.
    const float foamDistFade = (waterFoamFadeDistance > 0.0)
        ? 1.0 - smoothstep(waterFoamFadeDistance * 0.75, waterFoamFadeDistance, dist)
        : 1.0;
    // ── FOAM NOISE LOD — the honest Nyquist gate, by SCREEN FOOTPRINT ────────────────────
    // The two FBM chains bottom out at ~1.1 m features (0.45 /m base, 2 octaves) and they
    // SCROLL, so once a feature is finer than a couple of pixels the result is not "fine foam",
    // it is crawling speckle — which is exactly what distant shallow water was showing. View
    // distance cannot express that limit: at a city-builder camera the surface is seen at a
    // grazing angle, and one pixel covers a metre of water long before the 300 m distance gate
    // fires (the same reason the wave chain is footprint-gated and not distance-gated).
    // pixelWorld is the real per-pixel world extent, taken in uniform flow at the top of this
    // function. Fades into the SAME flat rim the far field already used, so the shoreline
    // outline is unchanged — only the sub-pixel detail on top of it goes away.
    const float kFoamFinestFeature = 1.1;   // metres, finest octave of the chains below
    const float foamNoiseLod = 1.0 - smoothstep(kFoamFinestFeature * 0.30,
                                                kFoamFinestFeature * 0.75, pixelWorld);
    const float foamDetail = min(foamDistFade, foamNoiseLod);
    float foamAmt = 0.0;
    [branch]
    if (foamDepthFade > 0.001 && foamIntensity > 0.001)
    {
        float foamNoise = 0.80;   // flat rim — what the far field uses
        [branch]
        if (foamDetail > 0.001)
        {
            float2 worldXZ = input.worldPos.xz;
            float  ft      = time * 0.35;
            float  noiseA  = fbm(worldXZ * 0.20 + float2( ft,        ft * 0.55), 3);
            float  noiseB  = fbm(worldXZ * 0.45 + float2(-ft * 0.70, ft * 0.30), 2);
            // Lerp toward the flat rim as the noise goes sub-pixel, so the transition into the
            // far-field look is a fade of DETAIL, not a fade of the foam.
            foamNoise = lerp(0.80, saturate(noiseA * 0.55 + noiseB * 0.45 + 0.25), foamDetail);
        }
        // Crest pulse reference follows whichever wave system produced waveH0 (waveCrestH is
        // set by the normal block above): the flow ripples have their own amplitude, and
        // keying the pulse to the Seascape's WTR_HEIGHT would make foam appear or vanish
        // purely because the wave mode changed.
        // The crest pulse is a per-pixel wave height, so it aliases on the same terms as the
        // noise — it rides foamDetail, not the distance gate alone.
        float  wavePulse = smoothstep(0.0, waveCrestH, waveH0) * foamDetail;
        float  edgeSharp = smoothstep(0.0, 0.7, foamDepthFade)
                         * (1.0 + input.depthGradient * 2.0);
        foamAmt = saturate((foamNoise * 0.65 + wavePulse * 0.35) * edgeSharp) * foamIntensity;
        // LIT foam — same model as oceanCDLOD_PS (2026-09-19): the bare albedo used to be
        // painted with no sun/sky/shadow, so the rim stayed noon-white at night. `ambient` is
        // already the AO-scaled sky factor of this pixel; sun/moon wrapped and LDR-saturated.
        const float  foamSun  = saturate(dot(N, sunDir)  * 0.5 + 0.5) * shadowTerm;
        const float  foamMoon = saturate(dot(N, moonDir) * 0.5 + 0.5);
        const float3 foamLight = saturate(ambient
                                        + saturate(sunColor)  * foamSun  * 0.35
                                        + saturate(moonColor) * foamMoon * 0.15);
        finalColor = lerp(finalColor, float3(0.94, 0.97, 1.0) * foamLight, foamAmt * 0.55);
    }

    // ── Alpha — Beer-Lambert, идентично oceanCDLOD ────────────────────────────
    static const float WATER_EXTINCTION_SCALE = 3.0;
    float beerAlpha = 1.0 - exp(-opticalDepth / max(maxVisibleDepth, 0.001) * WATER_EXTINCTION_SCALE);
    float alpha     = saturate(beerAlpha);
    alpha  = max(alpha, saturate(ppDepth / 1.0) * 0.3);
    // Reflectance alpha floor — the surface reflects at the interface regardless of how
    // shallow the puddle is (see oceanCDLOD_PS for the full note). Without it the restored
    // grazing-angle reflection is multiplied away on every thin sheet of water.
    alpha  = max(alpha, saturate(fresnel * reflectionStrength));
    // Fades multiply AFTER the floors so the far plane and the grid border still close
    // properly (the floors used to sit after them and re-opened both).
    alpha *= saturate(1.0 - (dist - GetCamera().z_far * 0.7) / (GetCamera().z_far * 0.3));
    alpha *= smoothstep(0.0, 0.05, pixelUV.x) * smoothstep(1.0, 0.95, pixelUV.x)
           * smoothstep(0.0, 0.05, pixelUV.y) * smoothstep(1.0, 0.95, pixelUV.y);
    // Shore alpha ramp, anchored at the DRAW THRESHOLD rather than at zero depth: with a
    // threshold set, depth 0..threshold is not drawn at all, so ramping from 0 would make the
    // first visible pixel jump to a finite alpha (a hard cut instead of a shoreline).
    {
        const float rampStart = max(waterMinDrawDepth, 0.0);
        const float rampWidth = max(waterDrawFadeBand > 0.0 ? waterDrawFadeBand : SHORE_FADE_WIDTH, 0.01);
        alpha *= smoothstep(rampStart, rampStart + rampWidth, ppDepth);
    }
    alpha  = max(alpha, foamAmt * foamDepthFade * 0.5);
    // Contact shadow needs coverage to be seen (see the note where contactShade is applied).
    alpha  = max(alpha, (1.0 - contactShade) * 0.7);

    // ── FINAL shore fade — the soft waterline ────────────────────────────────
    // Every floor above is a MAX, and the three of them (foam, contact band, Fresnel) all peak
    // exactly at the waterline, so whatever the earlier drawFadeBand ramp took away they gave
    // straight back: the surface still met the terrain as a hard, fully opaque line. This ramp
    // multiplies LAST, after all of them, so nothing can re-open it. Its width is the foam
    // band itself (foamThr — foamThreshold raised to the screen-width floor, so the fade is
    // never thinner than a couple of pixels on a steep bank or at distance): the foam thins
    // to nothing as the water thins to nothing, the same way the gravel shoulder of a road
    // dissolves into the ground. Anchored at the draw threshold like the earlier ramp, so
    // the first drawn pixel starts from alpha 0.
    [branch]
    if (waterShoreFadeScale > 0.0)
    {
        const float fadeStart = max(waterMinDrawDepth, 0.0);
        const float fadeBand  = max(foamThr * waterShoreFadeScale, 0.01);
        alpha *= smoothstep(fadeStart, fadeStart + fadeBand, ppDepth);
    }

    return float4(finalColor, alpha);
}

// =============================================================================
// MAIN PIXEL SHADER — discards dry cells, samples per-cell freeze, and blends
// liquid-water shading with ice shading by that freeze (smooth boundary).
// =============================================================================
float4 main(WaterPSInput input) : SV_TARGET
{
#if DEBUG_MODE == 1
    return float4(waterColor.rgb, 1.0);
#endif
#if DEBUG_MODE == 2
    return float4(deepWaterColor.rgb, 1.0);
#endif
#if DEBUG_MODE == 3
    return float4(extinctionColor, 1.0);
#endif
#if DEBUG_MODE == 4
    return float4(normalize(input.normal) * 0.5 + 0.5, 1.0);
#endif
#if DEBUG_MODE == 7
    return float4(input.uv, 0.0, 1.0);
#endif
#if DEBUG_MODE == 6
    float depthVis = saturate(input.waterDepth / maxVisibleDepth);
    return float4(depthVis, depthVis, 1.0 - depthVis, 1.0);
#endif

    half4 flow = texture_waterFlow.SampleLevel(sampler_linear_clamp, input.uv, 0);

    // ── Per-pixel shoreline ───────────────────────────────────────────────────
    // Depth from the SIM GRID is one value per cell, so the water edge (and every
    // depth-driven effect) can only ever be as sharp as a cell — after a terrain edit
    // under a pool that reads as visible squares. When the CDLOD heightfield is bound,
    // the true depth is measured per pixel: interpolated water surface Y minus the real
    // terrain Y at this exact pixel. It follows the edited relief immediately and also
    // subsumes the old cliff hack (on a cliff face terrainY > surfaceY → discard).
    float ppDepth;
    [branch]
    if (terrainHeightmapIndex >= 0)
    {
        float2 tuv = saturate((input.worldPos.xz - waterTerrainWorldMin) / waterTerrainWorldSize);
        float  h   = bindless_textures_float[descriptor_index(terrainHeightmapIndex)]
                        .SampleLevel(sampler_linear_clamp, tuv, 0);
        float  terrainY = lerp(terrainHeightMin, terrainHeightMax, h);
        ppDepth = input.worldPos.y - terrainY;

        // ── Agreement with the RASTERISED terrain ─────────────────────────────
        // The heightmap above is full resolution; the terrain on screen is CDLOD, so at range
        // its mesh is decimated and morphed and sits ABOVE the heightmap on convex ground. The
        // discard then kept a thin sheet of water that the DEPTH TEST hid behind the smoothed
        // mesh — bites chewed out of the shoreline, worse the further away it is (and the same
        // reason the horizontal shore extrapolation showed triangle-shaped cuts).
        // The terrain depth snapshot is exactly the geometry that was drawn, so reconstructing
        // its world Y makes the per-pixel cut and the depth test agree at every LOD.
        //
        // THE SNAPSHOT ALSO CONTAINS TREES AND BUILDINGS (it is a copy of the whole opaque
        // depth after the terrain prepass, not a terrain-only buffer). Taking it at face value
        // made every trunk standing in the water pull the depth up to its CANOPY, so the water
        // around it read as ankle-deep: a white foam outline traced around every tree and roof.
        // The reconstructed point is therefore accepted only if it IS the ground — i.e. it sits
        // on the heightfield. Anything hovering above it by more than the LOD tolerance is an
        // object and is ignored (the heightmap value for that pixel stands).
        //   * lateral guard: the sample must belong to roughly this spot (a far bank seen past
        //     the water is metres away in XZ);
        //   * height guard : |pRaster.y − heightmap(pRaster.xz)| within tolerance. The tolerance
        //     has to swallow the CDLOD morph (which is the whole point of this correction) but
        //     stay far below tree/building height, so it scales with the screen footprint.
        [branch]
        if (terrainDepthTextureIndex >= 0 && ppDepth < 6.0)
        {
            const float2 sUV = input.pos.xy * GetCamera().internal_resolution_rcp;
            const float  zRaster = bindless_textures_float[descriptor_index(terrainDepthTextureIndex)]
                                    .SampleLevel(sampler_point_clamp, sUV, 0);
            [branch]
            if (zRaster > 0.0)   // reversed-Z: 0 = far plane / nothing drawn
            {
                const float3 pRaster = reconstruct_position(sUV, zRaster);
                const float2 lateral = pRaster.xz - input.worldPos.xz;
                const float  latMax  = cellSize * 2.0;
                [branch]
                if (dot(lateral, lateral) < latMax * latMax)
                {
                    // Is this pixel the ground, or something standing on it?
                    const float2 rtuv = saturate((pRaster.xz - waterTerrainWorldMin) / waterTerrainWorldSize);
                    const float  rh   = bindless_textures_float[descriptor_index(terrainHeightmapIndex)]
                                          .SampleLevel(sampler_linear_clamp, rtuv, 0);
                    const float  groundY = lerp(terrainHeightMin, terrainHeightMax, rh);
                    const float  tol     = max(1.5, WaterWavePixelFootprint(input.worldPos) * 6.0);
                    [branch]
                    if (abs(pRaster.y - groundY) < tol)
                    {
                        // Conservative: never DEEPER than the drawn ground says.
                        ppDepth = min(ppDepth, input.worldPos.y - pRaster.y);
                    }
                }
            }
        }
    }
    else
    {
        // ── Legacy path: dry-cell discard by the per-vertex flag + cell depth ──
        if (input.waterDepth < 0.0)
            discard;
        ppDepth = (float)flow.x;
    }

    // ── Draw threshold ────────────────────────────────────────────────────────
    // Below waterMinDrawDepth the surface is not drawn at all (see the CB note): a sheet-flow
    // river otherwise trails a rash of cells holding thousandths of a millimetre, which read as
    // flat grey puddles with no shoreline.
    const float minDraw = max(waterMinDrawDepth, 0.001);
    if (ppDepth < minDraw)
        discard;

    // ── PLANNING SKETCH ───────────────────────────────────────────────────────
    // The surface as a flat, display-exact category colour (socrepSketchHF): no lighting, no
    // reflection, no fog, so sketchPostprocessCS can classify it by hue and draw the survey
    // water symbol itself. Alpha is the same screen-width shore ramp the foam uses, so the
    // shoreline the filter outlines is one clean AA edge. Derivative taken in uniform flow.
    const float sketchDepthPx = fwidth(ppDepth);
    [branch]
    if (waterSketchMode != 0)
    {
        const float shoreBand = max(sketchDepthPx * 2.5, 0.02);
        const float aSketch   = smoothstep(minDraw, minDraw + shoreBand, ppDepth);
        return float4(SocrepDisplayToScene(SKETCH_CAT_WATER_RGB, waterSketchExposure, waterSketchTonemap),
                      aSketch);
    }
    // NOTE: the old second discard here was a DITHER (`aboveMin < ditherPattern(pos)*0.15`),
    // meant as a cheap soft edge. It is a screen-space checker, so it showed up as visible
    // speckle along every shoreline — exactly the noise a "solid" waterline must not have. The
    // soft edge is done properly by the alpha ramp anchored at the same threshold further down
    // (smoothstep(minDraw, minDraw + drawFadeBand, ppDepth)), which is smooth and view-stable.

    // ── Per-cell freeze STATE (cooled, from flow.y): blend water vs ice locally ──
    float  freeze = saturate((float)flow.y);
    float4 surf;
    WaterNearRefraction nearRefr;
    nearRefr.color  = float3(0, 0, 0);
    nearRefr.weight = 0.0;   // stays 0 on solid ice (ice is not a wavy interface)
    // Screen footprint taken in UNIFORM flow (before the freeze branch): the ice shading needs
    // it for its crack LOD, and derivatives inside a divergent branch are undefined.
    const float icePixelWorld = WaterWavePixelFootprint(input.worldPos);

    // Per-cell FLOW VELOCITY (world XZ) — written by waterBufferToTextureCS from
    // WaterCell::velocityX/Z. This is what drives the ripples: the surface only waves where
    // the simulation is actually moving water from one cell to the next.
    const float2 flowVel = float2((float)flow.z, (float)flow.w);

    // ── DEBUG OVERLAY (waterFlowWaveMode == 2) ───────────────────────────────
    // R = flow activity after the still/moving ramp, G/B = the flow direction. A still lake
    // reads as flat teal (R=0), a river as a red-shifted field whose G/B tint rotates with
    // the current. This is the direct way to check the "8 level neighbours ⇒ static" rule
    // without reading the log: colour the surface by the very value that gates the ripples.
    [branch]
    if (waterFlowWaveMode == 2)
    {
        const float  dbgSpeed = length(flowVel);
        const float  dbgFull  = max(waterFlowFullSpeed, waterFlowStillSpeed + 1e-4);
        const float  dbgAmt   = smoothstep(waterFlowStillSpeed, dbgFull, dbgSpeed);
        const float2 dbgDir   = (dbgSpeed > 1e-6) ? (flowVel / dbgSpeed) : float2(0.0, 0.0);
        return float4(dbgAmt, dbgDir.x * 0.5 + 0.5, dbgDir.y * 0.5 + 0.5, 1.0);
    }

    [branch]
    if (freeze >= 0.999)
    {
        surf = ComputeIceSurface(input.worldPos, input.GetViewDir(), input.pos.xy, input.uv,
                                 ppDepth, 1.0, fresnelPower, ICE_LEGACY_REFL_SCALE, specularPower,
                                 maxVisibleDepth, icePixelWorld);
    }
    else
    {
        surf = ComputeWaterSurface(input, ppDepth, flowVel, nearRefr);    // liquid
        [branch]
        if (freeze > 0.001)
        {
            float4 ice = ComputeIceSurface(input.worldPos, input.GetViewDir(), input.pos.xy, input.uv,
                                           ppDepth, freeze, fresnelPower, ICE_LEGACY_REFL_SCALE, specularPower,
                                           maxVisibleDepth, icePixelWorld);
            surf = lerp(surf, ice, freeze);                     // boundary blend
            nearRefr.weight *= 1.0 - freeze;                    // ice does not wobble
        }
    }

    // ── Fog (applied once on the blended result) ──────────────────────────────
    float3 V    = input.GetViewDir();
    float  dist = input.GetDistance();
    // -V: GetFog wants the RAY direction (camera -> point), like ApplyFog passes it. GetViewDir()
    // is point -> camera, so the un-negated V used to sample the sky/inscattering on the wrong side.
    half4  fogPart = GetFog(dist, GetCamera().position, -V);
    surf.rgb = lerp(surf.rgb, fogPart.rgb, fogPart.a);

    // Near-field distorted see-through — after fog (the scene copy is already fogged).
    surf = WaterCompositeNearRefraction(surf, nearRefr);

    return saturateMediump(surf);
}
