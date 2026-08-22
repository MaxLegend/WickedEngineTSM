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
    // Early-out for FULLY-dry triangles only: dry verts carry -1, so an all-dry triangle stays
    // ~-1 everywhere. Keep the threshold near -1 (-0.95) so a mixed boundary triangle is barely
    // touched — the smooth border is defined entirely by the per-pixel ppDepth coverage below,
    // and this coarse per-vertex cut must not clip that fade. (Note: dry verts carry -1 while the
    // depth texture stores 0, so these two fields are NOT the same iso-line.)
    if (input.snowDepth < -0.95)
        discard;

    // Per-pixel snow depth from the flow texture (hardware bilinear) so the discard boundary
    // follows a smooth iso-contour instead of the faceted per-vertex grid edge. This is the
    // snow analogue of waterSurfacePS sampling texture_waterFlow per pixel.
    float ppDepth = input.snowDepth;
    [branch]
    if (snow.snowFlowTextureIndex >= 0)
    {
        ppDepth = bindless_textures_float2[descriptor_index(snow.snowFlowTextureIndex)]
            .Sample(sampler_linear_clamp, input.uv).x;
    }

    if (ppDepth < 0.004)
        discard; // absolute floor: genuinely empty cell -> no depth write

    // ── Underwater cull (per-pixel z-test vs ocean) ──
    // Snow grid cells that fall partly under the ocean on slopes must not poke through the
    // (shallow/transparent) sea surface. Discard fragments whose snow surface is below the sea
    // level so the ocean covers them per-pixel; discarded pixels write no depth, so the ocean
    // (and the seabed under it) shows instead of snow. Tiny bias keeps a clean shoreline rim.
    if (snow.oceanActive > 0.5 && input.worldPos.y < snow.oceanLevelY - 0.02)
        discard;

    // ── Soft edge: dissolve snow over a world-space band near the boundary ──
    // The depth field is per-cell, so a fixed threshold makes a whole cell pop in/out at once.
    // Snow is opaque (blend off), so the gradual fade is screen-door coverage: the discarded-
    // pixel fraction rises as coverage falls, and TAA (camera sub-pixel jitter remaps the static
    // hash each frame) averages it into a clean gradient.
    //
    // The fade width is set in WORLD METERS via the depth GRADIENT, which has two key effects:
    //   * the flat interior of a drift has ~0 depth gradient -> fadeDepth ~0 -> coverage = 1, so
    //     uniformly-shallow snow stays fully SOLID (no patchiness) — only real edges, where the
    //     depth actually changes, fade out;
    //   * the band is tied to cell size, so on a huge map (high xzScale, stretched snow grid) the
    //     fade widens together with the cells instead of collapsing to a hard cell-aligned line.
    // A little world-space noise on the width keeps the boundary from running straight along the grid.
    float edgeNoise  = fbm(input.worldPos.xz * 0.12, 3) * 0.5 + 0.5;                 // 0..1
    float dDepth     = fwidth(ppDepth);                                              // depth / pixel
    float dWorld     = max(fwidth(input.worldPos.x) + fwidth(input.worldPos.z), 1e-3); // ~meters / pixel
    float fadeMeters = snow.cellSize * 0.5 * lerp(0.7, 1.4, edgeNoise);             // band width (world m)
    float fadeDepth  = (dDepth / dWorld) * fadeMeters;                              // -> depth units
    float coverage   = (fadeDepth > 1e-5) ? saturate(ppDepth / fadeDepth) : 1.0;    // 1 solid -> 0 gone
    float snowDither = hash(floor(input.pos.xy));
    if (snowDither >= coverage)
        discard;

    // ========================================================================
    // SETUP
    // ========================================================================

    float3 V        = input.GetViewDir();
    float  dist     = input.GetDistance();
    float  depthMix = saturate(ppDepth / max(snow.maxVisibleDepth, 0.001));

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
        // Keep the biome texture the dominant look: only a light snow tint, more for deep
        // snow. A strong bleach here is what washed the material out to a flat overexposed white.
        float snowBleach = lerp(0.08, 0.30, depthMix);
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

    // Screen-space AO — snow reads the same rtAO buffer as terrain/roads (bound on the camera CB
    // for the whole frame). Snow is drawn after the AO passes and carries no primitiveID, so the
    // sampled value is the AO of the opaque ground beneath it — a good proxy for snow-on-ground
    // occlusion. Folded into `ao`, which scales both the diffuse and ambient terms below, at full
    // strength to match the terrain (no floor). With AO=RTAO the buffer stays 1 here → a no-op.
    [branch]
    if (GetCamera().texture_ao_index >= 0)
    {
        float2 aoUV = input.pos.xy * GetCamera().internal_resolution_rcp;
        float screenAO = bindless_textures_half4[descriptor_index(GetCamera().texture_ao_index)]
            .SampleLevel(sampler_linear_clamp, aoUV, 0).r;
        ao *= screenAO;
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

    // ── Cascade shadow (so buildings/trees cast real shadows onto snow) ──
    // Snow does its own forward lighting and previously never sampled the shadow map, so it was
    // ALWAYS fully lit — cast shadows simply did not appear on snow. Sample the directional cascade
    // manually, exactly like waterSurfacePS. shadowTerm modulates only the SUN (direct) terms;
    // ambient + fresnel rim stay unshadowed so shadowed snow is skylit, not black.
    float snowShadow = 1.0;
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
                snowShadow = (float)shadow_2D(light, spos.z, suv.xy, cascade, uint2(input.pos.xy)).x;
                break;
            }
        }
        break;
    }

    // Diffuse — reduced wrap lighting to avoid self-illumination in shadow
    // Original (NdotL * 0.7 + 0.3) gave 30% brightness even in full shadow
    float3 diffuse = baseColor * sunColor * (NdotL * 0.35) * ao * snowShadow;

    // Ambient from environment — reduced contribution to match waterSurfacePS approach
    // GetAmbient() already includes flat ambient (GetAmbientColor), so no extra offset needed
    float3 ambient = baseColor * GetAmbient(N) * ao * 0.4;

    // Specular — Blinn-Phong; rougher surface = softer highlight
    float3 H       = normalize(sunDir + V);
    float  NdotH   = saturate(dot(N, H));
    float  specPow = max(2.0, (1.0 - roughness) * snow.specularPower);
    float3 specular = sunColor * pow(NdotH, specPow) * (1.0 - roughness) * (1.0 - metalness) * 0.15 * snowShadow;

    // Fresnel rim brightening — reduced to avoid polygon-edge glow / overexposure
    float fresnel = pow(1.0 - saturate(dot(N, V)), snow.fresnelPower);
    specular += float3(0.9, 0.95, 1.0) * fresnel * snow.reflectionStrength * 0.04;

    float3 finalColor = diffuse + ambient + specular;

    // ── Brightness clamp ──
    // Lit snow (white-bleached albedo + sun + ambient + fresnel) easily sums past 1.0 and
    // blows out to a flat blinding white. Cap the LUMINANCE (hue-preserving: scale the whole
    // color) so the texture/material detail stays readable instead of washing out.
    float snowLum = dot(finalColor, float3(0.299, 0.587, 0.114));
    float maxLum  = max(snow.maxBrightness, 0.05);
    if (snowLum > maxLum)
        finalColor *= maxLum / max(snowLum, 1e-4);

    // ========================================================================
    // ALPHA — snow is opaque (blend disabled). The smooth edge comes from the per-pixel
    // discard above, not from alpha, so just emit a fully opaque pixel.
    // ========================================================================

    float alpha = 1.0;

    // ========================================================================
    // FOG
    // ========================================================================

    float4 result = float4(finalColor, alpha);
    // Fog blending
    float3 cameraPos = GetCamera().position;
    // -V: GetFog takes the RAY direction (camera -> point); V here is point -> camera.
    half4 fogPart = GetFog(dist, cameraPos, -V);
    result.rgb = lerp(result.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(result);
}
