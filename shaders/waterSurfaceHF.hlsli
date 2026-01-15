#ifndef WI_WATER_SURFACE_HF
#define WI_WATER_SURFACE_HF

#include "globals.hlsli"
#include "ShaderInterop_WaterRendering.h"

// ============================================================================
// WATER SURFACE SHADER HELPERS
// Common functions and structures for water rendering
// ============================================================================

// NOTE: Water parameters are now in constant buffer (not push constants)
// The CBUFFER(WaterSurfaceParams, CBSLOT_RENDERER_WATER_SURFACE) macro in
// ShaderInterop_WaterRendering.h expands in HLSL to:
//
// cbuffer WaterSurfaceParams : register(b15)
// {
//     float4 waterColor;
//     float4 deepWaterColor;
//     ... etc ...
// }
//
// All fields become GLOBAL variables accessible directly.
// Since the original shader code uses "water.fieldName" syntax,
// we create a structure wrapper for compatibility:

struct WaterParams
{
    float4 waterColor;
    float4 deepWaterColor;
    float3 gridOrigin;
    float cellSize;
    uint gridWidth;
    uint gridHeight;
    float time;
    float waveSpeed;
    float waveAmplitude;
    float waveFrequency;
    float fresnelPower;
    float reflectionStrength;
    float refractionStrength;
    float foamThreshold;
    float foamIntensity;
    float specularPower;
    float3 extinctionColor;
    float maxVisibleDepth;
    int waterHeightTextureIndex;
    int waterFlowTextureIndex;
    int terrainDepthTextureIndex;
	uint biomeType;
};

// Global accessor that wraps cbuffer fields into a struct
static const WaterParams water = {
    waterColor,
    deepWaterColor,
    gridOrigin,
    cellSize,
    gridWidth,
    gridHeight,
    time,
    waveSpeed,
    waveAmplitude,
    waveFrequency,
    fresnelPower,
    reflectionStrength,
    refractionStrength,
    foamThreshold,
    foamIntensity,
    specularPower,
    extinctionColor,
    maxVisibleDepth,
    waterHeightTextureIndex,
    waterFlowTextureIndex,
    terrainDepthTextureIndex,
	biomeType
};

// Pixel shader input structure
struct WaterPSInput
{
    float4 pos          : SV_POSITION;
    float3 worldPos     : WORLDPOS;
    float2 uv           : TEXCOORD0;
    float2 flowUV       : TEXCOORD1;
    float waterDepth    : TEXCOORD2;
    float3 normal       : NORMAL;

    // Helper to get view vector
    inline float3 GetViewVector()
    {
        return GetCamera().position - worldPos;
    }

    // Helper to get normalized view direction
    inline float3 GetViewDir()
    {
        return normalize(GetViewVector());
    }

    // Helper to get distance from camera
    inline float GetDistance()
    {
        return length(GetViewVector());
    }
};

// ============================================================================
// NOISE FUNCTIONS FOR WATER EFFECTS
// ============================================================================

// Simple 2D hash function
float2 hash2(float2 p)
{
    p = float2(dot(p, float2(127.1, 311.7)), dot(p, float2(269.5, 183.3)));
    return frac(sin(p) * 43758.5453);
}

// Gradient noise for water waves
float gradientNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);

    // Smooth interpolation
    float2 u = f * f * (3.0 - 2.0 * f);

    // Four corners
    float a = dot(hash2(i + float2(0.0, 0.0)) - 0.5, f - float2(0.0, 0.0));
    float b = dot(hash2(i + float2(1.0, 0.0)) - 0.5, f - float2(1.0, 0.0));
    float c = dot(hash2(i + float2(0.0, 1.0)) - 0.5, f - float2(0.0, 1.0));
    float d = dot(hash2(i + float2(1.0, 1.0)) - 0.5, f - float2(1.0, 1.0));

    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y) * 2.0;
}

// Fractal Brownian Motion for complex wave patterns
float fbm(float2 p, int octaves)
{
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 1.0;

    for (int i = 0; i < octaves; i++)
    {
        value += amplitude * gradientNoise(p * frequency);
        amplitude *= 0.5;
        frequency *= 2.0;
    }

    return value;
}

// ============================================================================
// WAVE CALCULATION FUNCTIONS
// ============================================================================

// Gerstner wave for realistic ocean-like movement
float3 gerstnerWave(float2 pos, float2 direction, float steepness, float wavelength, float time)
{
    float k = 2.0 * 3.14159265 / wavelength;
    float c = sqrt(9.81 / k);
    float2 d = normalize(direction);
    float f = k * (dot(d, pos) - c * time);
    float a = steepness / k;

    return float3(
        d.x * (a * cos(f)),
        a * sin(f),
        d.y * (a * cos(f))
    );
}

// Calculate wave displacement at a position
float3 calculateWaveDisplacement(float2 worldPosXZ, float time, float amplitude, float frequency)
{
    float3 displacement = float3(0, 0, 0);

    // Multiple wave layers for realism
    displacement += gerstnerWave(worldPosXZ, float2(1, 0), 0.25, 60.0, time * 0.8) * amplitude;
    displacement += gerstnerWave(worldPosXZ, float2(0.7, 0.7), 0.2, 30.0, time * 1.1) * amplitude * 0.7;
    displacement += gerstnerWave(worldPosXZ, float2(-0.3, 0.9), 0.15, 15.0, time * 1.3) * amplitude * 0.4;
    displacement += gerstnerWave(worldPosXZ, float2(0.5, -0.5), 0.1, 8.0, time * 1.5) * amplitude * 0.2;

    return displacement;
}

// Calculate surface normal from wave displacement
float3 calculateWaveNormal(float2 worldPosXZ, float time, float amplitude, float frequency)
{
    float epsilon = 0.1;

    float h0 = calculateWaveDisplacement(worldPosXZ, time, amplitude, frequency).y;
    float hx = calculateWaveDisplacement(worldPosXZ + float2(epsilon, 0), time, amplitude, frequency).y;
    float hz = calculateWaveDisplacement(worldPosXZ + float2(0, epsilon), time, amplitude, frequency).y;

    float3 tangentX = normalize(float3(epsilon, hx - h0, 0));
    float3 tangentZ = normalize(float3(0, hz - h0, epsilon));

    return normalize(cross(tangentZ, tangentX));
}

// ============================================================================
// FRESNEL AND REFLECTION FUNCTIONS
// ============================================================================

// Schlick's Fresnel approximation
float fresnelSchlick(float cosTheta, float F0)
{
    return F0 + (1.0 - F0) * pow(1.0 - saturate(cosTheta), 5.0);
}

// Water Fresnel with adjustable power
float waterFresnel(float3 viewDir, float3 normal, float power)
{
    float cosTheta = saturate(dot(viewDir, normal));
    float F0 = 0.02; // Water's base reflectivity
    return F0 + (1.0 - F0) * pow(1.0 - cosTheta, power);
}

// ============================================================================
// COLOR AND DEPTH FUNCTIONS
// ============================================================================

// Calculate water color based on depth
float4 calculateWaterColor(float depth, float4 shallowColor, float4 deepColor, float maxDepth)
{
    float depthFactor = saturate(depth / maxDepth);
    depthFactor = pow(depthFactor, 0.5); // Adjust falloff curve
    return lerp(shallowColor, deepColor, depthFactor);
}

// Calculate light extinction in water
float3 calculateExtinction(float depth, float3 extinctionColor)
{
    return exp(-depth * extinctionColor);
}

// Calculate foam based on water depth and flow
float calculateFoam(float depth, float2 flow, float threshold, float intensity, float2 worldPos, float time)
{
    // Foam appears in shallow water and areas of high flow
    float shallowFoam = 1.0 - saturate(depth / threshold);
    float flowFoam = saturate(length(flow) * 2.0);

    // Add animated noise for foam texture
    float foamNoise = fbm(worldPos * 0.5 + time * 0.3, 4);
    foamNoise = smoothstep(0.3, 0.7, foamNoise);

    float foam = max(shallowFoam, flowFoam) * foamNoise * intensity;
    return saturate(foam);
}

// ============================================================================
// SPECULAR HIGHLIGHT
// ============================================================================

float calculateSpecular(float3 viewDir, float3 normal, float3 lightDir, float power)
{
    float3 halfVec = normalize(viewDir + lightDir);
    float NdotH = saturate(dot(normal, halfVec));
    return pow(NdotH, power);
}

#endif // WI_WATER_SURFACE_HF
