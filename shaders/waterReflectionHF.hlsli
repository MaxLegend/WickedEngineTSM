#ifndef WI_WATER_REFLECTION_HF
#define WI_WATER_REFLECTION_HF

#include "globals.hlsli"

// ============================================================================
// SCREEN-SPACE REFLECTIONS FOR WATER SURFACES
// Pipeline stage: Pixel Shader (oceanCDLOD_PS.hlsl / waterSurfacePS.hlsl).
//
// Why a dedicated march instead of the engine's SSR pass:
//   The engine resolves SSR from the OPAQUE G-buffer and exposes it as
//   camera.texture_ssr_index, which terrainCDLOD_PS/objectPS read. Water is not in that
//   G-buffer at all — both the CDLOD ocean and the dynamic water grid are drawn later, by
//   custom PSOs, from render callbacks in the transparent phase. There is therefore no
//   engine-side reflection for water, and planar reflections never render either
//   (visibility_main.IsRequestedPlanarReflections() only fires for weather.IsOceanEnabled()
//   or an object with IsRequestPlanarReflection(); this project uses neither). Marching in
//   the water PS itself is the only place the reflected ray exists.
//
// Inputs (both already resolved every frame by RenderPath3D):
//   camera.texture_lineardepth_index — z/z_far of the opaque scene, INCLUDING the custom
//                                      terrain (TerrainDepth_Patch writes it into every mip).
//                                      This is the intersection target.
//   camera.texture_refraction_index  — rtSceneCopy: a quarter-resolution colour copy of the
//                                      opaque scene (sky included) taken immediately before
//                                      the water draw. This is the colour source. Quarter res
//                                      is a feature here, not a compromise: a water reflection
//                                      wants to be soft.
//
// The march deliberately does NOT try to hit sky pixels (sceneZ >= z_far is treated as a
// miss): the caller's procedural sky lookup along the true reflected direction is strictly
// better than a screen-space sample of the sky, and it keeps working past the screen border.
// ============================================================================

// ============================================================================
// PLANAR REFLECTION
// Pipeline stage: Pixel Shader.
//
// The real thing, and the reason SSR alone is not enough: SSR can only ever reflect pixels that
// are ALREADY on screen, so a mountain standing behind the camera-facing shore reflects as a
// smear of whatever fragments happened to be visible, and anything above the top of the frame
// reflects as nothing at all. The planar pass re-renders the scene from the camera mirrored
// through the water plane into rtReflection, so the reflection contains the whole silhouette
// regardless of what the main view can see.
//
// Requires the engine-side planar reflection pass to actually run — in this project that only
// happens because RenderPath3D::customPlanarReflectionEnabled forces
// visibility_main.planar_reflection_visible (the engine itself raises it only for its own ocean
// or for objects flagged IsRequestPlanarReflection, and this project uses neither).
//
// planeTolerance: the projection is exact only for points ON the reflection plane. The static
// ocean sits exactly on it; the dynamic water grid does not (its surface Y follows the
// simulation), so its reflection is faded out as the surface leaves the plane rather than
// showing geometrically wrong content.
//
// lod: mip level of rtReflection_resolved to read — the per-pixel RESOLUTION LOD of the planar
// reflection. rtReflection_resolved now carries a mip chain (RenderPath3D::setReflectionsEnabled
// + GenerateMipChain after the planar colour pass) exactly so this parameter exists. Two reasons
// it is not a fixed 0:
//   - correctness: a distant water pixel covers many square metres of the mirrored scene, so its
//     reflection is an AVERAGE over that patch, not a point sample. Reading mip 0 there is the
//     same undersampling that makes a texture shimmer without mipmaps, and it crawls with the
//     camera because the mirrored render is re-rasterised every frame;
//   - cost: the callers ramp this to the top of the chain at their fade distance. Since
//     2026-09-12 that top mip — the FAR CASCADE — is then KEPT at full weight to the horizon
//     instead of being dropped: one coarse read per far pixel is the price of the sea still
//     looking reflective at range, and a mip-4 read is the cheapest sample in the chain.
// ============================================================================
float4 WaterPlanarReflection(float3 worldPos, float3 N, float distortion, float planeTolerance, float lod)
{
    ShaderCamera cam = GetCamera();
    [branch]
    if (cam.texture_reflection_index < 0)
        return float4(0.0, 0.0, 0.0, 0.0);

    const float4 rp = mul(cam.reflection_view_projection, float4(worldPos, 1.0));
    [branch]
    if (rp.w <= 1e-5)
        return float4(0.0, 0.0, 0.0, 0.0);

    // Wave-driven UV distortion — what turns a mirror into water. Kept in reflection-UV units so
    // it does not change with resolution.
    float2 uv = clipspace_to_uv(rp.xy / rp.w) + N.xz * distortion;

    const half3 c = bindless_textures_half4[descriptor_index(cam.texture_reflection_index)]
                        .SampleLevel(sampler_linear_mirror, uv, lod).rgb;

    // Fade at the frame border (the mirrored camera has the same frustum limits as the main one)
    // and as the shading point leaves the reflection plane.
    const float2 edge = smoothstep(0.0, 0.04, uv) * smoothstep(0.0, 0.04, 1.0 - uv);
    float conf = edge.x * edge.y;
    [branch]
    if (planeTolerance > 0.0)
    {
        const float offPlane = abs(dot(float4(worldPos, 1.0), cam.reflection_plane));
        conf *= 1.0 - smoothstep(planeTolerance * 0.5, planeTolerance, offPlane);
    }
    return float4((float3)c, saturate(conf));
}

static const float WATER_SSR_START_STEP  = 2.0;  // world metres of the first march step
static const float WATER_SSR_STEP_GROWTH = 1.25; // geometric growth per step
static const uint  WATER_SSR_REFINE      = 4u;   // binary-search iterations after a coarse hit
static const float WATER_SSR_EDGE_FADE   = 0.10; // screen-border fade width, UV units

struct WaterSSRResult
{
    float3 color;
    float  confidence; // 0 = no usable hit — caller must fall back to the sky
};

// Project a world position to screen UV + view-space depth (metres).
// Returns false when the point is behind the camera plane.
bool WaterSSR_Project(float3 P, out float2 uv, out float viewZ)
{
    uv    = float2(0.0, 0.0);
    viewZ = 0.0;

    const float4 clip = mul(GetCamera().view_projection, float4(P, 1.0));
    [branch]
    if (clip.w <= 1e-5)
        return false;

    uv    = (clip.xy / clip.w) * float2(0.5, -0.5) + 0.5;
    viewZ = mul(GetCamera().view, float4(P, 1.0)).z;
    return true;
}

// worldPos    : shading point on the water surface
// R           : reflected direction, world space, normalized
// pixelPos    : SV_POSITION.xy — used only to jitter the march start
// maxDistance : world metres to march before giving up
// thickness   : world metres behind the depth buffer that still counts as a hit
// stepCount   : 0 disables the whole thing
WaterSSRResult WaterScreenSpaceReflection(float3 worldPos, float3 R, float2 pixelPos,
                                          float maxDistance, float thickness, uint stepCount)
{
    WaterSSRResult o;
    o.color      = float3(0.0, 0.0, 0.0);
    o.confidence = 0.0;

    [branch]
    if (stepCount == 0u || maxDistance <= 0.0)
        return o;

    ShaderCamera cam = GetCamera();
    [branch]
    if (cam.texture_lineardepth_index < 0 || cam.texture_refraction_index < 0)
        return o;

    Texture2D<float> lineardepth =
        bindless_textures_float[descriptor_index(cam.texture_lineardepth_index)];

    // Anything at or past the far plane is sky — not a reflector.
    const float zFarValid = cam.z_far * 0.99;

    // Interleaved-gradient noise. The march is geometric, so a fixed start would put every
    // pixel's samples on the same distance grid and a near-miss would read as one hard band
    // across the whole water body. Jittering the phase turns that band into per-pixel noise,
    // which the quarter-res colour source blurs away for free.
    const float jitter = frac(52.9829189 * frac(dot(pixelPos, float2(0.06711056, 0.00583715))));

    float tPrev   = 0.0;
    float t       = WATER_SSR_START_STEP * (0.5 + jitter);
    float stepLen = WATER_SSR_START_STEP;

    bool  found = false;
    float tHit  = 0.0;
    float tMiss = 0.0;

    [loop]
    for (uint i = 0u; i < stepCount; ++i)
    {
        float2 uv;
        float  rayZ;
        [branch]
        if (!WaterSSR_Project(worldPos + R * t, uv, rayZ))
            break;
        [branch]
        if (any(uv < 0.0) || any(uv > 1.0))
            break; // ray walked off screen — monotone, so it never comes back

        const float sceneZ = lineardepth.SampleLevel(sampler_linear_clamp, uv, 0) * cam.z_far;
        const float delta  = rayZ - sceneZ;

        // Hit = the ray sank behind the depth buffer, but by less than `thickness`. Without
        // the upper bound every ray eventually "hits" whatever distant geometry happens to be
        // in front of it and the reflection smears.
        [branch]
        if (delta > 0.0 && delta < thickness && sceneZ < zFarValid)
        {
            found = true;
            tHit  = t;
            tMiss = tPrev;
            break;
        }

        tPrev    = t;
        stepLen *= WATER_SSR_STEP_GROWTH;
        t       += stepLen;
        [branch]
        if (t > maxDistance)
            break;
    }

    [branch]
    if (!found)
        return o;

    // Binary refine between the last miss and the hit. The geometric march is metres coarse
    // out at range; without this the reflected silhouette snaps in whole step lengths and
    // visibly crawls as the camera moves.
    [unroll]
    for (uint r = 0u; r < WATER_SSR_REFINE; ++r)
    {
        const float tm = 0.5 * (tMiss + tHit);
        float2 uv;
        float  rayZ;
        [branch]
        if (!WaterSSR_Project(worldPos + R * tm, uv, rayZ))
            break;
        const float sceneZ = lineardepth.SampleLevel(sampler_linear_clamp, uv, 0) * cam.z_far;
        if (rayZ > sceneZ) tHit = tm; else tMiss = tm;
    }

    float2 hitUV;
    float  hitRayZ;
    [branch]
    if (!WaterSSR_Project(worldPos + R * tHit, hitUV, hitRayZ))
        return o;
    hitUV = saturate(hitUV);

    o.color = bindless_textures[descriptor_index(cam.texture_refraction_index)]
                  .SampleLevel(sampler_linear_clamp, hitUV, 0).rgb;

    // Confidence fades where the screen-space assumption breaks down:
    //   - at the screen border, because nothing exists past it;
    //   - over the last quarter of the march, so the range cutoff is not a visible ring on
    //     open water but a gradual hand-off to the sky.
    const float2 edge = smoothstep(0.0, WATER_SSR_EDGE_FADE, hitUV)
                      * smoothstep(0.0, WATER_SSR_EDGE_FADE, 1.0 - hitUV);
    o.confidence = edge.x * edge.y * (1.0 - smoothstep(0.75, 1.0, tHit / maxDistance));
    return o;
}

#endif // WI_WATER_REFLECTION_HF
