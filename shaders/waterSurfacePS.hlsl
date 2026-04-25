#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"
#include "lightingHF.hlsli"

Texture2D<float2> texture_waterFlow : register(t1);
Texture2D<float> texture_waterHeight : register(t0);

[earlydepthstencil]
float4 main(WaterPSInput input) : SV_TARGET
{
    // DEBUG modes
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

    if (input.waterDepth < 0.001)
    {
        discard;
    }

    // Edge detection using depth gradient
    float edgeSoftness = saturate(1.0 - input.depthGradient);

    // Additional ddx/ddy based edge detection
    float depthDX = abs(ddx(input.waterDepth));
    float depthDY = abs(ddy(input.waterDepth));
    float screenSpaceEdge = saturate(1.0 - (depthDX + depthDY) * 50.0);

    // Combine edge detection methods
    float edgeBlend = min(edgeSoftness, screenSpaceEdge);

    // Dithered alpha test for very thin edges
    float ditherThreshold = ditherPattern(input.pos.xy);
    if(input.waterDepth < 0.1 && input.waterDepth < ditherThreshold * 0.15)
    {
        discard;
    }

    float3 V = input.GetViewDir();
    float dist = input.GetDistance();
    // Optical path length through water, corrected for view angle.
    // Prevents shallow-angle views from appearing more transparent than top-down views.
    float cosViewAngle = max(abs(V.y), 0.15); // clamp avoids inf at grazing angles
    float opticalDepth = input.waterDepth / cosViewAngle;

    float2 screenUV = input.pos.xy * GetCamera().internal_resolution_rcp;

    // Sample flow direction
    float2 flowDir = float2(0, 0);
    [branch]
    if (waterFlowTextureIndex >= 0)
    {
        flowDir = bindless_textures_float2[descriptor_index(waterFlowTextureIndex)]
            .SampleLevel(sampler_linear_clamp, input.uv, 0);
    }

    float flowStrength = length(flowDir);
    float2 flowDirNorm = flowStrength > 0.001 ? normalize(flowDir) : float2(0, 0);

    // Calculate flow offset for animated textures (flow visualization)
    float flowSpeed = flowStrength * 0.5;
    float flowPhase = frac(time * flowSpeed * 0.1);
    float2 flowOffset1 = flowDirNorm * flowPhase * 0.3;
    float2 flowOffset2 = flowDirNorm * frac(flowPhase + 0.5) * 0.3;

    ShaderWeather weather = GetWeather();
    float3 sunDir = normalize(unpack_half3(weather.sun_direction));
    float3 sunColor = unpack_half3(weather.sun_color);
    float4 baseWaterColor = calculateWaterColor(
        opticalDepth,
        waterColor,
        deepWaterColor,
        maxVisibleDepth
    );
    float3 N = normalize(input.normal);

    // Base ripples with flow offset
    float2 rippleUV1 = input.worldPos.xz * 0.4 + time * 0.02 + flowOffset1;
    float2 rippleUV2 = input.worldPos.xz * 0.2 - time * 0.01 + flowOffset2;

float ripple1 = gradientNoise(rippleUV1);
float ripple2 = gradientNoise(rippleUV2);

// Micro-sparkle layer — high-frequency normals for sun glints
float2 sparkUV1 = input.worldPos.xz * 4.5f + time * 0.09f;
float2 sparkUV2 = input.worldPos.xz * 7.0f - time * 0.15f;
float2 sparkUV3 = input.worldPos.xz * 3.2f + float2(time * 0.07f, -time * 0.11f);

float epsilon = 0.05;
float h = ripple1 * 0.5 + ripple2 * 0.3;
float hx = (gradientNoise(rippleUV1 + float2(epsilon, 0)) * 0.5 +
            gradientNoise(rippleUV2 + float2(epsilon, 0)) * 0.3) - h;
float hz = (gradientNoise(rippleUV1 + float2(0, epsilon)) * 0.5 +
            gradientNoise(rippleUV2 + float2(0, epsilon)) * 0.3) - h;
float3 rippleNormal = normalize(float3(-hx * 4.0, 1.0, -hz * 4.0));

// Compute micro-sparkle normal via finite differences at high frequency
float sparkEps = 0.02f;
float sH  = gradientNoise(sparkUV1) * 0.5f + gradientNoise(sparkUV2) * 0.35f + gradientNoise(sparkUV3) * 0.15f;
float sHx = (gradientNoise(sparkUV1 + float2(sparkEps, 0)) * 0.5f +
             gradientNoise(sparkUV2 + float2(sparkEps, 0)) * 0.35f +
             gradientNoise(sparkUV3 + float2(sparkEps, 0)) * 0.15f) - sH;
float sHz = (gradientNoise(sparkUV1 + float2(0, sparkEps)) * 0.5f +
             gradientNoise(sparkUV2 + float2(0, sparkEps)) * 0.35f +
             gradientNoise(sparkUV3 + float2(0, sparkEps)) * 0.15f) - sH;
float3 sparkleNormal = normalize(float3(-sHx * 10.0f, 1.0f, -sHz * 10.0f));

    // Micro-normals based on flow direction
    float3 microNormal = float3(0, 1, 0);
    if (flowStrength > 0.02)
    {
        // Create flow-aligned noise pattern
        float2 flowAlignedUV = input.worldPos.xz * 0.8;
        float flowNoise1 = gradientNoise(flowAlignedUV + flowDirNorm * time * 0.15);
        float flowNoise2 = gradientNoise(flowAlignedUV * 1.5 - flowDirNorm * time * 0.1);

        // Generate micro-normals perpendicular to flow
        float microHx = gradientNoise(flowAlignedUV + float2(epsilon, 0) + flowDirNorm * time * 0.15) - flowNoise1;
        float microHz = gradientNoise(flowAlignedUV + float2(0, epsilon) + flowDirNorm * time * 0.15) - flowNoise1;

        microNormal = normalize(float3(-microHx * 2.0, 1.0, -microHz * 2.0));

        // Blend micro-normals based on flow strength
        float microBlend = saturate(flowStrength * 5.0) * 0.3;
        rippleNormal = normalize(lerp(rippleNormal, microNormal, microBlend));
    }

    float rippleStrength = 0.5 * edgeBlend;
    float3 finalNormal = normalize(lerp(N, rippleNormal, rippleStrength));

    // Add flow directional bias to normals
    if (flowStrength > 0.01)
    {
        float3 flowNormal = normalize(float3(flowDir.x * 0.8, 1.0, flowDir.y * 0.8));
        finalNormal = normalize(lerp(finalNormal, flowNormal, saturate(flowStrength * 0.5)));
    }
 float sparkleMask = saturate(1.0f - flowStrength * 4.0f) * edgeBlend;
    finalNormal = normalize(lerp(finalNormal, sparkleNormal, sparkleMask * 0.35f));
    // Sample neighbor heights to detect steep slopes
    float slopeGradient = 0.0;
    [branch]
    if (waterHeightTextureIndex >= 0)
    {
        float texelSize = 1.0 / 256.0; // Adjust based on actual texture size
        float h0 = bindless_textures_float[descriptor_index(waterHeightTextureIndex)]
            .SampleLevel(sampler_linear_clamp, input.uv, 0);
        float hx = bindless_textures_float[descriptor_index(waterHeightTextureIndex)]
            .SampleLevel(sampler_linear_clamp, input.uv + float2(texelSize, 0), 0);
        float hz = bindless_textures_float[descriptor_index(waterHeightTextureIndex)]
            .SampleLevel(sampler_linear_clamp, input.uv + float2(0, texelSize), 0);

        // Calculate gradient magnitude
        float2 gradient = float2(hx - h0, hz - h0);
        slopeGradient = length(gradient) * 10.0; // Scale for visibility
    }

    // Reduce visual artifacts on steep slopes by dampening effects
    float slopeDamping = saturate(1.0 - slopeGradient);
    rippleStrength *= slopeDamping;

    #if DEBUG_MODE == 5
    float fresnelDbg = waterFresnel(V, finalNormal, fresnelPower);
    return float4(fresnelDbg, fresnelDbg, fresnelDbg, 1.0);
    #endif

    float fresnel = waterFresnel(V, finalNormal, fresnelPower);

    float3 refractionColor = baseWaterColor.rgb;
    [branch]
    if (refractionStrength > 0.001 && GetCamera().texture_refraction_index >= 0)
    {
        // Add flow-based blur to refraction
        float refractionBlur = saturate(flowStrength * 2.0);
        float2 refractionUV = screenUV + finalNormal.xz * refractionStrength * 0.1;
        refractionUV = saturate(refractionUV);

        float3 refracted = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
            .SampleLevel(sampler_linear_clamp, refractionUV, refractionBlur * 2.0).rgb;
        float3 extinction = calculateExtinction(opticalDepth, extinctionColor);
        refractionColor = refracted * extinction + baseWaterColor.rgb * (1.0 - extinction);
    }

    // REFLECTION LOGIC with flow-based blur
    float3 R = reflect(-V, finalNormal);
    float3 reflectionColor = float3(0, 0, 0);

    // Mip level based on flow strength for natural blur
    float reflectionRoughness = 2.0 + saturate(flowStrength * 3.0) * 2.0;

// Dynamic sky for time-of-day correctness (adapts to dawn/dusk/night)
reflectionColor = GetDynamicSkyColor(R, false, false, false);
[branch]
if (GetScene().globalprobe >= 0)
{
    // Blend probe with dynamic sky — probe adds local detail, sky handles TOD
    TextureCube<half4> cubemap = bindless_cubemaps_half4[descriptor_index(GetScene().globalprobe)];
    half3 probeColor = cubemap.SampleLevel(sampler_linear_clamp, R, reflectionRoughness).rgb;
    reflectionColor = lerp(reflectionColor, (float3)probeColor, 0.35);
}

    reflectionColor *= (baseWaterColor.rgb * 0.5 + 0.5);

    // Combine using Fresnel
    float3 finalColor = lerp(refractionColor, reflectionColor, fresnel * reflectionStrength);

    // Direct Sun Diffuse
float NdotL = saturate(dot(finalNormal, sunDir));
// Ambient from environment (time-of-day aware: dark at night, bright at noon)
float3 ambient = GetAmbient(finalNormal);
// Direct diffuse modulated by sun color (dims at sunrise/sunset/night)
float3 diffuse = baseWaterColor.rgb * sunColor * NdotL * 0.3;
finalColor += diffuse + ambient * baseWaterColor.rgb * 0.25;

    // Direct Sun Specular
 // Base specular from main normal
    float specular = calculateSpecular(V, finalNormal, sunDir, specularPower);
    specular *= reflectionStrength;
    finalColor += sunColor * specular * 2.0;

    // Sun glint from micro-sparkle normals — sharp bright spots on calm water
    float glint = calculateSpecular(V, sparkleNormal, sunDir, 320.0f);
    glint = pow(glint, 1.5f); // emphasize bright spots
    float glintMask = saturate(1.0f - flowStrength * 3.0f) * edgeBlend;
    finalColor += sunColor * glint * 5.0f * glintMask;

    // Subsurface Scattering
    float sss = saturate(1.0 - opticalDepth / 2.0);
    float3 sssColor = baseWaterColor.rgb * sunColor * NdotL * sss * 0.5;
    finalColor += sssColor;

    // Flow visualization with edge smoothing
    if (flowStrength > 0.05)
    {
        float2 flowStreakUV = input.worldPos.xz * 0.3;
        float flowStreak = gradientNoise(flowStreakUV + flowDirNorm * time * 0.2);
        flowStreak = pow(saturate(flowStreak), 4.0);

        float3 flowColor = float3(0.7, 0.85, 1.0) * flowStreak * saturate(flowStrength * 2.0);
        finalColor += flowColor * 0.15 * edgeBlend;
    }

    // Foam Logic with edge smoothing
    [branch]
    if (foamIntensity > 0.001)
    {
        float foam = calculateFoam(
            input.waterDepth,
            flowDir,
            foamThreshold,
            foamIntensity,
            input.worldPos.xz,
            time
        );

        float3 foamColor = float3(0.9, 0.95, 1.0);
        finalColor = lerp(finalColor, foamColor, foam * edgeBlend);
    }

    // Edge Foam with edge smoothing
    float edgeFoam = 1.0 - saturate(input.waterDepth / foamThreshold);
    edgeFoam = pow(edgeFoam, 2.0);
    float edgeNoise = gradientNoise(input.worldPos.xz * 2.0 + time * 0.5);
    edgeFoam *= smoothstep(0.3, 0.6, edgeNoise);
    float3 edgeFoamColor = float3(1.0, 1.0, 1.0);
    finalColor = lerp(finalColor, edgeFoamColor, edgeFoam * 0.7 * slopeDamping * edgeBlend);

    // Caustics
    [branch]
    if (input.waterDepth < 3.0)
    {
        float causticDepth = saturate(1.0 - opticalDepth / 3.0);
        float2 causticUV = input.worldPos.xz * 0.5;
        float caustic1 = gradientNoise(causticUV + time * 0.1);
        float caustic2 = gradientNoise(causticUV * 1.3 - time * 0.15);
        float caustics = abs(caustic1 - caustic2);
        caustics = pow(caustics, 2.0) * 3.0;

        finalColor += sunColor * caustics * causticDepth * NdotL * 0.3 * slopeDamping * edgeBlend;
    }

    // Alpha / Fade Logic with edge smoothing
    float alpha = baseWaterColor.a;

    // Soft fade based on depth
    float depthAlpha = saturate(input.waterDepth / 0.3);
    depthAlpha = smoothstep(0.0, 1.0, depthAlpha);

    // Apply edge blending
    alpha *= depthAlpha * edgeBlend;

    // Distance fade
    alpha = lerp(alpha, 1.0, saturate(opticalDepth / maxVisibleDepth));
    float distanceFade = saturate(1.0 - (dist - GetCamera().z_far * 0.7) / (GetCamera().z_far * 0.3));
    alpha *= distanceFade;

    // UV edge fade
    float edgeFadeX = smoothstep(0.0, 0.05, input.uv.x) * smoothstep(1.0, 0.95, input.uv.x);
    float edgeFadeZ = smoothstep(0.0, 0.05, input.uv.y) * smoothstep(1.0, 0.95, input.uv.y);
    alpha *= edgeFadeX * edgeFadeZ;

    // Ensure minimum visibility for deep water
    alpha = max(alpha, saturate(input.waterDepth / 1.0) * 0.3);

    float4 result = float4(finalColor, alpha);

    // Fog blending
    float3 cameraPos = GetCamera().position;
    half4 fogPart = GetFog(dist, cameraPos, V);
    result.rgb = lerp(result.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(result);
}
