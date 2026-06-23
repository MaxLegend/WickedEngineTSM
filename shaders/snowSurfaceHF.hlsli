#ifndef WI_SNOW_SURFACE_HF
#define WI_SNOW_SURFACE_HF

#include "globals.hlsli"
#include "ShaderInterop_SnowRendering.h"

// ============================================================================
// NOISE HELPERS (required for procedural fallback in PS)
// ============================================================================

inline float hash(float2 p)
{
    p = frac(p * float2(127.1, 311.7));
    p += dot(p, p + 19.19);
    return frac(p.x * p.y);
}

inline float gradientNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);

    float a = hash(i + float2(0, 0));
    float b = hash(i + float2(1, 0));
    float c = hash(i + float2(0, 1));
    float d = hash(i + float2(1, 1));

    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

inline float fbm(float2 p, int octaves)
{
    float value = 0.0;
    float amplitude = 0.5;
    float frequency = 1.0;

    [unroll]
    for (int i = 0; i < octaves; i++)
    {
        value += amplitude * gradientNoise(p * frequency);
        amplitude *= 0.5;
        frequency *= 2.0;
    }
    return value;
}

// ============================================================================
// SNOW PARAMS WRAPPER
// ============================================================================

struct SnowParams
{
    float4 snowColor;
    float4 deepSnowColor;
    float3 gridOrigin;
    float  cellSize;
    uint   gridWidth;
    uint   gridHeight;
    float  fresnelPower;
    float  reflectionStrength;
    float  specularPower;
    float  maxVisibleDepth;
    int    snowHeightTextureIndex;
    int    snowFlowTextureIndex;
    int    terrainDepthTextureIndex;
    float  oceanActive;
    uint   biomeType;
    float  textureTiling;
    int    albedoTextureIndex;
    int    normalTextureIndex;
    int    surfaceMapTextureIndex;
    int    displacementTextureIndex;
    float  oceanLevelY;
    float  maxBrightness;
};

static const SnowParams snow = {
    snowColor,
    deepSnowColor,
    gridOrigin,
    cellSize,
    gridWidth,
    gridHeight,
    fresnelPower,
    reflectionStrength,
    specularPower,
    maxVisibleDepth,
    snowHeightTextureIndex,
    snowFlowTextureIndex,
    terrainDepthTextureIndex,
    oceanActive,
    biomeType,
    textureTiling,
    albedoTextureIndex,
    normalTextureIndex,
    surfaceMapTextureIndex,
    displacementTextureIndex,
    oceanLevelY,
    maxBrightness
};

// ============================================================================
// PIXEL SHADER INPUT
// ============================================================================

struct SnowPSInput
{
    float4 pos       : SV_POSITION;
    float3 worldPos  : WORLDPOS;
    float2 uv        : TEXCOORD0;
    float2 flowUV    : TEXCOORD1;
    float snowDepth  : TEXCOORD2;
    float2 detailUV  : TEXCOORD3; // Dense world-space UV written by VS
    float3 normal    : NORMAL;

    inline float3 GetViewVector()
    {
        return GetCamera().position - worldPos;
    }

    inline float3 GetViewDir()
    {
        return normalize(GetViewVector());
    }

    inline float GetDistance()
    {
        return length(GetViewVector());
    }
};

#endif // WI_SNOW_SURFACE_HF
