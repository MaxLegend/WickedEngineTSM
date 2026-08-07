#ifndef WI_WATER_SURFACE_HF
#define WI_WATER_SURFACE_HF

#include "globals.hlsli"
#include "ShaderInterop_WaterRendering.h"

// Debug modes (change value to switch):
// 0 = normal rendering
// 1 = waterColor
// 2 = deepWaterColor
// 3 = extinctionColor
// 4 = normals
// 5 = fresnel
// 6 = depth
// 7 = UV
#define DEBUG_MODE 0

struct WaterPSInput
{
    float4 pos          : SV_POSITION;
    float3 worldPos     : WORLDPOS;
    float2 uv           : TEXCOORD0;
    float2 flowUV       : TEXCOORD1;
    float waterDepth    : TEXCOORD2;
    float3 normal       : NORMAL;
    float depthGradient : TEXCOORD3;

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

float2 hash2(float2 p)
{
    p = float2(dot(p, float2(127.1, 311.7)), dot(p, float2(269.5, 183.3)));
    return frac(sin(p) * 43758.5453);
}

float gradientNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);

    float a = dot(hash2(i + float2(0.0, 0.0)) - 0.5, f - float2(0.0, 0.0));
    float b = dot(hash2(i + float2(1.0, 0.0)) - 0.5, f - float2(1.0, 0.0));
    float c = dot(hash2(i + float2(0.0, 1.0)) - 0.5, f - float2(0.0, 1.0));
    float d = dot(hash2(i + float2(1.0, 1.0)) - 0.5, f - float2(1.0, 1.0));

    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y) * 2.0;
}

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

float3 gerstnerWave(float2 pos, float2 direction, float steepness, float wavelength, float t)
{
    float k = 2.0 * 3.14159265 / wavelength;
    float c = sqrt(9.81 / k);
    float2 d = normalize(direction);
    float f = k * (dot(d, pos) - c * t);
    float a = steepness / k;

    return float3(
        d.x * (a * cos(f)),
        a * sin(f),
        d.y * (a * cos(f))
    );
}

float3 calculateWaveDisplacement(float2 worldPosXZ, float t, float amplitude, float frequency)
{
    float3 d = float3(0, 0, 0);
    // Large primary swells — two perpendicular dominant directions
    d += gerstnerWave(worldPosXZ, float2( 0.92f,  0.38f), 0.22f, 58.0f, t * 0.72f) * amplitude;
    d += gerstnerWave(worldPosXZ, float2(-0.28f,  0.96f), 0.18f, 47.0f, t * 0.63f) * amplitude * 0.85f;
    // Counter-swell — nearly opposite directions for interference patterns
    d += gerstnerWave(worldPosXZ, float2(-0.88f, -0.47f), 0.13f, 31.0f, t * 0.91f) * amplitude * 0.55f;
    d += gerstnerWave(worldPosXZ, float2( 0.55f, -0.83f), 0.11f, 24.0f, t * 1.05f) * amplitude * 0.45f;
    // Wind chop — high-frequency, 4 scattered directions for chaotic surface
    d += gerstnerWave(worldPosXZ, float2( 0.38f,  0.92f), 0.07f, 11.0f, t * 1.65f) * amplitude * 0.28f;
    d += gerstnerWave(worldPosXZ, float2(-0.71f,  0.70f), 0.06f,  8.0f, t * 1.95f) * amplitude * 0.22f;
    d += gerstnerWave(worldPosXZ, float2( 0.98f, -0.19f), 0.05f,  6.0f, t * 2.20f) * amplitude * 0.18f;
    d += gerstnerWave(worldPosXZ, float2(-0.35f, -0.93f), 0.04f,  4.5f, t * 2.50f) * amplitude * 0.14f;
    return d;
}

float3 calculateWaveNormal(float2 worldPosXZ, float t, float amplitude, float frequency)
{
    float epsilon = 0.1;
    float h0 = calculateWaveDisplacement(worldPosXZ, t, amplitude, frequency).y;
    float hx = calculateWaveDisplacement(worldPosXZ + float2(epsilon, 0), t, amplitude, frequency).y;
    float hz = calculateWaveDisplacement(worldPosXZ + float2(0, epsilon), t, amplitude, frequency).y;

    float3 tangentX = normalize(float3(epsilon, hx - h0, 0));
    float3 tangentZ = normalize(float3(0, hz - h0, epsilon));
    return normalize(cross(tangentZ, tangentX));
}

float fresnelSchlick(float cosTheta, float F0)
{
    return F0 + (1.0 - F0) * pow(1.0 - saturate(cosTheta), 5.0);
}

float waterFresnel(float3 viewDir, float3 normal, float power)
{
    float cosTheta = saturate(dot(viewDir, normal));
    float F0 = 0.02;
    return F0 + (1.0 - F0) * pow(1.0 - cosTheta, power);
}

float4 calculateWaterColor(float depth, float4 shallowColor, float4 deepColor, float maxDepth)
{
    float depthFactor = saturate(depth / maxDepth);
    depthFactor = pow(depthFactor, 0.5);
    return lerp(shallowColor, deepColor, depthFactor);
}

// Three-band water body colour: shore → shallow → deep.
//
// The two-colour version above biases HARD toward the deep colour: pow(d/maxDepth, 0.5) is
// already at 0.2 after 1 m of a 25 m range, so the bright turquoise band that real water shows
// over a sand shelf was gone within a metre of the waterline and the sea read as one flat slab
// of blue from the shore out. Here the shore tint owns its own explicit depth band
// (shoreDepth, metres) and the deep ramp only starts past it.
//
// shoreT is squared so the shore colour concentrates right at the waterline instead of
// washing the whole shallow shelf; the deep ramp keeps a <1 exponent (0.65) so the open sea
// still saturates to the deep colour well before maxDepth.
float4 calculateWaterColor3(float depth, float3 shoreColor, float shoreDepth,
                            float4 shallowColor, float4 deepColor, float maxDepth)
{
    const float shoreT = saturate(depth / max(shoreDepth, 0.01));
    const float4 nearC = lerp(float4(shoreColor, shallowColor.a), shallowColor, shoreT * shoreT);

    const float deepT = pow(saturate((depth - shoreDepth) / max(maxDepth - shoreDepth, 0.01)), 0.65);
    return lerp(nearC, deepColor, deepT);
}

float3 calculateExtinction(float depth, float3 extColor)
{
    return exp(-depth * extColor);
}

float calculateFoam(float depth, float2 flow, float threshold, float intensity, float2 worldPos, float t)
{
    float shallowFoam = 1.0 - saturate(depth / threshold);
    float flowFoam = saturate(length(flow) * 2.0);
    float foamNoise = fbm(worldPos * 0.5 + t * 0.3, 4);
    foamNoise = smoothstep(0.3, 0.7, foamNoise);
    float foam = max(shallowFoam, flowFoam) * foamNoise * intensity;
    return saturate(foam);
}

float calculateSpecular(float3 viewDir, float3 normal, float3 lightDir, float power)
{
    float3 halfVec = normalize(viewDir + lightDir);
    float NdotH = saturate(dot(normal, halfVec));
    return pow(NdotH, power);
}

// Dithering pattern for smooth edges
float ditherPattern(float2 screenPos)
{
    const float4x4 thresholdMatrix =
    {
        1.0 / 17.0,  9.0 / 17.0,  3.0 / 17.0, 11.0 / 17.0,
        13.0 / 17.0,  5.0 / 17.0, 15.0 / 17.0,  7.0 / 17.0,
        4.0 / 17.0, 12.0 / 17.0,  2.0 / 17.0, 10.0 / 17.0,
        16.0 / 17.0,  8.0 / 17.0, 14.0 / 17.0,  6.0 / 17.0
    };

    uint x = uint(screenPos.x) % 4;
    uint y = uint(screenPos.y) % 4;
    return thresholdMatrix[x][y];
}

#endif
