#ifndef SOCREP_WATER_VOLUME_LIGHTING_HF
#define SOCREP_WATER_VOLUME_LIGHTING_HF

// Pixel stage, shared by the ocean and the simulated water surface.
#include "waterSurfaceHF.hlsli"
#include "waterNearRefractionHF.hlsli"
#include "rsivHF.hlsli"

float3 WaterVolumeIndirect(float3 worldPos)
{
    const half gain = GetGIBoost();
    [branch]
    if (gain <= 0.0h)
        return 0.0;
    // Irradiance incident on the mean surface, including light from the nearby banks.
    const half3 up = half3(0.0h, 1.0h, 0.0h);
    [branch]
    if (rsiv_enabled())
        return (float3)rsiv_sample_irradiance(worldPos, up, 0.0h) * gain;
    [branch]
    if (rc3d_enabled())
        return (float3)rc3d_sample_irradiance(worldPos, up) * gain;
    return 0.0;
}

float WaterRefractedCosine(float cosAir)
{
    static const float inverseIor = 1.0 / 1.333;
    return sqrt(1.0 - inverseIor * inverseIor * (1.0 - cosAir * cosAir));
}

// Integrate single scattering in a uniform column. At vertical depth z the incident light
// travels z/cosLight, and the scattered light travels z/cosView back to the interface.
// The authored water tint is the effective RGB scattering albedo for this approximation.
float3 WaterColumnScatter(float3 viewOpticalThickness, float cosView, float cosLight)
{
    const float pathScale = 1.0 + cosView / cosLight;
    return (1.0 - exp(-viewOpticalThickness * pathScale)) / pathScale;
}

float3 WaterDirectionalScatter(float3 viewOpticalThickness, float cosView, float3 lightDir, float3 lightColor)
{
    const float cosAir = saturate(lightDir.y);
    const float entry = cosAir * (1.0 - fresnelSchlick(cosAir, 0.02));
    return lightColor * entry * WaterColumnScatter(viewOpticalThickness, cosView, WaterRefractedCosine(cosAir));
}

struct WaterColumnLighting
{
    float3 color;
    float3 transmission;
    float opacity;
};

WaterColumnLighting ShadeWaterColumn(float depth, float3 extinction, float3 tint, float viewY,
                                      float interfaceReflection, float sunShadow, float3 indirect,
                                      float3 sunDir, float3 sunColor, float3 moonDir, float3 moonColor)
{
    const float cosView = WaterRefractedCosine(saturate(abs(viewY)));
    const float3 opticalThickness = max(extinction, 0.0) * (max(depth, 0.0) / cosView);
    const float exitTransmission = 1.0 - interfaceReflection;
    float3 scatter = WaterDirectionalScatter(opticalThickness, cosView, sunDir, sunColor * sunShadow) +
                     WaterDirectionalScatter(opticalThickness, cosView, moonDir, moonColor);
    // The probe provides E/PI. Approximate the diffuse hemisphere by its cosine-weighted
    // mean angle for transmission into water and accumulation along the refracted path.
    const float meanCosAir = 2.0 / 3.0;
    scatter += indirect * (PI * (1.0 - fresnelSchlick(meanCosAir, 0.02))) *
               WaterColumnScatter(opticalThickness, cosView, WaterRefractedCosine(meanCosAir));

    WaterColumnLighting result;
    result.transmission = exitTransmission * exp(-opticalThickness);
    result.opacity = 1.0 - max3(result.transmission);
    // The water PSOs use straight alpha. Store the scatter in colour and leave the
    // transmitted fraction to the underlying scene or the refraction copy.
    result.color = scatter * tint * exitTransmission / max(result.opacity, 1e-4);
    return result;
}

static const float kWaterMinTransmission = 1.0 / 255.0;

void TintWaterVolumeRefraction(inout WaterNearRefraction refraction, float3 transmission,
                                float2 screenUV, float2 offset, float deviceDepth,
                                float refractionStrength, float3 biomeTint)
{
    const float remaining = max3(transmission);
    [branch]
    if (remaining <= kWaterMinTransmission)
    {
        refraction.weight = 0.0;
        return;
    }

    const int sceneIndex = GetCamera().texture_refraction_index;
    [branch]
    if (refractionStrength > 0.001 && sceneIndex >= 0 && refraction.weight < 0.999)
    {
        const float3 sceneColor = SampleWaterSceneRefraction(sceneIndex, screenUV, offset, deviceDepth);
        refraction.color = lerp(sceneColor, refraction.color, refraction.weight);
        refraction.weight = 1.0;
    }

    // The scalar transmission is already in the blend weight. Apply only the relative
    // channel attenuation here, so the bottom does not go through the water a second time.
    refraction.color *= biomeTint * (transmission / remaining);
}

#endif
