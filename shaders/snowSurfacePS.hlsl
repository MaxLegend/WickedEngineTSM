// ============================================================================
// SNOW SURFACE PIXEL SHADER
// Realistic snow rendering with tiled material textures (albedo, normal,
// surface map, displacement). Falls back to procedural look if textures
// are not set (index == -1).
// ============================================================================

#define TRANSPARENT
#define SNOW
#include "globals.hlsli"
#include "snowSurfaceHF.hlsli"
#include "lightingHF.hlsli"


// NOTE: no [earlydepthstencil] here. Snow now writes depth (DepthWriteMask::ALL) so it
// occludes transparent geometry drawn afterwards. Early depth-stencil would force the
// depth write BEFORE the shader runs, so the discard below could not suppress depth on
// empty (no-snow) cells -> the whole snow grid would occlude the terrain underneath.
// Late depth-stencil lets the discard run first, writing depth only on real snow.
float4 main(SnowPSInput input) : SV_TARGET
{
    // Discard fragments with no snow (also suppresses the depth write on empty cells)
    if (input.snowDepth < 0.01)
        discard;

    // ========================================================================
    // SETUP
    // ========================================================================

    float3 V        = input.GetViewDir();
    float  dist     = input.GetDistance();
    float  depthMix = saturate(input.snowDepth / max(snow.maxVisibleDepth, 0.001));

    // World-space tiling UV for material textures
    float2 tiledUV = input.worldPos.xz / max(snow.textureTiling, 0.01);

    // ========================================================================
    // BASE COLOR — albedo texture or fallback to color constants
    // ========================================================================

    float3 baseColor;

    [branch]
    if (snow.albedoTextureIndex >= 0)
    {
        float3 albedo = bindless_textures[descriptor_index(snow.albedoTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).rgb;
albedo = pow(max(albedo, 0.001), 2.2);
        // Blend albedo toward white: snow bleaches the surface details
        // Deep snow is whiter, shallow snow shows more of the texture
        float snowBleach = lerp(0.2, 0.5, depthMix);
        baseColor = lerp(albedo, float3(0.96, 0.97, 1.0), snowBleach);
    }
    else
    {
        // Procedural fallback: flat white-blue gradient
        baseColor = lerp(float3(0.85, 0.87, 0.92), snow.deepSnowColor.rgb, depthMix);
    }

    // ========================================================================
    // NORMAL MAP — tangent-space normal from texture or procedural sparkles
    // ========================================================================

    float3 N = normalize(input.normal);

    [branch]
    if (snow.normalTextureIndex >= 0)
    {
        float3 nmSample = bindless_textures[descriptor_index(snow.normalTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).rgb;

        // Decode from [0,1] to [-1,1] tangent-space normal
        float3 tsNormal = normalize(nmSample * 2.0 - 1.0);

        // Build TBN — snow surface is mostly Y-up, use world-space approach
        float3 up = float3(0.0, 1.0, 0.0);
        float3 T  = normalize(cross(up, float3(1.0, 0.0, 0.0)));
        float3 B  = cross(N, T);
        T = cross(B, N); // re-orthogonalize

        float3 worldNormal = normalize(
            T * tsNormal.x +
            B * tsNormal.y +
            N * tsNormal.z
        );
        // Blend: keep some of the geometric wave normal for large-scale shape
        N = normalize(lerp(N, worldNormal, 0.65));
    }
    else
    {
        // Procedural fallback: fbm-based sparkle normals
        float2 detailUV  = input.worldPos.xz * 20.0;
        float  detail    = fbm(detailUV, 4) * 0.5 + 0.5;
        float  eps       = 0.05;
        float  detailHx  = fbm(detailUV + float2(eps, 0), 4) * 0.5 + 0.5;
        float  detailHz  = fbm(detailUV + float2(0, eps), 4) * 0.5 + 0.5;

        float3 detailNormal = normalize(float3(
            (detail - detailHx) * 5.0,
            1.0,
            (detail - detailHz) * 5.0
        ));
        N = normalize(lerp(N, detailNormal, 0.7));
    }

    // ========================================================================
    // SURFACE MAP — roughness (r), metalness (g), ambient occlusion (b)
    // ========================================================================

    float roughness = 0.85;
    float metalness = 0.0;
    float ao        = 1.0;

    [branch]
    if (snow.surfaceMapTextureIndex >= 0)
    {
        float3 surfSample = bindless_textures[descriptor_index(snow.surfaceMapTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).rgb;
        roughness = surfSample.r;
        metalness = surfSample.g;
      //   ao = max(surfSample.b, 0.05);
    }

    // ========================================================================
    // DISPLACEMENT — subtle color darkening in valleys
    // ========================================================================

    [branch]
    if (snow.displacementTextureIndex >= 0)
    {
        float dispValue = bindless_textures[descriptor_index(snow.displacementTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).r;
        // Valleys (low disp) are slightly darker / bluer
        baseColor *= lerp(0.82, 1.0, dispValue);
        baseColor  = lerp(baseColor, baseColor * float3(0.93, 0.95, 1.0), 1.0 - dispValue);
    }

    // ========================================================================
    // LIGHTING
    // ========================================================================

    ShaderWeather weather = GetWeather();
    float3 sunDir   = normalize(unpack_half3(weather.sun_direction));
    float3 sunColor = unpack_half3(weather.sun_color);

    float NdotL = saturate(dot(N, sunDir));

    // Diffuse — reduced wrap lighting to avoid self-illumination in shadow
    // Original (NdotL * 0.7 + 0.3) gave 30% brightness even in full shadow
    float3 diffuse = baseColor * sunColor * (NdotL * 0.35) * ao;

    // Ambient from environment — reduced contribution to match waterSurfacePS approach
    // GetAmbient() already includes flat ambient (GetAmbientColor), so no extra offset needed
    float3 ambient = baseColor * GetAmbient(N) * ao * 0.4;

    // Specular — Blinn-Phong; rougher surface = softer highlight
    float3 H       = normalize(sunDir + V);
    float  NdotH   = saturate(dot(N, H));
    float  specPow = max(2.0, (1.0 - roughness) * snow.specularPower);
    float3 specular = sunColor * pow(NdotH, specPow) * (1.0 - roughness) * (1.0 - metalness) * 0.25;

    // Fresnel rim brightening — reduced to avoid polygon-edge glow
    float fresnel = pow(1.0 - saturate(dot(N, V)), snow.fresnelPower);
    specular += float3(0.9, 0.95, 1.0) * fresnel * snow.reflectionStrength * 0.06;

    float3 finalColor = diffuse + ambient + specular;

    // ========================================================================
    // ALPHA — fade in from edges (shallow snow is semi-transparent)
    // ========================================================================

    float edgeAlpha = saturate(input.snowDepth / 0.05);
    float alpha     = snow.snowColor.a * edgeAlpha;

    // ========================================================================
    // FOG
    // ========================================================================

    float4 result = float4(finalColor, alpha);
    // Fog blending
    float3 cameraPos = GetCamera().position;
    half4 fogPart = GetFog(dist, cameraPos, V);
    result.rgb = lerp(result.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(result);
}
