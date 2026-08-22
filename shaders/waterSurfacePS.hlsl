#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"
#include "waterWavesHF.hlsli"
#include "waterReflectionHF.hlsli"
#include "lightingHF.hlsli"
#include "iceSurfaceHF.hlsli"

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
    return p;
}

// =============================================================================
// LIQUID WATER SHADING — returns pre-fog (rgb, alpha). Caller applies fog once.
// =============================================================================
float4 ComputeWaterSurface(WaterPSInput input, float ppDepth)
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

    // ── Seascape normal with distance LOD ────────────────────────────────────
    // Per-octave LOD replaces the old whole-normal distance fade — see the long note in
    // oceanCDLOD_PS. pixelWorld and the warp offset are per-pixel and taken in uniform flow.
    const float  pixelWorld = WaterWavePixelFootprint(input.worldPos);
    const float  waveTime   = 1.0 + time * WTR_SPEED;

    // Whole-chain wave LOD, same rule as the ocean (see the long note in oceanCDLOD_PS): past
    // waterWaveFadeFootprint metres per pixel no octave of the chain is representable, so the
    // surface falls back to the interpolated grid normal and the three WaterWaveHeight
    // evaluations are skipped outright. Lakes are usually near, so this normally stays at 1 —
    // it is the flooded-valley / long-river case that used to pay for invisible detail.
    const float  waveDetail = WaterWaveDetailLOD(pixelWorld, waterWaveFadeFootprint);
    const float3 gridN      = normalize(input.normal);
    float  waveH0 = 0.0; // centre wave height, reused by the foam block (see WaterWaveNormal)
    float3 N      = gridN;
    [branch]
    if (waveDetail > 0.001)
    {
        const float2 waveWarp = WaterWaveWarp(input.worldPos.xz, waterWaveWarpAmount,
                                              waterWaveWarpFrequency, pixelWorld);
        const WaterWaveParams waveParams = FreshWaveParams(pixelWorld, waveWarp);
        const float  seaEps = max(0.05, pixelWorld * 1.5);
        const float3 waveN  = WaterWaveNormal(input.worldPos.xz, waveTime, seaEps, waveParams, waveH0);
        N       = normalize(lerp(gridN, waveN, 0.5 * edgeBlend * waveDetail));
        waveH0 *= waveDetail; // foam crest pulse must fade with the waves that drive it
    }

    // ── Ambient ───────────────────────────────────────────────────────────────
    // Sky-lit factor, NOT radiance — same latent bug as oceanCDLOD_PS.hlsl (see the long comment
    // there). A bare saturate(GetAmbient()) was permanently pinned to 1.0 while the flat
    // weather.ambient peaked at 0.65, so this term was a constant; after the ambient rebalance
    // (noon 0.65 -> 0.21) it stopped saturating and placed water went flat and dark. Normalise
    // against the same daylight reference so daylight saturates as before and dusk/night dim.
    const float kWaterAmbientRef = 0.25;
    float3 ambient = max(saturate((float3)GetAmbient(N) / kWaterAmbientRef), 0.03);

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
    float4 baseWC      = calculateWaterColor3(ppDepth, waterShoreColor.rgb, waterShoreColor.a,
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
        underwaterC       = refracted * extinction + underwaterC * (1.0 - extinction);
    }

    // ── Shading ───────────────────────────────────────────────────────────────
    // PHYSICAL Schlick Fresnel (F0 = 0.02) — see the long note in oceanCDLOD_PS::seaGetColor.
    // The old min(f^3, 0.5) pinned lakes/rivers to a few percent of sky at every practical
    // camera angle and cut off exactly the grazing range where water becomes a mirror.
    float fresnel = fresnelSchlick(saturate(dot(N, V)), 0.02);

    float3 R = reflect(-V, N);
    float3 reflected = GetDynamicSkyColor(R, true, false, false);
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
    // the mirrored scene, and the sample is dropped completely at waterPlanarFadeDistance.
    const float planarDistFade = (waterPlanarFadeDistance > 0.0)
        ? 1.0 - smoothstep(waterPlanarFadeDistance * 0.75, waterPlanarFadeDistance, dist)
        : 1.0;
    [branch]
    if (waterPlanarStrength > 0.001 && planarDistFade > 0.001)
    {
        const float planarLod = (waterPlanarFadeDistance > 0.0)
            ? waterPlanarMaxLod * saturate(dist / waterPlanarFadeDistance)
            : 0.0;
        const float4 planar = WaterPlanarReflection(input.worldPos, N, waterPlanarDistortion, 4.0, planarLod);
        reflected = lerp(reflected, planar.rgb, planar.a * waterPlanarStrength * planarDistFade);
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

    // ── Shore foam — осветляет мелководные края ──────────────────────────────
    // PERF: two FBM evaluations (5 gradient-noise taps, each 4 sin-hashes) for a detail that is
    // sub-pixel past a couple of hundred metres — gated on view distance the same way SSR is.
    // The crest pulse now reuses waveH0 from WaterWaveNormal instead of running a FOURTH octave
    // chain for the same value.
    static const float SHORE_FADE_WIDTH = 0.5; // м — плавный вход у берега
    float foamDepthFade = saturate(1.0 - ppDepth / max(foamThreshold, 0.001));
    const float foamDistFade = (waterFoamFadeDistance > 0.0)
        ? 1.0 - smoothstep(waterFoamFadeDistance * 0.75, waterFoamFadeDistance, dist)
        : 1.0;
    float foamAmt = 0.0;
    [branch]
    if (foamDepthFade > 0.001 && foamIntensity > 0.001 && foamDistFade > 0.001)
    {
        float2 worldXZ   = input.worldPos.xz;
        float  ft        = time * 0.35;
        float  noiseA    = fbm(worldXZ * 0.20 + float2( ft,        ft * 0.55), 3);
        float  noiseB    = fbm(worldXZ * 0.45 + float2(-ft * 0.70, ft * 0.30), 2);
        float  foamNoise = saturate(noiseA * 0.55 + noiseB * 0.45 + 0.25);
        float  wavePulse = smoothstep(0.0, WTR_HEIGHT * 0.6, waveH0);
        float  edgeSharp = smoothstep(0.0, 0.7, foamDepthFade)
                         * (1.0 + input.depthGradient * 2.0);
        foamAmt = saturate((foamNoise * 0.65 + wavePulse * 0.35) * edgeSharp)
                * foamIntensity * foamDistFade;
        finalColor = lerp(finalColor, float3(0.94, 0.97, 1.0), foamAmt * 0.55);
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
    alpha *= smoothstep(0.0, SHORE_FADE_WIDTH, ppDepth);
    alpha  = max(alpha, foamAmt * foamDepthFade * 0.5);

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
    }
    else
    {
        // ── Legacy path: dry-cell discard by the per-vertex flag + cell depth ──
        if (input.waterDepth < 0.0)
            discard;
        ppDepth = (float)flow.x;
    }

    if (ppDepth < 0.001)
        discard;
    if (ppDepth < 0.1 && ppDepth < ditherPattern(input.pos.xy) * 0.15)
        discard;

    // ── Per-cell freeze STATE (cooled, from flow.y): blend water vs ice locally ──
    float  freeze = saturate((float)flow.y);
    float4 surf;

    [branch]
    if (freeze >= 0.999)
    {
        surf = ComputeIceSurface(input.worldPos, input.GetViewDir(), input.pos.xy, input.uv,
                                 ppDepth, 1.0, fresnelPower, ICE_LEGACY_REFL_SCALE, specularPower);
    }
    else
    {
        surf = ComputeWaterSurface(input, ppDepth);             // liquid
        [branch]
        if (freeze > 0.001)
        {
            float4 ice = ComputeIceSurface(input.worldPos, input.GetViewDir(), input.pos.xy, input.uv,
                                           ppDepth, freeze, fresnelPower, ICE_LEGACY_REFL_SCALE, specularPower);
            surf = lerp(surf, ice, freeze);                     // boundary blend
        }
    }

    // ── Fog (applied once on the blended result) ──────────────────────────────
    float3 V    = input.GetViewDir();
    float  dist = input.GetDistance();
    // -V: GetFog wants the RAY direction (camera -> point), like ApplyFog passes it. GetViewDir()
    // is point -> camera, so the un-negated V used to sample the sky/inscattering on the wrong side.
    half4  fogPart = GetFog(dist, GetCamera().position, -V);
    surf.rgb = lerp(surf.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(surf);
}
