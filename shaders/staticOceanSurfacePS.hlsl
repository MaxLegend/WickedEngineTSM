// staticOceanSurfacePS.hlsl
// Optical depth: waterDepth / NdotV — longer ray through water at grazing angles.
// Vertical depth used only for foam and edge fade.

#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "ShaderInterop_OceanSurfaceAll.h"
#include "waterSurfaceHF.hlsli"
#include "lightingHF.hlsli"

[earlydepthstencil]
float4 main(WaterPSInput input) : SV_TARGET
{
    if (input.waterDepth < 0.001)
        discard;

    float edgeSoftness = saturate(1.0 - input.depthGradient);
    float depthDX      = abs(ddx(input.waterDepth));
    float depthDY      = abs(ddy(input.waterDepth));
    float screenEdge   = saturate(1.0 - (depthDX + depthDY) * 50.0);
    float edgeBlend    = min(edgeSoftness, screenEdge);

    float ditherThresh = ditherPattern(input.pos.xy);
    if (input.waterDepth < 0.1 && input.waterDepth < ditherThresh * 0.15)
        discard;

    float3 V        = input.GetViewDir();
    float  dist     = input.GetDistance();
    float2 screenUV = input.pos.xy * GetCamera().internal_resolution_rcp;

    // Optical depth: ray travels farther through water at grazing angles
    // cos(theta) = dot(V, up); clamp prevents division artifacts at 90 deg
    float NdotV      = max(dot(V, float3(0, 1, 0)), 0.05);
    float optDepth   = input.waterDepth / NdotV; // actual light path length through water

    float2 flowDir = float2(0, 0);
    [branch]
    if (oceanFlowTexIndex >= 0)
    {
        flowDir = bindless_textures_float2[descriptor_index(oceanFlowTexIndex)]
            .SampleLevel(sampler_linear_clamp, input.uv, 0);
    }
    float  flowStrength  = length(flowDir);
    float2 flowDirNorm   = flowStrength > 0.001 ? normalize(flowDir) : float2(0, 0);
    float  flowPhase     = frac(oceanTime * flowStrength * 0.5 * 0.1);
    float2 flowOffset1   = flowDirNorm * flowPhase * 0.3;
    float2 flowOffset2   = flowDirNorm * frac(flowPhase + 0.5) * 0.3;

    ShaderWeather weather = GetWeather();
    float3 sunDir   = normalize(unpack_half3(weather.sun_direction));
    float3 sunColor = unpack_half3(weather.sun_color);

    // Color uses optical depth — looks darker/deeper at grazing angles
    float4 baseColor = calculateWaterColor(optDepth, oceanWaterColor, oceanDeepWaterColor, oceanMaxVisibleDepth);
    float3 N         = normalize(input.normal);

    float2 rippleUV1 = input.worldPos.xz * 0.4 + oceanTime * 0.02 + flowOffset1;
    float2 rippleUV2 = input.worldPos.xz * 0.2 - oceanTime * 0.01 + flowOffset2;
    float  ripple1   = gradientNoise(rippleUV1);
    float  ripple2   = gradientNoise(rippleUV2);

    float  epsilon = 0.05;
    float  h  = ripple1 * 0.5 + ripple2 * 0.3;
    float  hx = (gradientNoise(rippleUV1 + float2(epsilon, 0)) * 0.5 + gradientNoise(rippleUV2 + float2(epsilon, 0)) * 0.3) - h;
    float  hz = (gradientNoise(rippleUV1 + float2(0, epsilon)) * 0.5 + gradientNoise(rippleUV2 + float2(0, epsilon)) * 0.3) - h;
    float3 rippleNormal = normalize(float3(-hx * 4.0, 1.0, -hz * 4.0));

    float  rippleStrength = 0.5 * edgeBlend;
    float3 finalNormal    = normalize(lerp(N, rippleNormal, rippleStrength));

    float slopeGradient = 0.0;
    [branch]
    if (oceanWaveTexIndex >= 0)
    {
        float texelSize = 1.0 / 256.0;
        float h0  = bindless_textures_float[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, input.uv,                        0);
        float hxS = bindless_textures_float[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, input.uv + float2(texelSize, 0),  0);
        float hzS = bindless_textures_float[descriptor_index(oceanWaveTexIndex)].SampleLevel(sampler_linear_clamp, input.uv + float2(0, texelSize),  0);
        slopeGradient = length(float2(hxS - h0, hzS - h0)) * 10.0;
    }
    float slopeDamping = saturate(1.0 - slopeGradient);

    float fresnel = waterFresnel(V, finalNormal, oceanFresnelPower);

    // Refraction: extinction uses optical depth
    float3 refractionColor = baseColor.rgb;
    [branch]
    if (oceanRefractionStrength > 0.001 && GetCamera().texture_refraction_index >= 0)
    {
        float2 refrUV    = saturate(screenUV + finalNormal.xz * oceanRefractionStrength * 0.1);
        float3 refracted = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
            .SampleLevel(sampler_linear_clamp, refrUV, 0).rgb;
        float3 extinction = calculateExtinction(optDepth, oceanExtinctionColor);
        refractionColor = refracted * extinction + baseColor.rgb * (1.0 - extinction);
    }

    float3 R = reflect(-V, finalNormal);
    float  reflectionRoughness = 2.0 + saturate(flowStrength * 3.0) * 2.0;
    float3 reflectionColor = float3(0, 0, 0);
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        reflectionColor = cubemap.SampleLevel(sampler_linear_clamp, R, reflectionRoughness).rgb;
    }
    else
    {
        reflectionColor = GetDynamicSkyColor(R, false, false, true);
    }
    reflectionColor *= (baseColor.rgb * 0.5 + 0.5);

    float3 finalColor = lerp(refractionColor, reflectionColor, fresnel * oceanReflectionStrength);

    // Ambient IBL
    [branch]
    if (GetScene().globalprobe >= 0)
    {
        TextureCube<half4> ambCube = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
        float3 ambient = ambCube.SampleLevel(sampler_linear_clamp, finalNormal, 7.0).rgb;
        finalColor += baseColor.rgb * ambient * 0.25;
    }
    else
    {
        finalColor += baseColor.rgb * GetDynamicSkyColor(finalNormal, false, false, false) * 0.25;
    }

    float NdotL = saturate(dot(finalNormal, sunDir));
    finalColor += baseColor.rgb * NdotL * 0.3;
    float specular = calculateSpecular(V, finalNormal, sunDir, oceanSpecularPower) * oceanReflectionStrength;
    finalColor += sunColor * specular * 2.0;

    // SSS uses vertical depth — physically it's the local water column
    float sss = saturate(1.0 - input.waterDepth / 2.0);
    finalColor += baseColor.rgb * sunColor * NdotL * sss * 0.5;

    // Foam uses VERTICAL depth — foam is a surface phenomenon, not view-dependent
    [branch]
    if (oceanFoamIntensity > 0.001)
    {
        float foam = calculateFoam(input.waterDepth, flowDir, oceanFoamThreshold, oceanFoamIntensity, input.worldPos.xz, oceanTime);
        finalColor = lerp(finalColor, float3(0.9, 0.95, 1.0), foam * edgeBlend);
    }
    float edgeFoam  = pow(1.0 - saturate(input.waterDepth / oceanFoamThreshold), 2.0);
    edgeFoam       *= smoothstep(0.3, 0.6, gradientNoise(input.worldPos.xz * 2.0 + oceanTime * 0.5));
    finalColor       = lerp(finalColor, float3(1, 1, 1), edgeFoam * 0.7 * slopeDamping * edgeBlend);

    // Caustics use vertical depth
    [branch]
    if (input.waterDepth < 3.0)
    {
        float causticDepth = saturate(1.0 - input.waterDepth / 3.0);
        float2 cUV = input.worldPos.xz * 0.5;
        float c1 = gradientNoise(cUV + oceanTime * 0.1);
        float c2 = gradientNoise(cUV * 1.3 - oceanTime * 0.15);
        finalColor += sunColor * pow(abs(c1 - c2), 2.0) * 3.0 * causticDepth * NdotL * 0.3 * slopeDamping * edgeBlend;
    }

    // Alpha — vertical depth for edge fade, optical depth for deep-water opacity
    float alpha = baseColor.a; // alpha from color blend already uses optDepth via baseColor

    // Shoreline fade (vertical — edge shape should not depend on view angle)
    alpha *= smoothstep(0.0, 1.0, saturate(input.waterDepth / 0.3)) * edgeBlend;

    // Deep water opacity driven by optical depth: more opaque when ray travels far through water
    alpha = lerp(alpha, 1.0, saturate(optDepth / oceanMaxVisibleDepth));

    // Distance fade
    alpha *= saturate(1.0 - (dist - GetCamera().z_far * 0.7) / (GetCamera().z_far * 0.3));

    // UV border fade
    alpha *= smoothstep(0.0, 0.05, input.uv.x) * smoothstep(1.0, 0.95, input.uv.x)
           * smoothstep(0.0, 0.05, input.uv.y) * smoothstep(1.0, 0.95, input.uv.y);

    // Minimum visibility for deep water (vertical depth — don't let holes appear from above)
    alpha = max(alpha, saturate(input.waterDepth / 1.0) * 0.3);

    float4 result = float4(finalColor, alpha);
    half4  fog    = GetFog(dist, GetCamera().position, V);
    result.rgb    = lerp(result.rgb, fog.rgb, fog.a);

    return saturateMediump(result);
}
