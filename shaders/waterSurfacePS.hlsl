#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"
#include "lightingHF.hlsli"
#include "iceSurfaceHF.hlsli"

Texture2D<half4>  texture_waterFlow   : register(t1); // .x=depth, .y=freeze state, .zw=velXZ
Texture2D<float>  texture_waterHeight : register(t0);

// =============================================================================
// SEASCAPE WAVE SYSTEM
// =============================================================================
static const int      WTR_ITER   = 4;
static const float    WTR_HEIGHT = 2.0; // TEST: extreme (was 0.35)
static const float    WTR_CHOPPY = 3.0;
static const float    WTR_SPEED  = 0.7;
static const float    WTR_FREQ   = 0.35;
static const float    WTR_PI     = 3.141592653;
static const float2x2 WTR_OCT_M  = float2x2(1.6, 1.2, -1.2, 1.6);

float wtrHash(float2 p)
{
    return frac(sin(dot(p, float2(127.1, 311.7))) * 43758.5453123);
}

float wtrNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return -1.0 + 2.0 * lerp(
        lerp(wtrHash(i),                wtrHash(i + float2(1, 0)), u.x),
        lerp(wtrHash(i + float2(0, 1)), wtrHash(i + float2(1, 1)), u.x), u.y);
}

float wtrOctave(float2 uv, float choppy)
{
    uv += wtrNoise(uv);
    float2 wv  = 1.0 - abs(sin(uv));
    float2 swv = abs(cos(uv));
    wv = lerp(wv, swv, wv);
    return pow(1.0 - pow(wv.x * wv.y, 0.65), choppy);
}

float wtrWaveHeight(float2 xz)
{
    float  t      = 1.0 + time * WTR_SPEED;
    float  freq   = WTR_FREQ;
    float  amp    = WTR_HEIGHT;
    float  choppy = WTR_CHOPPY;
    float2 uv     = xz;
    uv.x         *= 0.75;

    float h = 0.0;
    [unroll]
    for (int i = 0; i < WTR_ITER; ++i)
    {
        float d  = wtrOctave((uv + t) * freq, choppy);
              d += wtrOctave((uv - t) * freq, choppy);
        h       += d * amp;
        uv       = mul(uv, WTR_OCT_M);
        freq    *= 1.9;
        amp     *= 0.22;
        choppy   = lerp(choppy, 1.0, 0.2);
    }
    return h;
}

float3 wtrGetNormal(float2 xz, float eps)
{
    float h0 = wtrWaveHeight(xz);
    float hx = wtrWaveHeight(xz + float2(eps, 0)) - h0;
    float hz = wtrWaveHeight(xz + float2(0, eps)) - h0;
    return normalize(float3(-hx, eps, -hz));
}

// =============================================================================
// LIQUID WATER SHADING — returns pre-fog (rgb, alpha). Caller applies fog once.
// =============================================================================
float4 ComputeWaterSurface(WaterPSInput input, float ppDepth)
{
    float2 pixelUV = input.uv;
    float  edgeBlend = smoothstep(0.0, 1.0, saturate(ppDepth / 0.2));

    // Freshwater (river/lake) look: PALER + shifted toward GREEN vs the configured blue
    // by lerping 50% toward a muted green-teal target. ONLY the colour is changed; the sea
    // keeps its own blue (handled in the ocean PS).
    const float3 freshWater = float3(0.10, 0.17, 0.14); // muted green-teal (river)
    float4 wColor = float4(saturate(lerp(waterColor.rgb,     freshWater,        0.5)), waterColor.a);
    float4 wDeep  = float4(saturate(lerp(deepWaterColor.rgb, freshWater * 0.55, 0.5)), deepWaterColor.a);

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
    float  seaEps  = max(0.05, dist * 0.003);
    float  seaLOD  = exp(-dist * 0.002);   // 1.0 at 0m → ~0.37 at 500m
    float3 rawN    = wtrGetNormal(input.worldPos.xz, seaEps);
    float3 waveN   = normalize(float3(rawN.x * seaLOD, rawN.y, rawN.z * seaLOD));

    float3 N = normalize(lerp(normalize(input.normal), waveN, 0.5 * edgeBlend));

    // ── Ambient ───────────────────────────────────────────────────────────────
    float3 ambient = max(saturate((float3)GetAmbient(N)), 0.03);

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
    float4 baseWC      = calculateWaterColor(opticalDepth, wColor, wDeep, maxVisibleDepth);
    float3 underwaterC = baseWC.rgb * ambient;

    [branch]
    if (refractionStrength > 0.001 && GetCamera().texture_refraction_index >= 0)
    {
        float2 refrUV     = saturate(screenUV + N.xz * refractionStrength);
        float3 refracted  = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
                               .SampleLevel(sampler_linear_clamp, refrUV, 2.0).rgb;
        float3 extinction = calculateExtinction(opticalDepth, extinctionColor);
        underwaterC       = refracted * extinction + underwaterC * (1.0 - extinction);
    }

    // ── Shading ───────────────────────────────────────────────────────────────
    float fresnel = 1.0 - saturate(dot(N, V));
    fresnel = min(fresnel * fresnel * fresnel, 0.5);

    float3 R = reflect(-V, N);
    float3 reflected = GetDynamicSkyColor(R, true, false, false);
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        half3 probeColor = cubemap.SampleLevel(sampler_linear_clamp, R, 2.0).rgb;
        reflected = lerp(reflected, (float3)probeColor, 0.35);
    }

    float sunDiff  = pow(saturate(dot(N, sunDir)  * 0.4 + 0.6), 80.0) * shadowTerm;
    float moonDiff = pow(saturate(dot(N, moonDir) * 0.4 + 0.6), 80.0);

    float3 seaWater = wColor.rgb;
    float3 litWater = underwaterC;
    litWater += sunDiff  * saturate(sunColor)  * seaWater * 0.12;
    litWater += moonDiff * saturate(moonColor) * seaWater * 0.06;

    float3 finalColor = lerp(litWater, reflected, fresnel * reflectionStrength);

    // Specular — tight Blinn-Phong, fades at distance to prevent aliased shimmer
    float3 sunColorLDR = saturate(sunColor);
    float sPow  = max(specularPower * 8.0, 256.0);
    float sNrm  = (sPow + 8.0) / (WTR_PI * 8.0);
    float specDistFade = exp(-max(dist - 30.0, 0.0) * 0.01);
    finalColor += sunColorLDR * pow(max(dot(R, sunDir), 0.0), sPow) * sNrm * 0.15
                  * shadowTerm * reflectionStrength * specDistFade;

    float mPow = max(sPow * 0.15, 32.0);
    float mNrm = (mPow + 8.0) / (WTR_PI * 8.0);
    finalColor += saturate(moonColor) * pow(max(dot(R, moonDir), 0.0), mPow) * mNrm * 0.05
                  * reflectionStrength * 0.25 * specDistFade;

    // ── Shore foam — осветляет мелководные края ──────────────────────────────
    static const float SHORE_FADE_WIDTH = 0.5; // м — плавный вход у берега
    float foamDepthFade = saturate(1.0 - ppDepth / max(foamThreshold, 0.001));
    float foamAmt = 0.0;
    [branch]
    if (foamDepthFade > 0.001 && foamIntensity > 0.001)
    {
        float2 worldXZ   = input.worldPos.xz;
        float  ft        = time * 0.35;
        float  noiseA    = fbm(worldXZ * 0.20 + float2( ft,        ft * 0.55), 3);
        float  noiseB    = fbm(worldXZ * 0.45 + float2(-ft * 0.70, ft * 0.30), 2);
        float  foamNoise = saturate(noiseA * 0.55 + noiseB * 0.45 + 0.25);
        float  waveH     = wtrWaveHeight(worldXZ);
        float  wavePulse = smoothstep(0.0, WTR_HEIGHT * 0.6, waveH);
        float  edgeSharp = smoothstep(0.0, 0.7, foamDepthFade)
                         * (1.0 + input.depthGradient * 2.0);
        foamAmt = saturate((foamNoise * 0.65 + wavePulse * 0.35) * edgeSharp)
                * foamIntensity;
        finalColor = lerp(finalColor, float3(0.94, 0.97, 1.0), foamAmt * 0.55);
    }

    // ── Alpha — Beer-Lambert, идентично oceanCDLOD ────────────────────────────
    static const float WATER_EXTINCTION_SCALE = 3.0;
    float beerAlpha = 1.0 - exp(-opticalDepth / max(maxVisibleDepth, 0.001) * WATER_EXTINCTION_SCALE);
    float alpha     = saturate(beerAlpha);
    alpha *= saturate(1.0 - (dist - GetCamera().z_far * 0.7) / (GetCamera().z_far * 0.3));
    alpha *= smoothstep(0.0, 0.05, pixelUV.x) * smoothstep(1.0, 0.95, pixelUV.x)
           * smoothstep(0.0, 0.05, pixelUV.y) * smoothstep(1.0, 0.95, pixelUV.y);
    alpha  = max(alpha, saturate(ppDepth / 1.0) * 0.3);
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
                                 ppDepth, 1.0, fresnelPower, reflectionStrength, specularPower);
    }
    else
    {
        surf = ComputeWaterSurface(input, ppDepth);             // liquid
        [branch]
        if (freeze > 0.001)
        {
            float4 ice = ComputeIceSurface(input.worldPos, input.GetViewDir(), input.pos.xy, input.uv,
                                           ppDepth, freeze, fresnelPower, reflectionStrength, specularPower);
            surf = lerp(surf, ice, freeze);                     // boundary blend
        }
    }

    // ── Fog (applied once on the blended result) ──────────────────────────────
    float3 V    = input.GetViewDir();
    float  dist = input.GetDistance();
    half4  fogPart = GetFog(dist, GetCamera().position, V);
    surf.rgb = lerp(surf.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(surf);
}
