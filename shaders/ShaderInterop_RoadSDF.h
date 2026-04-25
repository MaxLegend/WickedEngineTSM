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

// Road flags
static const uint ROAD_FLAG_ONE_WAY = (1u << 0);
static const uint ROAD_FLAG_HAS_SIDEWALK = (1u << 1);
static const uint ROAD_FLAG_HAS_MARKING = (1u << 2);

// =============================================================================
// GPU Structures
// =============================================================================

// Road segment data (80 bytes, 16-byte aligned)
// Expanded: data4 carries roadID, accumulatedLength, segmentLength, blendFactor
struct RoadSegmentGPU
{
    float4 data0;  // xy = start XZ, zw = end XZ
    float4 data1;  // xy = control1 XZ, zw = control2 XZ
    float4 data2;  // x = width, y = curveStrength, z = roadType, w = flags
    float4 data3;  // x = startY, y = endY, z = ctrl1Y, w = ctrl2Y
    float4 data4;  // x = roadID, y = accumulatedLength, z = segmentLength, w = blendFactor
};

// =============================================================================
// Push Constants (48 bytes max!)
// =============================================================================

struct RoadSDFPushConstants
{
    uint   resolution;        // 4  — texture resolution (square)
    float  resolution_rcp;    // 4  — 1.0 / resolution
    float2 worldOrigin;       // 8  — world-space XZ origin of chunk
    float2 worldScale;        // 8  — world-space XZ size of chunk
    uint   segmentCount;      // 4  — number of road segments
    float  sminK;             // 4  — smooth-min radius (unused after refactor, kept for compat)
    float  edgeSharpness;     // 4  — edge AA sharpness
    float  _pad;              // 4
};
// Total: 48 bytes

// =============================================================================
// Constant Buffer (for extended parameters)
// =============================================================================

#ifdef __cplusplus
struct alignas(16) RoadSDFCB
#else
CBUFFER(RoadSDFCB, CBSLOT_ROADSDF)
#endif
{
    float4 roadSDF_chunkBounds;
    float4 roadSDF_debugColor;
    float2 roadSDF_resolution;
    float2 roadSDF_worldSize;
    float  roadSDF_roadThickness;
    float  roadSDF_textureScale;
    float  roadSDF_sidewalkWidth;
    float  roadSDF_curbHeight;
    float4 roadSDF_asphaltColor;
    float4 roadSDF_dirtColor;
    float4 roadSDF_markingColor;
    float  roadSDF_curbColor;
    float  roadSDF_sidewalkColor;
    float  roadSDF_wearAmount;
    float  roadSDF_padding;  // bindless SRV index of the SDF texture (-1 = none)
};

#endif // SHADERINTEROP_ROADSDF_H
