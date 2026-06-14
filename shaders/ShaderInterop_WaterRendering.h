#ifndef SHADERINTEROP_WATER_RENDERING_H
#define SHADERINTEROP_WATER_RENDERING_H

#include "ShaderInterop.h"

// Per-cell freeze field resolution. Defined here (guarded) instead of including
// ShaderInterop_Water.h — that header's WaterRenderParams CBUFFER shares member
// names (deepWaterColor/waveAmplitude/waveFrequency) with WaterSurfaceParams
// below, and two CBUFFERs with the same member names collide in HLSL. Keep the
// value in sync with ShaderInterop_Water.h.
#ifndef WATER_FREEZE_FIELD_DIM
#define WATER_FREEZE_FIELD_DIM 128
#endif

// ============================================================================
// WATER RENDERING SHADER INTEROP
// Shared structures between C++ and HLSL for water surface rendering
// ============================================================================

// Constant buffer for water surface rendering parameters
// Using constant buffer instead of push constants because push constants
// are limited to 48 bytes (12 * 4) in WickedEngine
CBUFFER(WaterSurfaceParams, CBSLOT_RENDERER_WATER_SURFACE)
{
    float4 waterColor;              // Base water color (RGBA)
    float4 deepWaterColor;          // Deep water color (RGBA)

    float3 gridOrigin;              // World space origin of water grid
    float cellSize;                 // Size of each grid cell in world units

    uint gridWidth;                 // Number of cells in X direction
    uint gridHeight;                // Number of cells in Z direction
    float time;                     // Current time for animation
    float waveSpeed;                // Speed of wave animation

    float waveAmplitude;            // Height of animated waves
    float waveFrequency;            // Frequency of waves
    float fresnelPower;             // Fresnel effect power
    float reflectionStrength;       // Strength of reflections [0-1]

    float refractionStrength;       // Strength of refractions [0-1]
    float foamThreshold;            // Threshold for foam generation
    float foamIntensity;            // Intensity of foam effect
    float specularPower;            // Specular highlight power

    float3 extinctionColor;         // Light extinction in water
    float maxVisibleDepth;          // Maximum depth for visibility

    int waterHeightTextureIndex;    // Bindless texture index for water height
    int waterFlowTextureIndex;      // Bindless texture index for water flow
    int terrainDepthTextureIndex;   // Bindless texture index for terrain depth
    float surfacePadding0;
    uint biomeType;
    // NOTE: freezing is per-cell now (waterFreezeField buffer at register t2), not a
    // global scalar — see iceSurfaceHF.hlsli / waterSimulationCS.hlsl.
};
// Push constants for water surface rendering
// struct WaterSurfacePushConstants
// {
//     float4 waterColor;              // Base water color (RGBA)
//     float4 deepWaterColor;          // Deep water color (RGBA)
//
//     float3 gridOrigin;              // World space origin of water grid
//     float cellSize;                 // Size of each grid cell in world units
//
//     uint gridWidth;                 // Number of cells in X direction
//     uint gridHeight;                // Number of cells in Z direction
//     float time;                     // Current time for animation
//     float waveSpeed;                // Speed of wave animation
//
//     float waveAmplitude;            // Height of animated waves
//     float waveFrequency;            // Frequency of waves
//     float fresnelPower;             // Fresnel effect power
//     float reflectionStrength;       // Strength of reflections [0-1]
//
//     float refractionStrength;       // Strength of refractions [0-1]
//     float foamThreshold;            // Threshold for foam generation
//     float foamIntensity;            // Intensity of foam effect
//     float specularPower;            // Specular highlight power
//
//     float3 extinctionColor;         // Light extinction in water
//     float maxVisibleDepth;          // Maximum depth for visibility
//
//     int waterHeightTextureIndex;    // Bindless texture index for water height
//     int waterFlowTextureIndex;      // Bindless texture index for water flow
//     int terrainDepthTextureIndex;   // Bindless texture index for terrain depth
//     float padding0;
// };
#ifdef __cplusplus

using WaterSurfacePushConstants = WaterSurfaceParams;
#endif
// Vertex output structure for water surface
struct WaterVertexOutput
{
    float4 position;        // Clip space position (SV_POSITION)
    float3 worldPos;        // World space position
    float2 uv;              // UV coordinates for texture sampling
    float2 flowUV;          // UV for flow map sampling
    float waterDepth;       // Water depth at this vertex
    float3 normal;          // Surface normal
};

// Constants for water rendering
#define WATER_GRID_VERTEX_COUNT(w, h) ((w) * (h))
#define WATER_GRID_INDEX_COUNT(w, h) (((w) - 1) * ((h) - 1) * 6)

// Water effect flags
#define WATER_FLAG_ENABLE_REFLECTIONS   (1 << 0)
#define WATER_FLAG_ENABLE_REFRACTIONS   (1 << 1)
#define WATER_FLAG_ENABLE_FOAM          (1 << 2)
#define WATER_FLAG_ENABLE_CAUSTICS      (1 << 3)
#define WATER_FLAG_ENABLE_WAVES         (1 << 4)
#define WATER_FLAG_DEBUG_NORMALS        (1 << 5)
#define WATER_FLAG_DEBUG_DEPTH          (1 << 6)

#endif // SHADERINTEROP_WATER_RENDERING_H
