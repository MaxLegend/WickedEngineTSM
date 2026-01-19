// =============================================================================
// ShaderInterop_RoadSDF.h
// Shared structures between C++ and HLSL for Road SDF System
// Updated: Added Y-coordinate support for true 3D road rendering
// =============================================================================

#ifndef SHADERINTEROP_ROADSDF_H
#define SHADERINTEROP_ROADSDF_H

#include "ShaderInterop.h"

// =============================================================================
// Constants
// =============================================================================

static const uint ROAD_SDF_GROUPSIZE = 8;
static const uint ROAD_SDF_TILE_SIZE = 256;
static const uint ROAD_SDF_MAX_SEGMENTS = 4096;

// Road type constants
static const uint ROAD_TYPE_ASPHALT = 0;
static const uint ROAD_TYPE_DIRT = 1;
static const uint ROAD_TYPE_COBBLESTONE = 2;
static const uint ROAD_TYPE_RAILWAY = 3;
static const uint ROAD_TYPE_FOOTPATH = 4;

// Road flags (can be OR-ed together)
static const uint ROAD_FLAG_ONE_WAY = (1u << 0);
static const uint ROAD_FLAG_HAS_SIDEWALK = (1u << 1);
static const uint ROAD_FLAG_HAS_MARKING = (1u << 2);

// =============================================================================
// GPU Structures (must be 16-byte aligned!)
// =============================================================================

// Road segment data for GPU (64 bytes total, 16-byte aligned)
// UPDATED: Now includes Y coordinates for true 3D roads!
struct RoadSegmentGPU
{
    float4 data0;  // xy = start XZ, zw = end XZ
    float4 data1;  // xy = control1 XZ, zw = control2 XZ
    float4 data2;  // x = width, y = curveStrength, z = roadType (as float), w = flags (as float)
    float4 data3;  // x = startY, y = endY, z = ctrl1Y, w = ctrl2Y (NEW: Y coordinates!)
};

// =============================================================================
// Push Constants (MUST be <= 48 bytes for Wicked Engine!)
// =============================================================================

// Push constants for SDF generation compute shader (48 bytes exactly)
struct RoadSDFPushConstants
{
    // First 16 bytes
    uint resolution;        // 4 bytes - Texture resolution (e.g., 256)
    float resolution_rcp;   // 4 bytes - 1.0 / resolution
    float2 worldOrigin;     // 8 bytes - World XZ origin of this chunk

    // Second 16 bytes
    float2 worldScale;      // 8 bytes - World size in XZ
    uint segmentCount;      // 4 bytes - Number of road segments
    int segmentBufferIndex; // 4 bytes - Bindless index for segment buffer

    // Third 16 bytes
    int outputSDFIndex;     // 4 bytes - Bindless index for output SDF texture
    float sminK;            // 4 bytes - Smooth-min blending factor
    float edgeSharpness;    // 4 bytes - Edge sharpness (0 = sharp, higher = softer)
    float padding;          // 4 bytes - Padding to align to 48 bytes
};
// Total: 48 bytes (within limit!)

// =============================================================================
// Constant Buffer for extended parameters
// =============================================================================

#ifdef __cplusplus
// C++ side - define struct for buffer data
struct alignas(16) RoadSDFCB
#else
// HLSL side - declare as cbuffer
CBUFFER(RoadSDFCB, CBSLOT_ROADSDF)
#endif
{
    // Chunk bounds in world space (16 bytes)
    float4 roadSDF_chunkBounds;         // xy = min XZ, zw = max XZ

    // Debug visualization (16 bytes)
    float4 roadSDF_debugColor;          // Debug visualization color

    // Resolution and size (16 bytes)
    float2 roadSDF_resolution;          // Texture resolution
    float2 roadSDF_worldSize;           // World size covered by chunk

    // Road rendering parameters (16 bytes)
    float roadSDF_roadThickness;        // Visual thickness for rendering
    float roadSDF_textureScale;         // UV scale for road textures
    float roadSDF_sidewalkWidth;        // Width of sidewalk
    float roadSDF_curbHeight;           // Height of curb

    // Colors (48 bytes)
    float4 roadSDF_asphaltColor;        // Base color for asphalt roads
    float4 roadSDF_dirtColor;           // Base color for dirt roads
    float4 roadSDF_markingColor;        // Color for road markings

    // Additional parameters (16 bytes)
    float roadSDF_wearAmount;           // Road wear/damage amount
    float roadSDF_edgeSharpness;        // Edge sharpness for rendering (NEW)
    float roadSDF_markingWidth;         // Road marking line width (NEW)
    float roadSDF_padding;              // Padding for 16-byte alignment
};

#endif // SHADERINTEROP_ROADSDF_H
