#ifndef WATER_NEAR_REFRACTION_HF
#define WATER_NEAR_REFRACTION_HF
// =============================================================================
// NEAR-FIELD REFRACTION (pixel stage) — shared by waterSurfacePS and oceanCDLOD_PS.
//
// Both water surfaces are alpha-blended (SRC_ALPHA / INV_SRC_ALPHA), so on a shallow shelf
// alpha is small and what the viewer sees under the water is the UNDISTORTED framebuffer —
// the low-resolution refraction fetch fed only the (alpha-weighted) body colour. Close to the
// camera the seabed therefore read razor-sharp through moving waves.
//
// Near the camera (dist < nearDistance) the shader now takes over the transmitted part itself:
// it samples a FULL-RES copy of the opaque scene (RenderPath3D::rtWaterRefraction, taken right
// before the ocean / water pass) at a wave-displaced UV and composites it under the surface,
// bounded by the liquid surface's coverage.
// =============================================================================

struct WaterNearRefraction
{
    float3 color;   // distorted scene colour seen through the surface
    float  weight;  // fraction of the available transmission sampled in the shader
};

float3 SampleWaterSceneRefraction(int texIndex, float2 screenUV, float2 offset, float deviceDepth)
{
    float2 uv = saturate(screenUV + offset);
    if (GetCamera().texture_depth_index >= 0 &&
        texture_depth.SampleLevel(sampler_point_clamp, uv, 0) > deviceDepth)
        uv = screenUV;

    // The custom ocean and dynamic-water passes refresh only mip 0 of rtSceneCopy.
    return bindless_textures[descriptor_index(texIndex)].SampleLevel(sampler_linear_clamp, uv, 0).rgb;
}

// Add foam over the liquid using the same coverage for colour and opacity.
void WaterCompositeFoam(inout float3 waterColor, inout float waterAlpha, float3 foamColor, float foamAlpha)
{
    foamAlpha = saturate(foamAlpha);
    const float waterBehindFoam = waterAlpha * (1.0 - foamAlpha);
    waterAlpha = foamAlpha + waterBehindFoam;
    waterColor = (foamColor * foamAlpha + waterColor * waterBehindFoam) / max(waterAlpha, 1e-4);
}

// Animated micro-ripple SLOPE (dh/dx, dh/dz) — three crossing sine trains with an analytic
// gradient. Guarantees a visible wobble on a still lake / calm sea, where the shading normal is
// (correctly) almost flat. Wavelengths 1.7 / 1.1 / 0.63 m, non-commensurate directions so the
// pattern has no obvious repeat; peak combined slope ~0.1. Only evaluated in the near field.
float2 WaterNearRippleSlope(float2 xz, float t)
{
    static const float2 d0 = float2( 0.832,  0.555);
    static const float2 d1 = float2(-0.447,  0.894);
    static const float2 d2 = float2( 0.196, -0.981);
    static const float  k0 = 6.2831853 / 1.70;
    static const float  k1 = 6.2831853 / 1.10;
    static const float  k2 = 6.2831853 / 0.63;
    // amplitude * wavenumber = slope amplitude of each train
    float2 g = d0 * (0.010 * k0) * cos(dot(d0, xz) * k0 + t * 2.1);
    g       += d1 * (0.006 * k1) * cos(dot(d1, xz) * k1 + t * 2.9);
    g       += d2 * (0.003 * k2) * cos(dot(d2, xz) * k2 + t * 3.8);
    return g;
}

// texIndex     — bindless SRV of the full-res scene copy (-1 = feature off this frame)
// worldPos     — water surface point
// svDepthZ     — this pixel's SV_Position.z (reversed-Z) — the water surface depth
// screenUV     — undistorted screen uv of this pixel
// slopeXZ      — wave slope at the surface (dh/dx, dh/dz), NOT including the macro tilt
// waterDepth   — water column under this pixel, m (0 at the waterline → no shift → seamless edge)
// dist         — camera distance, m
// nearDistance — effect fades out over [0.5, 1] * nearDistance
// strength     — multiplier on the physical bottom shift
// rippleTime   — clock of the micro-ripple trains added on top of slopeXZ (seconds)
WaterNearRefraction SampleWaterNearRefraction(int texIndex, float3 worldPos, float svDepthZ,
                                              float2 screenUV, float2 slopeXZ, float waterDepth,
                                              float dist, float nearDistance, float strength,
                                              float rippleTime)
{
    WaterNearRefraction r;
    r.color  = float3(0, 0, 0);
    r.weight = 0.0;

    [branch]
    if (texIndex < 0 || nearDistance <= 0.0)
        return r;

    const float k = 1.0 - smoothstep(nearDistance * 0.5, nearDistance, dist);
    [branch]
    if (k <= 0.001)
        return r;

    // Shading waves + the near micro-ripple (faded with k so it never pops at the boundary).
    slopeXZ += WaterNearRippleSlope(worldPos.xz, rippleTime) * k;

    // Apparent horizontal shift of the bottom under a tilted interface (small-angle Snell):
    // depth * slope * (1 - 1/n), n_water = 1.33 → 0.25. Depth capped so a deep pool does not
    // tear the picture apart; `strength` exaggerates the physically tiny value to taste.
    const float2 shiftXZ = slopeXZ * min(max(waterDepth, 0.0), 4.0) * 0.25 * strength;

    // Project the world-space shift — perspective-correct pixel offset at any distance/angle.
    const float4 p0 = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    const float4 p1 = mul(GetCamera().view_projection, float4(worldPos + float3(shiftXZ.x, 0.0, shiftXZ.y), 1.0));
    float2 uv = screenUV;
    [branch]
    if (p0.w > 1e-4 && p1.w > 1e-4)
        uv += clipspace_to_uv(p1.xy / p1.w) - clipspace_to_uv(p0.xy / p0.w);

    // FOREGROUND LEAK GUARD. The displaced uv may land on something standing IN FRONT of the
    // water (a rock above the waterline, a pier leg, the bank) — sampling it would smear that
    // object into the water. Opaque depth there closer than the surface (reversed-Z: greater)
    // → keep the undistorted sample.
    [branch]
    if (GetCamera().texture_depth_index >= 0)
    {
        const float zScene = texture_depth.SampleLevel(sampler_point_clamp, uv, 0);
        if (zScene > svDepthZ)
            uv = screenUV;
    }
    if (any(uv < 0.0) || any(uv > 1.0))
        uv = screenUV;

    r.color  = bindless_textures[descriptor_index(texIndex)].SampleLevel(sampler_linear_clamp, uv, 0).rgb;
    r.weight = k;
    return r;
}

// refractionCoverage is the liquid coverage left after water and foam opacity. The rest of
// the pixel still blends with the framebuffer, even when nr.weight is 1. Call after fog.
float4 WaterCompositeNearRefraction(float4 surf, WaterNearRefraction nr, float refractionCoverage)
{
    const float refrAlpha = refractionCoverage * nr.weight;
    [branch]
    if (refrAlpha <= 0.0)
        return surf;
    const float aOut = surf.a + refrAlpha;
    const float3 rgb = (surf.rgb * surf.a + nr.color * refrAlpha) / max(aOut, 1e-4);
    return float4(rgb, aOut);
}

#endif // WATER_NEAR_REFRACTION_HF
