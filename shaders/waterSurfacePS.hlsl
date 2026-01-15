// ============================================================================
// WATER SURFACE PIXEL SHADER
// Full-featured water rendering with reflections, refractions, foam, and lighting
// ============================================================================

#define TRANSPARENT
#define WATER
#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"
#include "lightingHF.hlsli"
#include "fogHF.hlsli"

// Additional textures for effects
Texture2D<float2> texture_waterFlow : register(t1);

[earlydepthstencil]
float4 main(WaterPSInput input) : SV_TARGET
{
    // Early out for no water (very strict threshold)
    if (input.waterDepth < 0.01)
    {
        discard;
    }

    // ========================================================================
    // SETUP
    // ========================================================================

    float3 V = input.GetViewDir();
    float dist = input.GetDistance();
    float2 screenUV = input.pos.xy * GetCamera().internal_resolution_rcp;
    uint2 pixel = uint2(input.pos.xy);

// ICE EFFECT for polar biome
    bool isPolarBiome = (water.biomeType == 3);
    float iceStrength = isPolarBiome ? 0.8 : 0.0; // 80% frozen in polar biome

    // Sample flow data if available
   float2 flowDir = float2(0, 0);
    [branch]
    if (water.waterFlowTextureIndex >= 0 && !isPolarBiome) // No flow in ice
    {
        float2 flowData = bindless_textures_float2[descriptor_index(water.waterFlowTextureIndex)].SampleLevel(sampler_linear_clamp, input.uv, 0);
        float flowMagnitude = flowData.y;
        flowDir = float2(flowMagnitude * 0.5, 0);
    }

// ========================================================================
    // NORMAL CALCULATION
    // ========================================================================

    // Start with vertex normal
    float3 N = normalize(input.normal);

    // Add detail normals from noise (ripples) - reduced for ice
    float rippleIntensity = lerp(1.0, 0.1, iceStrength); // Almost no ripples in ice

    float2 rippleUV1 = input.worldPos.xz * 0.3 + water.time * 0.05 * rippleIntensity;
    float2 rippleUV2 = input.worldPos.xz * 0.15 - water.time * 0.03 * rippleIntensity;

    float ripple1 = fbm(rippleUV1, 3) * 0.5 * rippleIntensity;
    float ripple2 = fbm(rippleUV2, 3) * 0.3 * rippleIntensity;

    // Calculate ripple normals via central differences
    float epsilon = 0.1;
    float rippleH = ripple1 + ripple2;
    float rippleHx = fbm(rippleUV1 + float2(epsilon, 0), 3) * 0.5 * rippleIntensity +
                     fbm(rippleUV2 + float2(epsilon, 0), 3) * 0.3 * rippleIntensity;
    float rippleHz = fbm(rippleUV1 + float2(0, epsilon), 3) * 0.5 * rippleIntensity +
                     fbm(rippleUV2 + float2(0, epsilon), 3) * 0.3 * rippleIntensity;

    float3 rippleNormal = normalize(float3(
        (rippleH - rippleHx) * 2.0,
        1.0,
        (rippleH - rippleHz) * 2.0
    ));

    // Blend ripple normal with base normal - less blending for ice
    float rippleStrength = 0.3 * saturate(input.waterDepth) * (1.0 - iceStrength * 0.9);
    N = normalize(lerp(N, rippleNormal, rippleStrength));

    // Add flow-based normal distortion - disabled for ice
    float flowStrength = length(flowDir) * (1.0 - iceStrength);
    if (flowStrength > 0.01)
    {
        float3 flowNormal = normalize(float3(flowDir.x * 0.5, 1.0, flowDir.y * 0.5));
        N = normalize(lerp(N, flowNormal, saturate(flowStrength * 0.3)));
    }

    // ========================================================================
    // FRESNEL
    // ========================================================================

    float fresnel = waterFresnel(V, N, water.fresnelPower);

    // ========================================================================
    // BASE WATER COLOR
    // ========================================================================

    float4 waterColor = calculateWaterColor(
        input.waterDepth,
        water.waterColor,
        water.deepWaterColor,
        water.maxVisibleDepth
    );

    // ========================================================================
    // REFRACTION
    // ========================================================================

    float3 refractionColor = waterColor.rgb;

    [branch]
    if (water.refractionStrength > 0.001 && GetCamera().texture_refraction_index >= 0)
    {
        // Perturb UV based on normal
        float2 refractionUV = screenUV + N.xz * water.refractionStrength * 0.1;
        refractionUV = saturate(refractionUV);

        // Sample refraction texture
        float3 refracted = bindless_textures[descriptor_index(GetCamera().texture_refraction_index)]
            .SampleLevel(sampler_linear_clamp, refractionUV, 0).rgb;

        // Apply water color tint and extinction
        float3 extinction = calculateExtinction(input.waterDepth, water.extinctionColor);
        refractionColor = refracted * extinction + waterColor.rgb * (1.0 - extinction);
    }

    // ========================================================================
    // REFLECTION
    // ========================================================================

    float3 reflectionColor = float3(0.5, 0.6, 0.8); // Sky fallback color

    [branch]
    if (water.reflectionStrength > 0.001 && GetCamera().texture_reflection_index >= 0)
    {
        // Calculate reflection UV
        float4 reflectionPos = mul(GetCamera().reflection_view_projection, float4(input.worldPos, 1));
        float2 reflectionUV = clipspace_to_uv(reflectionPos.xy / reflectionPos.w);
        reflectionUV += N.xz * 0.05; // Perturb by normal

        reflectionColor = bindless_textures[descriptor_index(GetCamera().texture_reflection_index)]
            .SampleLevel(sampler_linear_mirror, reflectionUV, 0).rgb;
    }
    else
    {
        // Environment reflection fallback - simple sky gradient
        float3 R = reflect(-V, N);
        float skyFactor = saturate(R.y * 0.5 + 0.5);
        float3 skyColor = lerp(
            float3(0.6, 0.7, 0.8),  // Horizon
            float3(0.3, 0.5, 0.9),  // Zenith
            skyFactor
        );
        reflectionColor = skyColor;
    }

    // ========================================================================
    // COMBINE REFLECTION AND REFRACTION
    // ========================================================================

    float3 finalColor = lerp(refractionColor, reflectionColor, fresnel * water.reflectionStrength);

    // ========================================================================
    // LIGHTING
    // ========================================================================

    // Get sun direction and color
    ShaderWeather weather = GetWeather();
    float3 sunDir = normalize(unpack_half3(weather.sun_direction));
    float3 sunColor = unpack_half3(weather.sun_color);

    // Diffuse lighting (subtle, water is mostly reflective)
    float NdotL = saturate(dot(N, sunDir));
    float3 diffuse = waterColor.rgb * NdotL * 0.3;

    // Specular highlight (sun reflection)
    float specular = calculateSpecular(V, N, sunDir, water.specularPower);
    specular *= water.reflectionStrength;

    finalColor += diffuse;
    finalColor += sunColor * specular * 2.0;

    // Subsurface scattering approximation (light through shallow water)
    float sss = saturate(1.0 - input.waterDepth / 2.0);
    float3 sssColor = waterColor.rgb * sunColor * NdotL * sss * 0.5;
    finalColor += sssColor;
 if (isPolarBiome)
    {
        float3 iceTint = float3(0.9, 0.95, 1.0); // Slight blue-white
        finalColor = lerp(finalColor, iceTint, iceStrength * 0.3);
    }
    // ========================================================================
    // FOAM
    // ========================================================================

    [branch]
    if (water.foamIntensity > 0.001)
    {
        float foam = calculateFoam(
            input.waterDepth,
            flowDir,
            water.foamThreshold,
            water.foamIntensity,
            input.worldPos.xz,
            water.time
        );

        // Foam is white/bright
        float3 foamColor = float3(0.9, 0.95, 1.0);
        finalColor = lerp(finalColor, foamColor, foam);
    }

    // ========================================================================
    // EDGE FOAM (where water meets terrain)
    // ========================================================================

    float edgeFoam = 1.0 - saturate(input.waterDepth / water.foamThreshold);
    edgeFoam = pow(edgeFoam, 2.0);

    // Animated edge foam
    float edgeNoise = fbm(input.worldPos.xz * 2.0 + water.time * 0.5, 3);
    edgeFoam *= smoothstep(0.3, 0.6, edgeNoise);

    float3 edgeFoamColor = float3(1.0, 1.0, 1.0);
    finalColor = lerp(finalColor, edgeFoamColor, edgeFoam * 0.7);

    // ========================================================================
    // CAUSTICS (light patterns on shallow water bottom)
    // ========================================================================

    [branch]
    if (input.waterDepth < 3.0)
    {
        float causticDepth = saturate(1.0 - input.waterDepth / 3.0);

        // Animated caustic pattern
        float2 causticUV = input.worldPos.xz * 0.5;
        float caustic1 = fbm(causticUV + water.time * 0.1, 4);
        float caustic2 = fbm(causticUV * 1.3 - water.time * 0.15, 4);
        float caustics = abs(caustic1 - caustic2);
        caustics = pow(caustics, 2.0) * 3.0;

        finalColor += sunColor * caustics * causticDepth * NdotL * 0.3;
    }

    // ========================================================================
    // ALPHA WITH SMOOTH EDGE FADING
    // ========================================================================

    // Base alpha from water color
    float alpha = waterColor.a;

    // CRITICAL: Apply smooth falloff based on water depth
    // This creates smooth "droplet" appearance at edges
    float depthAlpha = saturate(input.waterDepth / 0.3); // 0-0.3m fade range
    depthAlpha = smoothstep(0.0, 1.0, depthAlpha); // Smooth S-curve
    alpha *= depthAlpha;

    // Increase alpha with depth
    alpha = lerp(alpha, 1.0, saturate(input.waterDepth / water.maxVisibleDepth));

    // Fade out at distance
    float distanceFade = saturate(1.0 - (dist - GetCamera().z_far * 0.7) / (GetCamera().z_far * 0.3));
    alpha *= distanceFade;

    // Grid edge fade (UV-based)
    float edgeFadeX = smoothstep(0.0, 0.05, input.uv.x) * smoothstep(1.0, 0.95, input.uv.x);
    float edgeFadeZ = smoothstep(0.0, 0.05, input.uv.y) * smoothstep(1.0, 0.95, input.uv.y);
    alpha *= edgeFadeX * edgeFadeZ;

    // Minimum alpha for visibility
    alpha = max(alpha, 0.1);

    // ========================================================================
    // FOG
    // ========================================================================

    float4 result = float4(finalColor, alpha);

    // Apply fog from fogHF.hlsli
    float3 cameraPos = GetCamera().position;
    half4 fogPart = GetFog(dist, cameraPos, V);
    result.rgb = lerp(result.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(result);
}
