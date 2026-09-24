#ifndef SHADERINTEROP_CLOUDS_H
#define SHADERINTEROP_CLOUDS_H

#include "ShaderInterop.h"

// ============================================================================
// CLOUD SYSTEM SHADER INTEROP
// Lightweight, weather-driven clouds: a compute pass bakes a 2D "weather map"
// (coverage / type / variation) that the render pass raymarches as a single
// flat slab. Much cheaper than the engine's hemispherical volumetric clouds.
// Shared between C++ and HLSL.
// ============================================================================

// ----------------------------------------------------------------------------
// COMPUTE: bakes the weather map. Stateless FBM advected by wind+time, shaped
// by the target coverage/type coming from ClimateSystem. <= 48 bytes.
// ----------------------------------------------------------------------------
struct CloudWeatherPushConstants
{
    uint  gridWidth;        // weather map resolution X
    uint  gridHeight;       // weather map resolution Z
    float worldScale;       // world meters mapped across the whole weather map
    float time;             // animation time (seconds, scaled by game time)

    float windX;            // normalized wind direction X
    float windZ;            // normalized wind direction Z
    float targetCoverage;   // 0..1 desired cloud cover (clear..overcast)
    float targetType;       // 0 = puffy cumulus .. 1 = flat stratus/overcast

    float windSpeed;        // advection speed multiplier
    float pad0;
    float pad1;
    float pad2;
};

// ----------------------------------------------------------------------------
// RENDER: parameters for the flat-slab raymarch. CBUFFER (not push) because it
// exceeds 48 bytes; bound at CBSLOT_RENDERER_CLOUDS.
// ----------------------------------------------------------------------------
CBUFFER(CloudRenderParams, CBSLOT_RENDERER_CLOUDS)
{
    float4 cloudLitColor;       // rgb = sun-lit top color
    float4 cloudShadowColor;    // rgb = self-shadowed base color
    float4 windAndScale;        // xy = wind dir, z = worldScale (m/tile), w = detailScale

    float  cloudBottom;         // slab bottom altitude (world Y)
    float  cloudThickness;      // slab thickness (world units)
    float  coverage;            // 0..1 current coverage (for density shaping)
    float  cloudType;           // 0 = cumulus .. 1 = stratus

    float  densityScale;        // overall optical density
    float  cloudTime;           // animation time
    int    weatherTexIndex;     // bindless SRV index of the weather map
    int    stepCount;           // view raymarch steps

    float  skyDarkening;        // 0..1 overcast dimming (matches scene lighting)
    float  lightStepCount;      // steps toward the sun for cheap self-shadow
    float  ambientStrength;     // sky ambient contribution
    float  cloudBrightness;     // final scatter scale — lowers how much clouds add to HDR (bloom/exposure)

    // MODIFY (socrep perf 2026-09-24): temporal reuse of the half-res raymarch. The march runs
    // only every raymarchInterval frames; in between, cloudUpsamplePS looks the cached buffer up
    // by VIEW DIRECTION through the view-projection the march was made with, so a camera rotation
    // does not drag the clouds along with the screen (a pure rotation reprojects exactly; camera
    // translation is negligible against a slab 1200+ m up).
    float4x4 cloudMarchViewProjection;
    int    cloudReprojEnabled;  // 0 = plain bilinear upsample (legacy)
    float  cloudPad0;
    float  cloudPad1;
    float  cloudPad2;
};

// ----------------------------------------------------------------------------
// UPSAMPLE: composites the half-resolution raymarch (see CloudRenderer::RenderHalfRes)
// onto the full-res scene with a single bilinear tap. PUSH CONSTANT (<= 48 bytes).
// ----------------------------------------------------------------------------
struct CloudUpsamplePushConstants
{
    int halfResTexIndex;    // bindless SRV index of the half-res cloud buffer
};

#endif // SHADERINTEROP_CLOUDS_H
