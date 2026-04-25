// staticOceanSurfacePS.hlsl — Enhanced ocean rendering
// Physical Fresnel, soft-particle depth edges, normal-distorted refraction, depth-based foam

#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "ShaderInterop_OceanSurfaceAll.h"
#include "waterSurfaceHF.hlsli"
#include "lightingHF.hlsli"

// ============================================================================
// HELPERS
// ============================================================================

// Schlick Fresnel — F0 = 0.02 for water (IOR ~1.33)
float FresnelSchlickWater(float cosTheta)
{
    const float F0 = 0.02;
    float f = 1.0 - saturate(cosTheta);
    float f2 = f * f;
    return F0 + (1.0 - F0) * (f2 * f2 * f); // pow5
}

// Reconstruct linear depth difference (world-space meters)
// Returns: scene depth below water surface (positive = scene is under water)
float GetSceneDepthBelowSurface(float2 screenUV, float surfaceDepthRaw)
{
    if (GetCamera().texture_depth_index < 0) return 100.0;
    float sceneRaw = texture_depth.SampleLevel(sampler_point_clamp, screenUV, 0);
    // Reversed-Z: higher raw depth = closer. Scene deeper = smaller raw value
    float surfaceLinear = compute_lineardepth(surfaceDepthRaw);
    float sceneLinear   = compute_lineardepth(sceneRaw);
    return sceneLinear - surfaceLinear; // positive when scene is behind water surface
}

// Normal-distorted refraction with depth safety guard
// Returns refracted color from scene color buffer
float3 SampleRefraction(float2 screenUV, float3 waterNormal, float distortStrength, float depthDiff)
{
    if (GetCamera().texture_refraction_index < 0)
        return 0;

    // Scale distortion by depth — thin water barely distorts
    float depthScale = saturate(depthDiff / 3.0);
    float2 distortUV = screenUV + waterNormal.xz * distortStrength * depthScale;
    distortUV = saturate(distortUV);

    // Depth guard: if distorted UV brings us above water, fall back to undistorted
    float distortedSceneDepth = 0;
    if (GetCamera().texture_depth_index >= 0)
        distortedSceneDepth = GetSceneDepthBelowSurface(distortUV, 0);

    float2 finalRefrUV = (distortedSceneDepth > 0.0) ? distortUV : screenUV;

    return bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
        .SampleLevel(sampler_linear_clamp, finalRefrUV, 0).rgb;
}

// ============================================================================
// MAIN
// ============================================================================

[earlydepthstencil]
float4 main(WaterPSInput input) : SV_TARGET
{
    // --- Early discard ---
    if (input.waterDepth < 0.001)
        discard;

    float2 screenUV  = input.pos.xy * GetCamera().internal_resolution_rcp;
    float3 V         = input.GetViewDir(); // towards camera
    float  dist      = input.GetDistance();

    // ----------------------------------------------------------------
    // DEPTH INTERSECTION (soft particles foundation)
    // depthDiff = meters of water column above the scene surface
    // ----------------------------------------------------------------
    float depthDiff = GetSceneDepthBelowSurface(screenUV, input.pos.z);
    depthDiff = max(depthDiff, 0.0);

    // Dithered early discard at the waterline
    float ditherThresh = ditherPattern(input.pos.xy);
    if (depthDiff < 0.05 && depthDiff < ditherThresh * 0.12)
        discard;

    // ----------------------------------------------------------------
    // NORMALS — multi-layer ripples
    // ----------------------------------------------------------------
    float2 flowDir     = float2(0, 0);
    float  flowStrength = 0;
    [branch]
    if (oceanFlowTexIndex >= 0)
    {
        flowDir     = bindless_textures_float2[descriptor_index(oceanFlowTexIndex)]
            .SampleLevel(sampler_linear_clamp, input.uv, 0);
        flowStrength = length(flowDir);
    }
    float2 flowDirNorm = flowStrength > 0.001 ? normalize(flowDir) : float2(0, 0);
    float  flowPhase   = frac(oceanTime * flowStrength * 0.05);
    float2 flowOff1    = flowDirNorm * flowPhase * 0.3;
    float2 flowOff2    = flowDirNorm * frac(flowPhase + 0.5) * 0.3;

    // Large swell normals
    float2 rv1 = input.worldPos.xz * 0.12  + oceanTime * 0.008 + flowOff1;
    float2 rv2 = input.worldPos.xz * 0.07  - oceanTime * 0.006 + flowOff2;
    // Mid-frequency chop
    float2 rv3 = input.worldPos.xz * 0.35  + oceanTime * 0.018 + flowOff1 * 0.5;
    float2 rv4 = input.worldPos.xz * 0.25  - oceanTime * 0.014 - flowOff2 * 0.5;
    // High-frequency micro-detail
    float2 rv5 = input.worldPos.xz * 1.2   + oceanTime * 0.05;
    float2 rv6 = input.worldPos.xz * 1.8   - oceanTime * 0.07;

    const float eps = 0.04;

    // Distance fades computed first so [branch] can skip noise evaluation entirely.
    // distFadeMicro: micro detail vanishes beyond 150m (most bird-eye pixels = 0)
    // distFadeChop:  chop layer vanishes beyond 600m
    float distFadeMicro = saturate(1.0 - dist / 150.0);
    float distFadeChop  = saturate(1.0 - dist / 600.0);
    float distFade      = saturate(1.0 - dist / 600.0);  // Общее затухание для отражений и бликов

    // Build each layer's height field and compute gradient
    float3 nSwell;
    {
        float h  = gradientNoise(rv1) * 0.6 + gradientNoise(rv2) * 0.4;
        float hx = (gradientNoise(rv1 + float2(eps,0)) * 0.6 + gradientNoise(rv2 + float2(eps,0)) * 0.4) - h;
        float hz = (gradientNoise(rv1 + float2(0,eps)) * 0.6 + gradientNoise(rv2 + float2(0,eps)) * 0.4) - h;
        nSwell   = normalize(float3(-hx * 3.0, 1.0, -hz * 3.0));
    }
    // Chop layer: skipped for pixels beyond 600m (distFadeChop == 0, branch coherent per warp)
    float3 nChop = float3(0, 1, 0);
    [branch]
    if (distFadeChop > 0.01)
    {
        float h  = gradientNoise(rv3) * 0.55 + gradientNoise(rv4) * 0.45;
        float hx = (gradientNoise(rv3 + float2(eps,0)) * 0.55 + gradientNoise(rv4 + float2(eps,0)) * 0.45) - h;
        float hz = (gradientNoise(rv3 + float2(0,eps)) * 0.55 + gradientNoise(rv4 + float2(0,eps)) * 0.45) - h;
        nChop    = normalize(float3(-hx * 5.0, 1.0, -hz * 5.0));
    }
    // Micro detail: skipped for pixels beyond 150m (~70-80% of ocean in bird-eye view)
    float3 nMicro = float3(0, 1, 0);
    [branch]
    if (distFadeMicro > 0.01)
    {
        float h  = gradientNoise(rv5) * 0.5 + gradientNoise(rv6) * 0.5;
        float hx = (gradientNoise(rv5 + float2(eps,0)) * 0.5 + gradientNoise(rv6 + float2(eps,0)) * 0.5) - h;
        float hz = (gradientNoise(rv5 + float2(0,eps)) * 0.5 + gradientNoise(rv6 + float2(0,eps)) * 0.5) - h;
        nMicro   = normalize(float3(-hx * 8.0, 1.0, -hz * 8.0));
    }

    float3 N = normalize(input.normal);
    // Blend: swell > chop > micro
    float3 blendedN = normalize(nSwell * float3(1, 0, 1) + float3(0, nSwell.y, 0));
    blendedN = normalize(blendedN + nChop * 0.5 * distFadeChop);    // Фейд для средних волн
    blendedN = normalize(blendedN + nMicro * 0.25 * distFadeMicro); // Строгий фейд для микрорельефа

    float edgeBlend = smoothstep(0.0, 2.5, depthDiff);
    float3 finalNormal = normalize(lerp(N, blendedN, 0.7 * edgeBlend));

    // ----------------------------------------------------------------
    // PHYSICS
    // ----------------------------------------------------------------
    ShaderWeather weather = GetWeather();
    float3 sunDir   = normalize(unpack_half3(weather.sun_direction));
    float3 sunColor = unpack_half3(weather.sun_color);

    // View-angle cosine — the heart of Fresnel
    float NdotV = saturate(dot(finalNormal, V));
    float NdotV_geo = saturate(dot(N, V)); // geometry normal for depth

    // Physical optical depth: ray through water scales with view angle
    float cosTheta  = max(NdotV_geo, 0.05);
    float optDepth  = input.waterDepth / cosTheta;
    // Clamp to avoid extreme values at grazing
    optDepth = min(optDepth, oceanMaxVisibleDepth * 2.0);

    // ----------------------------------------------------------------
    // WATER COLOR — absorption-based
    // ----------------------------------------------------------------
    float4 baseColor = calculateWaterColor(optDepth, oceanWaterColor, oceanDeepWaterColor, oceanMaxVisibleDepth);
    // Ocean darkening at depth (blue-green shift)
    float depthFactor = saturate(optDepth / (oceanMaxVisibleDepth * 0.4));
    baseColor.rgb *= lerp(float3(0.75, 0.82, 0.90), float3(0.18, 0.32, 0.45), depthFactor);
    // Slight gamma curve to pop the shallow turquoise
    baseColor.rgb  = pow(abs(baseColor.rgb), float3(0.9, 0.95, 1.0));

    // ----------------------------------------------------------------
    // REFRACTION (underwater scene, distorted by normals)
    // ----------------------------------------------------------------
    float3 refractionColor = baseColor.rgb;
    [branch]
    if (oceanRefractionStrength > 0.001)
    {
        float3 rawRefraction = SampleRefraction(screenUV, finalNormal,
            oceanRefractionStrength * 0.12, depthDiff);

        // Absorption: deeper water = more colored
        float3 extinction   = calculateExtinction(optDepth, oceanExtinctionColor);
        refractionColor     = rawRefraction * extinction + baseColor.rgb * (1.0 - extinction);

        // Blur underwater scene: deeper = blurrier (large optDepth = high mip)
        // Already done via normal distortion; optionally could use mip chain
    }

    // ----------------------------------------------------------------
    // REFLECTION
    // ----------------------------------------------------------------
    float3 R = reflect(-V, finalNormal);
    float  reflRoughness = lerp(0.5, 4.0, saturate(flowStrength * 2.0 + (1.0 - distFade) * 0.5));
    float3 reflectionColor;
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        float3 probe = cubemap.SampleLevel(sampler_linear_clamp, R, reflRoughness).rgb;
        // Blend probe (local detail) with sky (correct TOD lighting)
        float3 sky = GetDynamicSkyColor(R, false, false, true);
        reflectionColor = lerp(sky, probe, 0.5);
    }
    else
    {
        reflectionColor = GetDynamicSkyColor(R, false, false, true);
    }

    // ----------------------------------------------------------------
    // PHYSICAL FRESNEL — view angle drives reflection/refraction split
    // ----------------------------------------------------------------
    float fresnel = FresnelSchlickWater(NdotV);
    // At grazing angles (low NdotV) → mirror. Top-down (NdotV≈1) → see through.
    float3 finalColor = lerp(refractionColor, reflectionColor, saturate(fresnel * oceanReflectionStrength));

    // ----------------------------------------------------------------
    // AMBIENT + DIFFUSE
    // ----------------------------------------------------------------
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> amb = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        float3 ambient = amb.SampleLevel(sampler_linear_clamp, finalNormal, 8.0).rgb;
        finalColor += baseColor.rgb * ambient * 0.2 * (1.0 - fresnel);
    }
    else
    {
        finalColor += baseColor.rgb * GetAmbientColor() * 0.2 * (1.0 - fresnel);
    }

    float NdotL = saturate(dot(finalNormal, sunDir));
    finalColor += baseColor.rgb * sunColor * NdotL * 0.25 * (1.0 - fresnel);

    // ----------------------------------------------------------------
    // SPECULAR (Blinn-Phong, tuned for sun disk on water)
    // ----------------------------------------------------------------
    float3 H         = normalize(V + sunDir);
    float  NdotH     = saturate(dot(finalNormal, H));
    float  specular  = pow(NdotH, oceanSpecularPower) * oceanReflectionStrength;
    finalColor      += sunColor * specular * 3.0 * edgeBlend;

    // Micro-sparkle specular (high-frequency normal contribution)
    float3 Hm        = normalize(V + sunDir);
    float  sparkSpec = pow(saturate(dot(nMicro, Hm)), 512.0);
    float  sparkMask = saturate(1.0 - flowStrength * 3.0) * distFade * edgeBlend;
    finalColor      += sunColor * sparkSpec * 8.0 * sparkMask;

    // ----------------------------------------------------------------
    // SUBSURFACE SCATTERING (light scatters up through shallow water)
    // ----------------------------------------------------------------
    float sss = saturate(1.0 - input.waterDepth / 2.5);
    sss = sss * sss;
    finalColor += baseColor.rgb * sunColor * NdotL * sss * 0.6;

    // ----------------------------------------------------------------
    // FOAM — depth-buffer intersection foam (soft particles)
    // ----------------------------------------------------------------
    float foamMask = 0.0;
    {
        // Primary: depth-difference foam at waterline
        float shoreFoam = 1.0 - smoothstep(0.0, oceanFoamThreshold * 0.8, depthDiff);
        shoreFoam = pow(shoreFoam, 1.5);

        // Noise for ragged foam edge (3 octaves)
        float n1 = gradientNoise(input.worldPos.xz * 3.2 + oceanTime * 0.35 + flowOff1 * 2.0);
        float n2 = gradientNoise(input.worldPos.xz * 6.5 - oceanTime * 0.22);
        float n3 = gradientNoise(input.worldPos.xz * 1.1 + float2(oceanTime * 0.1, -oceanTime * 0.07));
        float foamNoise = smoothstep(0.18, 0.62, n1 * 0.5 + n2 * 0.3 + n3 * 0.2);

        // Slope damping: foam thins on steep wave faces
        float slopeGrad = 0.0;
        [branch]
        if (oceanWaveTexIndex >= 0)
        {
            // Wave texture is now R16G16B16A16_FLOAT: x=height, y=normalX, z=normalZ.
            float ts = 1.0 / 256.0;
            float h0 = (float)bindless_textures_half4[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, input.uv, 0).x;
            float hx = (float)bindless_textures_half4[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, input.uv + float2(ts, 0), 0).x;
            float hz = (float)bindless_textures_half4[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, input.uv + float2(0, ts), 0).x;
            slopeGrad = saturate(length(float2(hx - h0, hz - h0)) * 8.0);
        }
        float slopeDamp = 1.0 - slopeGrad;

        // Wave-crest foam
        float crestFoam = calculateFoam(input.waterDepth, flowDir, oceanFoamThreshold * 2.0,
            oceanFoamIntensity, input.worldPos.xz, oceanTime);

        foamMask = max(shoreFoam * foamNoise * slopeDamp, crestFoam * slopeDamp);
        foamMask = saturate(foamMask);
    }
    float3 foamColor = lerp(float3(0.72, 0.84, 0.94), float3(0.98, 0.99, 1.0), foamMask);
    finalColor = lerp(finalColor, foamColor, foamMask * 0.85 * edgeBlend);

    // ----------------------------------------------------------------
    // CAUSTICS (shallow only, scene-depth gated)
    // ----------------------------------------------------------------
    [branch]
    if (input.waterDepth < 4.0 && NdotL > 0.1)
    {
        float causticDepth = saturate(1.0 - input.waterDepth / 4.0) * sss;
        float2 cUV = input.worldPos.xz * 0.45;
        float c1 = gradientNoise(cUV + oceanTime * 0.12);
        float c2 = gradientNoise(cUV * 1.4 - oceanTime * 0.18);
        float caustic = pow(abs(c1 - c2), 1.8) * 4.0;
        finalColor += sunColor * caustic * causticDepth * NdotL * 0.25 * edgeBlend;
    }

    // ----------------------------------------------------------------
    // ALPHA — soft edges using depthDiff
    // ----------------------------------------------------------------
    // Primary softness from depth intersection
    float softEdge = smoothstep(0.0, 0.8, depthDiff);

    // Noisy waterline for organic look
    float edgeNoise = smoothstep(0.25, 0.70,
        gradientNoise(input.worldPos.xz * 1.3 + oceanTime * 0.06) + 0.3);
    softEdge *= edgeNoise;

    // Opacity from optical depth: deep = opaque
    float depthOpacity = saturate(optDepth / (oceanMaxVisibleDepth * 0.5));
    float alpha = lerp(softEdge, 1.0, depthOpacity);

    // UV border fade
    float2 border = float2(
        smoothstep(0.0, 0.04, input.uv.x) * smoothstep(1.0, 0.96, input.uv.x),
        smoothstep(0.0, 0.04, input.uv.y) * smoothstep(1.0, 0.96, input.uv.y));
    alpha *= border.x * border.y;

    // Distance fade
    alpha *= saturate(1.0 - (dist - GetCamera().z_far * 0.72) / (GetCamera().z_far * 0.28));

    // Minimum alpha for open ocean (never fully transparent far from shore)
    float openOceanMin = saturate(input.waterDepth / 1.5) * 0.35;
    alpha = max(alpha, openOceanMin);

    // ----------------------------------------------------------------
    // FOG
    // ----------------------------------------------------------------
    float4 result  = float4(finalColor, alpha);
    half4  fog     = GetFog(dist, GetCamera().position, V);
    result.rgb     = lerp(result.rgb, fog.rgb, fog.a);

    return saturateMediump(result);
}
