// ============================================================================
// SNOW COVER PIXEL SHADER  (socrep)
// Pipeline stage: PIXEL SHADER (main colour pass, drawn from snowRenderCallback after the opaque
// pass; stencil EQUAL on the snow bit + depth test GREATER_EQUAL, no depth/stencil write).
//
// STENCIL-GATED, EARLY DEPTH/STENCIL (socrep 2026-10-19). This pass used to re-run the whole
// coverage decision and re-export the marched depth (SV_DepthLessEqual). With a depth export the
// GPU ran this shader on ~every non-sky pixel — behind buildings, over bare patches, over the sea
// bed — and discarded ~76 % of them (RenderDoc counters, perf_showcase: 1 830 484 invocations,
// 441 064 survivors). Now the Z-prepass marks the pixels it accepted with the snow stencil bit
// (SnowStencil.h), this PSO tests that bit, the shader exports no depth and is
// [earlydepthstencil], so rejected pixels never start it. The depth test compares the shell's
// own rasterised depth (a hair nearer through the PSO's depth bias) with what the prepass wrote:
// equal on untouched snow, nearer than the marched hit inside a road trough — both pass. Depth
// writers drawn AFTER the prepass (citizens, impostor billboards) clear the bit instead, because
// in a trough the shell is nearer than they are.
//
// Shades the lifted terrain shell as snow. Three things changed on 2026-10-07:
//
// 1. TEXTURING IS MULTI-SCALE. The material used to be sampled ONCE at the terrain's 32 m repeat
//    with an isotropic trilinear sampler: close up every feature of the photo was 8-16x its real
//    size ("stretched"), and at the grazing angles of a city camera the trilinear footprint
//    collapsed to a high mip ("blurred"). Now: a NEAR scale (detailTiling, a few metres per
//    repeat) crossfades into the MACRO scale (= the terrain repeat) by texel density exactly
//    like the terrain's own detail layer, a second near sample at a non-integer frequency
//    dissolves the repeat, and every tap is ANISOTROPIC (sampler_aniso_wrap + SampleGrad).
//
// 2. LIGHTING IS THE ENGINE'S. The old hand-rolled model (sun x0.35 + ambient x0.4, then a hard
//    hue-preserving luminance CLAMP at 0.75) normalised every sunlit pixel to the same luminance,
//    i.e. it erased the texture's brightness variation altogether — the other half of "blurred".
//    The snow now goes through the same Surface / TiledLighting / ApplyLighting path as the
//    terrain: sun with cascades/VSM, point and spot lights (street lamps at night), probes, GI,
//    SSR, SSGI, screen AO, contact shadows, and the terrain's BAKED MACRO SKY OCCLUSION
//    (terrainSkyOcc*, CB b7) with the same two weights the terrain uses. maxBrightness is now a
//    soft, monotonic shoulder (0 = off) instead of a clamp.
//
// 3. ROAD TROUGHS. SnowResolveSurface (snowSurfaceHF.hlsli) marches the view ray into the trough
//    a road leaves in the snow; walls and refilled floors are shaded here, cleared floors are
//    discarded (the road ribbon underneath shows). The depth is written by the prepass only
//    (same function); this pass re-resolves the hit just to shade it.
// ============================================================================

// Contact shadows (screen-space shadow mask): the snow is a receiver, like the terrain — it is in
// the Z-prepass, so the mask was computed against its surface.
#define SHADOW_MASK_ENABLED
#include "globals.hlsli"
#include "shadingHF.hlsli"      // TiledLighting, GetFlatTileIndex, ApplyLighting, ApplyFog
#include "snowSurfaceHF.hlsli"
#include "texelChecker.hlsli"   // shared texel-density checker (CB checkerTexels)

// One material tap with explicit gradients through the ANISOTROPIC wrap sampler.
float4 SnowTap(int index, float2 uv, float2 dx, float2 dy)
{
    return bindless_textures[descriptor_index(index)].SampleGrad(sampler_aniso_wrap, uv, dx, dy);
}

[earlydepthstencil]
float4 main(SnowPSInput input) : SV_TARGET
{
    ShaderCamera camera = GetCamera();
    const float3 N0     = normalize(input.normal);

    // ── Where the ray really meets the snow (shared with the prepass) ──────────────────
    // The stencil bit says the prepass accepted this pixel; the resolve is repeated only for the
    // shading point. Both passes read the same CB (uploaded before the prepass, GameState
    // cdlodTerrainPrepareCallback) and the same VS output, so a disagreement can only be a
    // rounding difference between the two compiled shaders at a patch/trough edge — the same
    // edge pixel as before the stencil gate; discard avoids shading a wrong point. Discard is
    // legal here: early depth/stencil already ran and this PSO writes neither.
    const SnowSurfaceHit hit = SnowResolveSurface(input.worldPos, N0, camera.position);
    if (!hit.present)
        discard;

    const float3 P    = hit.P;
    const float3 V    = normalize(camera.position - P);
    const float  dist = length(camera.position - P);
    const float  cov  = hit.mask.coverage;

    // ========================================================================
    // MULTI-SCALE TEXTURE COORDINATES
    // Derivatives come from the SHELL point (continuous across the trough rim); the hit may sit
    // a few metres away along the ray, so the coordinates themselves are shifted onto it.
    // ========================================================================
    const float  macroRep  = max(snow.textureTiling, 0.01);
    const float  detailRep = max(snow.detailTiling, 0.01);
    const float2 shellXZ   = input.worldPos.xz;
    const float2 xzDx      = ddx(shellXZ);
    const float2 xzDy      = ddy(shellXZ);

    const float2 macroUV  = P.xz / macroRep;
    const float2 macroDx  = xzDx / macroRep, macroDy = xzDy / macroRep;
    const float2 detailUV = P.xz / detailRep;
    const float2 detailDx = xzDx / detailRep, detailDy = xzDy / detailRep;

    // Texel-density weight of the near scale: log2(texels per pixel) of the DETAIL repeat, the
    // same metric the terrain's detail layer fades on. Isotropic MAX of the two axes on purpose:
    // the near scale must vanish once ANY axis minifies it past the band (grazing angles), the
    // anisotropic sampler takes care of what is left.
    const float texDim    = max(snow.albedoTexelDim, 1.0);
    const float detFoot   = max(length(detailDx), length(detailDy)) * texDim;
    const float detailLod = log2(max(detFoot, 1e-6));
    float detailW = 1.0 - smoothstep(snow.detailFadeStart, max(snow.detailFadeEnd, snow.detailFadeStart + 0.01), detailLod);
    [branch]
    if (snow.detailFarDist > 0.0)
        detailW *= 1.0 - smoothstep(0.6 * snow.detailFarDist, snow.detailFarDist, dist);

    // Anti-tiling: a second near sample at a non-integer frequency, mixed by a ~50 m world mask.
    const float  kFreq2   = 0.4137;
    const float2 detail2UV = detailUV * kFreq2 + float2(0.37, 0.71);
    const float  tileMix  = saturate(snow.antiTileStrength) *
                            saturate(snow_fbm(P.xz * 0.02, 2) * 1.6 - 0.3);

    // ========================================================================
    // BASE COLOR
    // ========================================================================
    float3 baseColor;
    [branch]
    if (snow.albedoTextureIndex >= 0)
    {
        // BC3_UNORM with a gamma-storage default SRV -> the manual pow is the linearisation.
        float3 macroA = SnowTap(snow.albedoTextureIndex, macroUV, macroDx, macroDy).rgb;
        float3 albedo = macroA;
        [branch]
        if (detailW > 0.001)
        {
            float3 detA = SnowTap(snow.albedoTextureIndex, detailUV, detailDx, detailDy).rgb;
            [branch]
            if (tileMix > 0.001)
                detA = lerp(detA, SnowTap(snow.albedoTextureIndex, detail2UV, detailDx * kFreq2, detailDy * kFreq2).rgb, tileMix);
            albedo = lerp(macroA, detA, detailW);
        }
        albedo = pow(max(albedo, 0.001), 2.2);
        // Light bleach only (a strong push to white flattens the material); deeper cover a bit more.
        const float bleach = lerp(0.08, 0.22, saturate(cov));
        baseColor = lerp(albedo, float3(0.96, 0.97, 1.0), bleach);
    }
    else
    {
        baseColor = float3(0.90, 0.92, 0.96);
    }
    baseColor *= snow.snowTint.rgb * max(snow.albedoScale, 0.0);

    // ========================================================================
    // NORMAL — world-axis tangent frame (T ≈ +X, B ≈ -Z, the terrain's convention), built on the
    // resolved GEOMETRIC normal (the shell, or a trough wall), detail whiteout-blended over macro.
    // ========================================================================
    const float3 Ng = hit.N;
    float3 N = Ng;
    [branch]
    if (snow.normalTextureIndex >= 0)
    {
        float3 nM = SnowTap(snow.normalTextureIndex, macroUV, macroDx, macroDy).rgb * 2.0 - 1.0;
        float3 nT = nM;
        [branch]
        if (detailW > 0.001)
        {
            float3 nD = SnowTap(snow.normalTextureIndex, detailUV, detailDx, detailDy).rgb * 2.0 - 1.0;
            nT = float3(nM.xy * (1.0 - 0.5 * detailW) + nD.xy * detailW, max(nM.z * nD.z, 0.05));
        }
        nT.xy *= max(snow.normalStrength, 0.0);
        nT = normalize(nT);
        const float3 refAxis = (abs(Ng.x) < 0.99) ? float3(1.0, 0.0, 0.0) : float3(0.0, 0.0, 1.0);
        const float3 T = normalize(refAxis - Ng * dot(Ng, refAxis));
        const float3 B = normalize(cross(Ng, T));
        N = normalize(T * nT.x + B * nT.y + Ng * nT.z);
    }

    // ========================================================================
    // SURFACE MAP — VT-bake channel layout: R = AO, G = roughness, B = metalness (ignored: snow
    // is a dielectric). Macro and detail blended like the albedo.
    // ========================================================================
    float roughness = 0.85;
    float matAO     = 1.0;
    [branch]
    if (snow.surfaceMapTextureIndex >= 0)
    {
        float2 s = SnowTap(snow.surfaceMapTextureIndex, macroUV, macroDx, macroDy).rg;
        [branch]
        if (detailW > 0.001)
            s = lerp(s, SnowTap(snow.surfaceMapTextureIndex, detailUV, detailDx, detailDy).rg, detailW);
        matAO     = max(s.r, 0.05);
        roughness = clamp(s.g, 0.05, 1.0);
    }

    // DISPLACEMENT — subtle darkening of the drift valleys, near scale only (it is grain).
    [branch]
    if (snow.displacementTextureIndex >= 0 && detailW > 0.001)
    {
        const float dispValue = SnowTap(snow.displacementTextureIndex, detailUV, detailDx, detailDy).r;
        baseColor *= lerp(1.0, lerp(0.86, 1.0, dispValue), detailW);
    }

    // A trough wall reads a touch greyer than the open field: it is in its own shadow from the
    // sky and its crust is compacted by the blade.
    baseColor *= lerp(1.0, 0.88, saturate(hit.trough * 2.0) * step(0.001, hit.t));

    // ========================================================================
    // MACRO SKY OCCLUSION — the terrain's baked map (CB b7), same two weights as terrainCDLOD_PS.
    // ========================================================================
    float skyOcc = 1.0;
    [branch]
    if (terrainSkyOccIndex >= 0)
    {
        const float2 tuv = saturate((P.xz - terrainWorldMin) / float2(terrainWorldSizeX, terrainWorldSizeZ));
        const float rawOcc = bindless_textures[descriptor_index(terrainSkyOccIndex)]
            .SampleLevel(sampler_linear_clamp, tuv, 0).r;
        skyOcc = pow(saturate(rawOcc), max(terrainSkyOccPower, 0.01));
    }

    // ========================================================================
    // TEXEL-DENSITY CHECKER — two grids crossfaded by the SAME detailW the albedo uses, so the
    // on-screen cell size is what is actually sampled at every distance.
    // ========================================================================
    [branch]
    if (snow.checkerTexels > 0.0)
    {
        const float cellTexels = max(snow.checkerTexels, 1.0);
        const float chkMacro = CheckerFiltered(macroUV  * (texDim / cellTexels));
        const float chkDet   = CheckerFiltered(detailUV * (texDim / cellTexels));
        baseColor = CheckerAlbedo2(lerp(chkMacro, chkDet, detailW));
        N         = Ng;
        roughness = 0.9;
        matAO     = 1.0;
    }

    // ========================================================================
    // LIGHTING — the engine's forward path, exactly as the terrain does it.
    // ========================================================================
    Surface surf;
    surf.init();
    surf.P          = P;
    surf.N          = N;
    surf.V          = V;
    surf.albedo     = (half3)baseColor;
    surf.f0         = (half3)0.035;               // ice/snow dielectric
    surf.roughness  = (half)roughness;
    surf.occlusion  = (half)(matAO * lerp(1.0, skyOcc, saturate(terrainSkyOccDirect)));
    surf.facenormal = (half3)Ng;
    surf.pixel      = uint2(input.pos.xy);
    surf.screenUV   = input.pos.xy * camera.internal_resolution_rcp;

    // Geometric specular AA (Kaplanyan/Tokuyoshi): normal variance → roughness, no shimmer.
    {
        const float3 dNdx = ddx_fine(N);
        const float3 dNdy = ddy_fine(N);
        const float  variance = dot(dNdx, dNdx) + dot(dNdy, dNdy);
        const float  rough2   = roughness * roughness;
        surf.roughness = (half)sqrt(saturate(rough2 + min(0.5 * variance, 0.18)));
    }
    surf.update();

    // Screen-space AO: the snow takes part in the Z-prepass, so this is the AO of the snow
    // SURFACE (a wall meeting a drift, the inside of a road trough), not of the ground below.
    [branch]
    if (camera.texture_ao_index >= 0)
    {
        surf.occlusion *= bindless_textures_half4[descriptor_index(camera.texture_ao_index)]
            .SampleLevel(sampler_linear_clamp, surf.screenUV, 0).r;
    }

    const half3 skyAmbient = GetAmbient(surf.N) * (half)lerp(1.0, skyOcc, saturate(terrainSkyOccAmbient));
    Lighting lighting;
    lighting.create(0, 0, skyAmbient, 0);
    TiledLighting(surf, lighting, GetFlatTileIndex(surf.pixel));
    // Sky floor (same reason as the terrain): GI may add bounce, never darken below the sky fill.
    // Not under Probe GI (RSIV v2) — see terrainCDLOD_PS.
    if (!UsesExclusiveGI())
        lighting.indirect.diffuse = max(lighting.indirect.diffuse, skyAmbient);

    [branch]
    if (camera.texture_ssr_index >= 0)
    {
        const half4 ssr = bindless_textures_half4[descriptor_index(camera.texture_ssr_index)]
            .SampleLevel(sampler_linear_clamp, surf.screenUV, 0);
        lighting.indirect.specular = lerp(lighting.indirect.specular, ssr.rgb * surf.F, ssr.a);
    }
    [branch]
    if (camera.texture_ssgi_index >= 0)
    {
        surf.ssgi = bindless_textures_half4[descriptor_index(camera.texture_ssgi_index)]
            .SampleLevel(sampler_linear_clamp, surf.screenUV, 0).rgb;
    }

    half4 color = half4(surf.albedo, 1.0h);
    ApplyLighting(surf, lighting, color);

    // ── Glitter: sparse world-space crystals catching the sun, near field only ─────────────
    [branch]
    if (snow.sparkleStrength > 0.0 && hit.mask.detailFade > 0.01 && snow.checkerTexels <= 0.0)
    {
        const float3 sunDir = normalize((float3)GetSunDirection());
        const float  cell   = snow_hash(floor(P.xz * 18.0) + floor(P.y * 4.0));
        const float3 H      = normalize(sunDir + V);
        const float  glint  = step(0.985, cell) * pow(saturate(dot(N, H)), max(snow.specularPower, 4.0));
        const float  rim    = pow(1.0 - saturate(dot(N, V)), 5.0) * 0.04;
        const float  sunLit = (float)lighting.shadow_directional.x;
        color.rgb += (half3)((float3)GetSunColor() * glint * sunLit * 2.0 + float3(0.9, 0.95, 1.0) * rim)
                   * (half)(snow.sparkleStrength * hit.mask.detailFade * detailW);
    }

    // Soft highlight shoulder (monotonic: compresses, never flattens the material's variation).
    [branch]
    if (snow.maxBrightness > 0.0)
    {
        const float lum  = dot((float3)color.rgb, float3(0.2126, 0.7152, 0.0722));
        const float knee = snow.maxBrightness;
        [branch]
        if (lum > knee)
        {
            const float over   = lum - knee;
            const float lumOut = knee + over / (1.0 + over / knee);
            color.rgb *= (half)(lumOut / max(lum, 1e-4));
        }
    }

    // Debug: trough depth as a red tint (DEBUG → SNOW "Show trough").
    [branch]
    if (snow.clearDebug > 0.5)
        color.rgb = (half3)lerp((float3)color.rgb, float3(1.0, 0.15, 0.1), saturate(hit.trough));

    ApplyFog(dist, V, color);
    return float4(color);
}
