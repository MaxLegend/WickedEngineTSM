// oceanCDLOD_PS.hlsl — Ocean pixel shader, Seascape shading everywhere
// Wave appearance inspired by "Seascape" by Alexander Alekseev aka TDM, 2014
// https://www.shadertoy.com/view/Ms2SD1  (CC BY-NC-SA 3.0)

#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "ShaderInterop_CDLODOcean.h"
#include "waterSurfaceHF.hlsli"
#include "lightingHF.hlsli"
#include "oceanCDLOD_Common.hlsli"
#include "iceSurfaceHF.hlsli"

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
static const int    SEA_ITER   = 5;
static const float  SEA_HEIGHT = 0.6;
static const float  SEA_CHOPPY = 4.0;
static const float  SEA_SPEED  = 0.8;
static const float  SEA_FREQ   = 0.16;
static const float  SEA_PI     = 3.141592653;

// GLSL mat2(1.6,1.2,-1.2,1.6) is column-major; in HLSL row-major use mul(uv, M)
static const float2x2 SEA_OCT_M = float2x2(1.6, 1.2, -1.2, 1.6);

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
// Beer-Lambert extinction scale: at opticalDepth == oceanMaxVisibleDepth → alpha ≈ 0.97
static const float  OCEAN_EXTINCTION_SCALE = 3.0;
// Shore soft-edge: alpha fades to 0 over this many metres of water depth
static const float  SHORE_FADE_WIDTH       = 2.0;

// ─── Procedural wave noise ────────────────────────────────────────────────────
float seaHash(float2 p)
{
    return frac(sin(dot(p, float2(127.1, 311.7))) * 43758.5453123);
}

float seaNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return -1.0 + 2.0 * lerp(
        lerp(seaHash(i),                seaHash(i + float2(1, 0)), u.x),
        lerp(seaHash(i + float2(0, 1)), seaHash(i + float2(1, 1)), u.x), u.y);
}

float seaOctave(float2 uv, float choppy)
{
    uv += seaNoise(uv);
    float2 wv  = 1.0 - abs(sin(uv));
    float2 swv = abs(cos(uv));
    wv = lerp(wv, swv, wv);
    return pow(1.0 - pow(wv.x * wv.y, 0.65), choppy);
}

float seaWaveHeight(float2 xz)
{
    float  t      = 1.0 + oceanTime * SEA_SPEED;
    float  freq   = SEA_FREQ;
    float  amp    = SEA_HEIGHT;
    float  choppy = SEA_CHOPPY;
    float2 uv     = xz;
    uv.x         *= 0.75;

    float h = 0.0;
    [unroll]
    for (int i = 0; i < SEA_ITER; ++i)
    {
        float d  = seaOctave((uv + t) * freq, choppy);
              d += seaOctave((uv - t) * freq, choppy);
        h       += d * amp;
        uv       = mul(uv, SEA_OCT_M);
        freq    *= 1.9;
        amp     *= 0.22;
        choppy   = lerp(choppy, 1.0, 0.2);
    }
    return h;
}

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

// eps scales with view distance so distant tiles don't over-compute detail
float3 seaGetNormal(float2 xz, float eps)
{
    float h0 = seaWaveHeight(xz);
    float hx = seaWaveHeight(xz + float2(eps, 0)) - h0;
    float hz = seaWaveHeight(xz + float2(0, eps)) - h0;
    return normalize(float3(-hx, eps, -hz));
}

// ─── Seascape water color ─────────────────────────────────────────────────────
float3 seaGetColor(
    float3 worldPos,
    float3 N,
    float3 V,
    float3 sunDir,  float3 sunColor,
    float3 moonDir, float3 moonColor,
    float  shadowTerm,
    float3 underwaterColor)
{
    float fresnel = 1.0 - saturate(dot(N, V));
    fresnel = min(fresnel * fresnel * fresnel, 0.5);
    // Small floor: even looking straight down, real water reflects a few percent of
    // the sky. Without it the sea goes dead-matte from high camera angles.
    fresnel = max(fresnel, 0.06);

    float3 R = reflect(-V, N);

    float3 reflected = GetDynamicSkyColor(R, true, false, false);
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        half3 probeColor = cubemap.SampleLevel(sampler_linear_clamp, R, 2.0).rgb;
        reflected = lerp(reflected, (float3)probeColor, 0.35);
    }

    // Wrapped diffuse — subsurface scatter stays visible at grazing angles
    float sunDiff  = pow(saturate(dot(N, sunDir)  * 0.4 + 0.6), 80.0) * shadowTerm;
    float moonDiff = pow(saturate(dot(N, moonDir) * 0.4 + 0.6), 80.0);

    float3 seaWater  = oceanWaterColor.rgb;
    // Clamp ambient to [0,1]: prevents HDR sky from amplifying underwater color
    float3 ambient   = max(saturate((float3)GetAmbient(N)), 0.03);
    float3 refracted = underwaterColor * ambient;
    refracted += sunDiff  * saturate(sunColor)  * seaWater * 0.12;
    refracted += moonDiff * saturate(moonColor) * seaWater * 0.06;

    float3 color = lerp(refracted, reflected, fresnel * oceanReflectionStrength);

    // Crest brightening. Fades out by ~500 m (was ~30 m) so wave crests keep some
    // life at city-builder camera heights instead of dying instantly.
    float distSq = dot(GetCamera().position - worldPos, GetCamera().position - worldPos);
    float atten  = max(1.0 - distSq * 0.000004, 0.0);
    color += seaWater * (worldPos.y - oceanLevelY) * 0.18 * atten;

    // Specular — tight Blinn-Phong, fades at distance to prevent aliased shimmer.
    // Fade range stretched from ~300 m to ~4 km: at strategy-view distances the
    // flattened normals (seaLOD) already broaden the highlight, so the sun glitter
    // survives as a wide sparkling band instead of vanishing completely.
    float dist = sqrt(distSq);
    float sPow = max(oceanSpecularPower * 8.0, 256.0);
    float sNrm = (sPow + 8.0) / (SEA_PI * 8.0);
    float specDistFade = exp(-max(dist - 300.0, 0.0) * 0.0008);
    color += saturate(sunColor)  * pow(max(dot(R, sunDir),  0.0), sPow) * sNrm * 0.22
             * shadowTerm * oceanReflectionStrength * specDistFade;

    float mPow = max(sPow * 0.15, 32.0);
    float mNrm = (mPow + 8.0) / (SEA_PI * 8.0);
    color += saturate(moonColor) * pow(max(dot(R, moonDir), 0.0), mPow) * mNrm * 0.05
             * oceanReflectionStrength * 0.25 * specDistFade;

    return color;
}

// ─── Main ────────────────────────────────────────────────────────────────────
[earlydepthstencil]
float4 main(OceanPixelInput input) : SV_TARGET
{
    // Per-pixel depth from heightmap — eliminates staircase from vertex-interpolated depth.
    // Falls back to oceanMaxVisibleDepth in open ocean (no heightmap or outside terrain bounds).
    float pixelDepth = oceanMaxVisibleDepth;
    [branch]
    if (oceanTerrainHeightmapIndex >= 0)
    {
        float2 tUV = float2(
            (input.worldPos.x - terrainOriginX) * terrainInvSizeX,
            (input.worldPos.z - terrainOriginZ) * terrainInvSizeZ);
        [branch]
        if (all(saturate(tUV) == tUV))
        {
            float enc      = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)]
                                 .SampleLevel(sampler_linear_clamp, tUV, 0);
            float terrainY = terrainYMin + enc * terrainYRange;
            pixelDepth     = clamp(oceanLevelY - terrainY, 0.0, oceanMaxVisibleDepth);
        }
    }
    if (pixelDepth < 0.001)
        discard;

    float3 V    = normalize(GetCamera().position - input.worldPos);
    float  dist = length(GetCamera().position - input.worldPos);

    float cosViewAngle = max(abs(V.y), 0.15);
    float opticalDepth = pixelDepth / cosViewAngle;
    float2 screenUV    = input.pos.xy * GetCamera().internal_resolution_rcp;

    // ── Lighting ──────────────────────────────────────────────────────────────
    float3 sunDir    = (float3)GetSunDirection();
    float3 sunColor  = (float3)GetSunColor();
    float3 moonDir   = (float3)GetMoonDirection();
    float3 moonColor = (float3)GetMoonColor();

    // ── Normal ────────────────────────────────────────────────────────────────
    float  seaEps = max(0.1, dist * 0.003);
    float  seaLOD = exp(-dist * 0.002);   // 1.0 вблизи → ~0.37 на 500m
    float3 rawN   = seaGetNormal(input.worldPos.xz, seaEps);
    // Сглаживаем горизонтальные компоненты нормали с расстоянием — убирает мерцание
    float3 N      = normalize(float3(rawN.x * seaLOD, rawN.y, rawN.z * seaLOD));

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
    float4 baseWaterColor  = calculateWaterColor(
        opticalDepth, oceanWaterColor, oceanDeepWaterColor, oceanMaxVisibleDepth);
    float3 underwaterColor = baseWaterColor.rgb;

    // Ripple caustics — always active in shallow water, regardless of refraction.
    // shallowVis → 0 once opticalDepth exceeds 40 % of the max visible depth.
    float  shallowVis   = 1.0 - saturate(opticalDepth / (oceanMaxVisibleDepth * 0.4));
    float2 rippleOffset = float2(0.0, 0.0);
    [branch]
    if (shallowVis > 0.001)
    {
        float  rTime = oceanTime * 1.3;
        float  rcc1  = rippleWave(screenUV, rTime);
        float2 rUV2  = screenUV + float2(1.0 / RIPPLE_DELTA, 0.0);
        float  rdx   = RIPPLE_EMBOSS * (rcc1 - rippleWave(rUV2, rTime)) / RIPPLE_DELTA;
        rUV2         = screenUV + float2(0.0, 1.0 / RIPPLE_DELTA);
        float  rdy   = RIPPLE_EMBOSS * (rcc1 - rippleWave(rUV2, rTime)) / RIPPLE_DELTA;
        rippleOffset = float2(rdx, rdy) * 5.0 * shallowVis;

        // Light caustic brightening on the water body color — always visible
        float caustic = pow(saturate(rcc1 * 0.5 + 0.5), 3.0);
        underwaterColor *= 1.0 + caustic * 0.45 * shallowVis;
    }

    [branch]
    if (oceanRefractionStrength > 0.001 && GetCamera().texture_refraction_index >= 0)
    {
        float2 refrUV     = saturate(screenUV + N.xz * oceanRefractionStrength * 0.1 + rippleOffset);
        float3 refracted  = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
                                .SampleLevel(sampler_linear_clamp, refrUV, 2.0).rgb;
        float3 extinction = calculateExtinction(opticalDepth, oceanExtinctionColor);
        underwaterColor   = refracted * extinction + baseWaterColor.rgb * (1.0 - extinction);
    }

    // ── Seascape shading everywhere ───────────────────────────────────────────
    float3 finalColor = seaGetColor(
        input.worldPos, N, V,
        sunDir, sunColor, moonDir, moonColor,
        shadowTerm, underwaterColor);

    // ── Alpha — Beer-Lambert extinction ───────────────────────────────────────
    // 1 - exp(-k*x): at x=0 → fully transparent; at x=maxDepth → ~0.97 opaque.
    float beerAlpha = 1.0 - exp(-opticalDepth / max(oceanMaxVisibleDepth, 0.001) * OCEAN_EXTINCTION_SCALE);
    float alpha     = saturate(beerAlpha);
    alpha *= saturate(1.0 - (dist - GetCamera().z_far * 0.7) / (GetCamera().z_far * 0.3));
    alpha *= smoothstep(0.0, 0.05, input.uv.x) * smoothstep(1.0, 0.95, input.uv.x)
           * smoothstep(0.0, 0.05, input.uv.y) * smoothstep(1.0, 0.95, input.uv.y);
    alpha  = max(alpha, saturate(pixelDepth / 1.0) * 0.3);
    // Smooth shore edge: fades alpha from 0 to 1 over SHORE_FADE_WIDTH metres
    alpha *= smoothstep(0.0, SHORE_FADE_WIDTH, pixelDepth);

    // ── Shore foam — random patches at the ocean-terrain boundary ─────────────
    float foamDepthFade = saturate(1.0 - pixelDepth / max(oceanFoamThreshold, 0.001));
    [branch]
    if (foamDepthFade > 0.001 && oceanFoamIntensity > 0.001)
    {
        float2 worldXZ = input.worldPos.xz;
        float  ft      = oceanTime * 0.35;

        // Two-scale FBM: slow large drift + faster fine texture
        float noiseA    = fbm(worldXZ * 0.20 + float2( ft,        ft * 0.55), 3);
        float noiseB    = fbm(worldXZ * 0.45 + float2(-ft * 0.70, ft * 0.30), 2);
        float foamNoise = saturate(noiseA * 0.55 + noiseB * 0.45 + 0.25);

        // Sync with wave crests: foam surges when a crest reaches the shore
        float waveH     = seaWaveHeight(worldXZ);
        float wavePulse = smoothstep(0.0, SEA_HEIGHT * 0.6, waveH);

        // Steeper terrain gradient → sharper, more persistent foam band
        float edgeSharp = smoothstep(0.0, 0.7, foamDepthFade)
                        * (1.0 + input.depthGradient * 2.0);

        float foamAmt = saturate((foamNoise * 0.65 + wavePulse * 0.35) * edgeSharp)
                      * oceanFoamIntensity;

        finalColor = lerp(finalColor, float3(0.94, 0.97, 1.0), foamAmt);
        alpha      = max(alpha, foamAmt * foamDepthFade);
    }

    float4 result = float4(finalColor, alpha);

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
                                               oceanFresnelPower, oceanReflectionStrength, oceanSpecularPower);
                result = lerp(result, ice, effFreeze);
            }
        }
    }

    // ── Fog ───────────────────────────────────────────────────────────────────
    half4 fogPart = GetFog(dist, GetCamera().position, V);
    result.rgb    = lerp(result.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(result);
}
