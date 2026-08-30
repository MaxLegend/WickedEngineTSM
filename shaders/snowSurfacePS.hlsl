// ============================================================================
// SNOW COVER PIXEL SHADER  (socrep)
// Pipeline stage: PIXEL SHADER.
//
// Shades the lifted terrain shell as snow. The whole model is uniform: `snowCoverage` is one
// number for the entire map, so there is nothing to sample to find out "how much snow is here".
// The only per-pixel reads left are the two EXCLUSION gates the design demands — open water
// (ocean plane + dynamic water simulation) must never be covered — and the material textures.
//
// OPAQUE, and it takes part in the Z-PREPASS (snowSurfacePrepassPS writes the depth). That is
// what lets screen-space AO / SSGI / SSR / contact shadows shade the snow SURFACE instead of the
// bare ground metres below it, and what makes a building sunk in a drift actually disappear.
// This pass therefore runs with DepthWriteMask::ZERO + ComparisonFunc::GREATER_EQUAL against the
// depth the prepass laid down — exactly the pattern the CDLOD terrain uses.
//
// Coverage is a BINARY world-space mask (SnowEvaluateCoverage in snowSurfaceHF.hlsli), shared
// verbatim with the prepass so the two can never disagree about a pixel. Two earlier attempts
// are worth remembering:
//   * screen-door dither — the layer covers the WHOLE screen and the hash was re-rolled every
//     frame, so "50% snow" rendered as full-screen static that TAA never resolved, and it came
//     back at 100% coverage wherever the SLOPE mask sat mid-band (shimmering distant hills);
//   * real alpha blending — smooth, but snow is not glass: a building buried in a 5 m drift
//     still showed its foundations through the "snow", and the layer took no part in AO.
// ============================================================================

#include "globals.hlsli"
#include "snowSurfaceHF.hlsli"
#include "lightingHF.hlsli"
#include "texelChecker.hlsli"   // shared texel-density checker (CB checkerTexels)

float4 main(SnowPSInput input) : SV_TARGET
{
    float3 N_geom = normalize(input.normal);
    float3 V      = input.GetViewDir();
    float  dist   = input.GetDistance();

    // ── Coverage / exclusions ──────────────────────────────────────────────────────────
    // ONE shared evaluation with snowSurfacePrepassPS (see SnowEvaluateCoverage): slope mask,
    // world-space patches, ocean and dynamic water. The two passes MUST agree pixel for pixel —
    // the prepass wrote this pixel's depth and this pass runs GREATER_EQUAL against it.
    SnowMask mask = SnowEvaluateCoverage(input.worldPos, N_geom, dist);
    if (!mask.present)
        discard;

    const float detailFade = mask.detailFade;
    const float cov        = mask.coverage;

    // ========================================================================
    // SETUP  (V / dist / detailFade were resolved at the top — the coverage mask needs them)
    // ========================================================================

    // World-space tiling UV — matches the terrain's material tiling so the two never disagree
    // about scale (SurfaceTerrain::GetMaterialWorldTiling feeds textureTiling).
    float2 tiledUV = input.worldPos.xz / max(snow.textureTiling, 0.01);

    // ========================================================================
    // BASE COLOR
    // ========================================================================

    float3 baseColor;

    [branch]
    if (snow.albedoTextureIndex >= 0)
    {
        // BC3_UNORM with a gamma-storage default SRV -> the manual pow is the linearisation.
        float3 albedo = bindless_textures[descriptor_index(snow.albedoTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).rgb;
        albedo = pow(max(albedo, 0.001), 2.2);
        // Light bleach only: a strong push to white is what used to wash the material out into
        // a flat overexposed plate. Deeper cover bleaches slightly more.
        float bleach = lerp(0.10, 0.30, saturate(cov));
        baseColor = lerp(albedo, float3(0.96, 0.97, 1.0), bleach);
    }
    else
    {
        baseColor = float3(0.90, 0.92, 0.96);
    }

    baseColor *= snow.snowTint.rgb;

    // ========================================================================
    // NORMAL
    // ========================================================================

    float3 N = N_geom;

    [branch]
    if (snow.normalTextureIndex >= 0)
    {
        float3 nmSample = bindless_textures[descriptor_index(snow.normalTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).rgb;
        float3 tsNormal = normalize(nmSample * 2.0 - 1.0);

        // TBN around the geometric normal (world-space, snow is a top-down layer).
        float3 T = normalize(cross(float3(0.0, 1.0, 0.0), float3(1.0, 0.0, 0.0)));
        float3 B = cross(N_geom, T);
        T = cross(B, N_geom);

        float3 worldNormal = normalize(T * tsNormal.x + B * tsNormal.y + N_geom * tsNormal.z);
        // Weight faded with distance: the normal map's texel footprint collapses long before its
        // mip chain can hide it on a near-horizontal surface seen edge-on, and the leftover
        // per-pixel normal jitter is a specular shimmer generator on far hills.
        N = normalize(lerp(N_geom, worldNormal, 0.65 * detailFade));
    }
    else
    {
        // Procedural fallback. The FBM is evaluated at 20 world-units per unit UV, i.e. pure
        // sub-pixel noise at range — gated by detailFade for the same reason as above.
        [branch]
        if (detailFade > 0.01)
        {
            float2 detailUV = input.worldPos.xz * 20.0;
            float  d0 = snow_fbm(detailUV, 4);
            float  dx = snow_fbm(detailUV + float2(0.05, 0), 4);
            float  dz = snow_fbm(detailUV + float2(0, 0.05), 4);
            float3 detailNormal = normalize(float3((d0 - dx) * 5.0, 1.0, (d0 - dz) * 5.0));
            N = normalize(lerp(N_geom, detailNormal, 0.5 * detailFade));
        }
    }

    // ========================================================================
    // SURFACE MAP — R = roughness, G = metalness
    // ========================================================================

    float roughness = 0.85;
    float metalness = 0.0;   // snow is a dielectric — never taken from the map
    float ao        = 1.0;

    [branch]
    if (snow.surfaceMapTextureIndex >= 0)
    {
        // CHANNEL LAYOUT: the biome surface DDS follows the terrain's VT bake convention,
        //   R = ambient occlusion, G = roughness, B = metalness
        // (see terrainCDLOD_PS: `surf.roughness = surfaceSamp.g`, `surf.occlusion = surfaceSamp.r`).
        // This shader used to read `roughness = .r` and `metalness = .g`, i.e. it fed AO into
        // roughness and roughness into metalness. Consequences: bright (unoccluded) snow read as
        // fully ROUGH while creases read as a mirror — exactly backwards — and a ~0.9 "metalness"
        // killed the specular through the (1 - metalness) factor, so the sun glint was missing
        // and the baked AO of the material was never applied at all.
        float3 surfSample = bindless_textures[descriptor_index(snow.surfaceMapTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).rgb;
        ao        = max(surfSample.r, 0.05);
        roughness = clamp(surfSample.g, 0.05, 1.0);
    }

    // Screen-space AO. Since the shell now takes part in the Z-prepass, this value is the AO of
    // the SNOW SURFACE itself, not of the ground metres below it — so a wall meeting a drift gets
    // a real contact darkening instead of the AO of a buried foundation. Stacked on top of the
    // material's baked AO (surfSample.r) exactly as the terrain stacks its two occlusion terms.
    [branch]
    if (GetCamera().texture_ao_index >= 0)
    {
        float2 aoUV = input.pos.xy * GetCamera().internal_resolution_rcp;
        ao *= bindless_textures_half4[descriptor_index(GetCamera().texture_ao_index)]
            .SampleLevel(sampler_linear_clamp, aoUV, 0).r;
    }

    // ========================================================================
    // DISPLACEMENT — subtle darkening in the drift valleys
    // ========================================================================

    [branch]
    if (snow.displacementTextureIndex >= 0)
    {
        float dispValue = bindless_textures[descriptor_index(snow.displacementTextureIndex)]
            .Sample(sampler_linear_wrap, tiledUV).r;
        baseColor *= lerp(0.82, 1.0, dispValue);
        baseColor  = lerp(baseColor, baseColor * float3(0.93, 0.95, 1.0), 1.0 - dispValue);
    }

    // ========================================================================
    // TEXEL-DENSITY CHECKER (CB checkerTexels, 0 = off)
    // Replaces the snow albedo with a checker whose cell is a fixed number of TEXELS of the
    // snow material, so its on-screen size IS the texel density and it can be compared directly
    // against the terrain (CB terrainCheckerTexels), the roads (ROAD_DEBUG_CHECKER_BASE) and the
    // meshes (CPU-swapped BASECOLORMAP). The snow has exactly ONE texel grid — the material DDS
    // sampled at `albedoTexelDim` texels per `textureTiling` metres — so unlike the terrain there
    // is no near/far crossfade to reproduce here.
    // Normal and surface are neutralised to the same values the other halves use, so nothing but
    // the geometry modulates the pattern and all four surfaces shade identically.
    // ========================================================================
    [branch]
    if (snow.checkerTexels > 0.0)
    {
        float cellTexels = max(snow.checkerTexels, 1.0);
        baseColor = CheckerAlbedo(tiledUV * (max(snow.albedoTexelDim, 1.0) / cellTexels));
        N         = N_geom;   // geometric normal: no normal-map shading over the cells
        roughness = 0.9;
        metalness = 0.0;
        ao        = 1.0;
    }

    // ========================================================================
    // LIGHTING
    // ========================================================================

    ShaderWeather weather = GetWeather();
    float3 sunDir   = normalize(unpack_half3(weather.sun_direction));
    float3 sunColor = unpack_half3(weather.sun_color);

    float NdotL = saturate(dot(N, sunDir));

    // Directional cascade shadow, sampled manually (this is a forward pass outside the engine's
    // lighting path). Without it buildings and trees cast no shadow onto the snow at all.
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

    float3 diffuse = baseColor * sunColor * (NdotL * 0.35) * ao * snowShadow;
    float3 ambient = baseColor * GetAmbient(N) * ao * 0.4;

    // Specular and the fresnel sparkle are the two terms that AMPLIFY any leftover normal
    // jitter, so they follow the same distance leash as the normal detail that feeds them.
    // Far snow is a diffuse white field — which is also what it looks like in reality.
    float3 H       = normalize(sunDir + V);
    float  NdotH   = saturate(dot(N, H));
    float  specPow = max(2.0, (1.0 - roughness) * snow.specularPower);
    float3 specular = sunColor * pow(NdotH, specPow) * (1.0 - roughness) * (1.0 - metalness)
                    * 0.15 * snowShadow * detailFade;

    float fresnel = pow(1.0 - saturate(dot(N, V)), 5.0);
    specular += float3(0.9, 0.95, 1.0) * fresnel * snow.sparkleStrength * 0.04 * detailFade;

    float3 finalColor = diffuse + ambient + specular;

    // Luminance clamp (hue-preserving): lit white snow sums past 1.0 very easily and blows out
    // into a flat glare that hides all material detail.
    float snowLum = dot(finalColor, float3(0.299, 0.587, 0.114));
    float maxLum  = max(snow.maxBrightness, 0.05);
    if (snowLum > maxLum)
        finalColor *= maxLum / max(snowLum, 1e-4);

    // ========================================================================
    // FOG
    // ========================================================================

    // OPAQUE. Snow hides what is under it, so there is no alpha to emit: coverage is a binary
    // world-space mask resolved by the discard at the top, and the layer already wrote its depth
    // in the Z-prepass. (Both a screen-door dither and real alpha blending were tried here; the
    // dither boiled across the whole screen, and blending made the snow see-through — a building
    // sunk in a 5 m drift still showed its foundations.)
    float4 result = float4(finalColor, 1.0);
    half4 fogPart = GetFog(dist, GetCamera().position, -V);
    result.rgb = lerp(result.rgb, fogPart.rgb, fogPart.a);

    return saturateMediump(result);
}
