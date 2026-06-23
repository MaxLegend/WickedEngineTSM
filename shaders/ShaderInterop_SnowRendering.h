#ifndef SHADERINTEROP_SNOW_RENDERING_H
#define SHADERINTEROP_SNOW_RENDERING_H

#include "ShaderInterop.h"

// ============================================================================
// SNOW RENDERING SHADER INTEROP
// Shared structures between C++ and HLSL for snow surface rendering
// ============================================================================

// Constant buffer for snow surface rendering parameters
// Using constant buffer instead of push constants because push constants
// are limited to 48 bytes (12 * 4) in WickedEngine
CBUFFER(SnowSurfaceParams, CBSLOT_RENDERER_SNOW_SURFACE)
{
    float4 snowColor;              // Shallow snow color (RGBA)
    float4 deepSnowColor;          // Deep snow color (RGBA)

    float3 gridOrigin;             // World space origin of snow grid
    float  cellSize;               // Size of each grid cell in world units

    uint  gridWidth;               // Number of cells in X direction
    uint  gridHeight;              // Number of cells in Z direction
    float fresnelPower;            // Fresnel term power (sparkle on edges)
    float reflectionStrength;      // Specular reflection contribution

    float specularPower;           // Specular highlight sharpness
    float maxVisibleDepth;         // Depth at which snow is fully opaque
    int   snowHeightTextureIndex;  // Bindless index for snow height map
    int   snowFlowTextureIndex;    // Bindless index for snow flow map

    int   terrainDepthTextureIndex; // Bindless index for terrain depth
    float oceanActive;             // 1 if the ocean plane exists (enables underwater snow discard)
    uint  biomeType;               // Biome type for visual tuning
    float textureTiling;           // World units per texture tile (synced to terrain material tiling)

    int   albedoTextureIndex;
    int   normalTextureIndex;
    int   surfaceMapTextureIndex;
    int   displacementTextureIndex;

    float oceanLevelY;             // World Y of the sea surface — snow below it is discarded
    float maxBrightness;           // Luminance clamp so lit snow is not blindingly white
    float cbPad1;
    float cbPad2;
};

#ifdef __cplusplus

using SnowSurfacePushConstants = SnowSurfaceParams;
#endif
// Vertex output structure for snow surface
struct SnowVertexOutput
{
    float4 position;        // Clip space position (SV_POSITION)
    float3 worldPos;        // World space position
    float2 uv;              // UV coordinates for texture sampling
    float2 flowUV;          // UV for flow map sampling
    float snowDepth;       // Snow depth at this vertex
    float3 normal;          // Surface normal
};

// Constants for snow rendering
#define SNOW_GRID_VERTEX_COUNT(w, h) ((w) * (h))
#define SNOW_GRID_INDEX_COUNT(w, h) (((w) - 1) * ((h) - 1) * 6)

// Snow effect flags
#define SNOW_FLAG_ENABLE_REFLECTIONS   (1 << 0)
#define SNOW_FLAG_ENABLE_REFRACTIONS   (1 << 1)
#define SNOW_FLAG_ENABLE_FOAM          (1 << 2)
#define SNOW_FLAG_ENABLE_CAUSTICS      (1 << 3)
#define SNOW_FLAG_ENABLE_WAVES         (1 << 4)
#define SNOW_FLAG_DEBUG_NORMALS        (1 << 5)
#define SNOW_FLAG_DEBUG_DEPTH          (1 << 6)

#endif // SHADERINTEROP_SNOW_RENDERING_H
