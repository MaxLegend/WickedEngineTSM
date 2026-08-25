#ifndef SHADERINTEROP_ROADSDF_H
#define SHADERINTEROP_ROADSDF_H

#include "ShaderInterop.h"

// =============================================================================
// Constants
// =============================================================================

static const uint ROAD_SDF_GROUPSIZE = 8;
static const uint ROAD_SDF_TILE_SIZE = 256;
static const uint ROAD_SDF_MAX_SEGMENTS = 4096;

// Junction field (outputSDF2.R) = signed distance to the nearest road of a DIFFERENT roadID.
// This value means "no other road anywhere near", and is also what the blend texture is cleared
// to, so untouched texels decode as "no junction" instead of "crossing right here".
static const float ROAD_JUNCTION_FAR = 500.0f;
// Half-width (m) of the junction repair ribbon / coverage crossfade around the SDF medial line.
static const float ROAD_JUNCTION_SEAM_HALF = 1.5f;

// =============================================================================
// Shader debug modes — stored in material.userdata.z (as float cast from int)
// Set via RoadSDFSystem::SetShaderDebugMode(mode)
// =============================================================================

static const int ROAD_DEBUG_NONE          =  0;  // Normal PBR rendering
static const int ROAD_DEBUG_ALBEDO_RAW    =  1;  // Raw albedo, no lighting
static const int ROAD_DEBUG_ALBEDO_SOURCE =  2;  // CYAN=per-type, YELLOW=BASECOLORMAP, ORANGE=procedural
static const int ROAD_DEBUG_NORMALS       =  3;  // Normal map as RGB (N*0.5+0.5)
static const int ROAD_DEBUG_AO            =  4;  // AO heatmap: GREEN=1.0 (good), RED=0.0 (missing!)
static const int ROAD_DEBUG_ROUGHNESS     =  5;  // Roughness: BLUE=smooth(0), RED=rough(1)
static const int ROAD_DEBUG_ZONES         =  6;  // Zone masks: RED=asphalt, GREEN=curb, BLUE=sidewalk
static const int ROAD_DEBUG_SDF           =  7;  // SDF distance: GREEN=edge, BLUE=center, RED=outside
static const int ROAD_DEBUG_LIGHTING_ALL  =  8;  // White albedo + all lighting (isolates lights)
static const int ROAD_DEBUG_AMBIENT_ONLY  =  9;  // Indirect/ambient only (direct=0)
static const int ROAD_DEBUG_DIRECT_ONLY   = 10;  // Direct lights only (ambient=0), white albedo
static const int ROAD_DEBUG_NO_ALBEDO     = 11;  // Neutral grey + full PBR (removes texture contribution)
static const int ROAD_DEBUG_NO_NORMAL     = 12;  // Geometric normal only + full PBR (removes normalmap)
static const int ROAD_DEBUG_NO_SURFACE    = 13;  // AO=1/roughness=default + full PBR (removes surface map)
static const int ROAD_DEBUG_NO_AMBIENT    = 14;  // Normal textures + direct lights only (removes ambient)
static const int ROAD_DEBUG_UV_V1         = 15;  // V1 raw grayscale (0=left edge, 0.5=center, 1=right edge)
static const int ROAD_DEBUG_UV_U1         = 16;  // frac(U1 * 0.25) grayscale — longitudinal tiling stripes
static const int ROAD_DEBUG_UV_LANE_TILE  = 17;  // per-lane UV: R=frac(V1*laneCount), G=frac(U1*texScale)
static const int ROAD_DEBUG_UV_EDGE_DIST  = 18;  // edge distance heatmap: BLUE=center(0), RED=edge(1)
static const int ROAD_DEBUG_UV_LANE_COUNT = 19;  // lane count heatmap: BLUE=1 lane, RED=4+ lanes

// TEXEL-DENSITY CHECKER (Texel Density debug panel). userdata.z carries ONE int and all four
// userdata slots are already taken (SDF index / texScale / debug mode / road-type buffer), so
// the checker's second parameter — the cell size in texels — rides in the mode id itself:
//     mode = ROAD_DEBUG_CHECKER_BASE + cellTexels
// Anything at or above the base is the checker; the offset is the cell size. Kept far above the
// enumerated modes so the two can never collide.
static const int ROAD_DEBUG_CHECKER_BASE  = 1000;

// Road type constants — MUST match socrep::roads::RoadType (RoadSDFSystem.h)
static const uint ROAD_TYPE_DIRT        = 0;  // грунтовка
static const uint ROAD_TYPE_GRAVEL      = 1;  // гравийная
static const uint ROAD_TYPE_CRUSHED     = 2;  // щебёночная
static const uint ROAD_TYPE_PANEL       = 3;  // панельная (бетонные плиты)
static const uint ROAD_TYPE_COBBLESTONE = 4;  // мощёная камнем
static const uint ROAD_TYPE_ASPHALT     = 5;  // асфальтовая
static const uint ROAD_TYPE_CONCRETE    = 6;  // бетонная
static const uint ROAD_TYPE_COUNT       = 7;

// Road flags
static const uint ROAD_FLAG_ONE_WAY      = (1u << 0);
static const uint ROAD_FLAG_HAS_SIDEWALK = (1u << 1);
static const uint ROAD_FLAG_HAS_MARKING  = (1u << 2);
static const uint ROAD_FLAG_IS_MASTER    = (1u << 3);  // master lane → road SDF + UV reference
static const uint ROAD_FLAG_IS_TRAFFIC   = (1u << 4);  // traffic lane → lane marking SDF
// (socrep) Building apron: cosmetic asphalt under a building's road zone. Rasterised like any
// master lane, but the PS must know it is NOT a road — no lane markings and no kerb/pavement
// bands, otherwise a stretched stripe and a kerb ring would be painted across the yard (and the
// ring would cut straight through the point where the apron meets the street).
static const uint ROAD_FLAG_IS_APRON     = (1u << 11);

// =============================================================================
// GPU Structures
// =============================================================================

// Road segment data (96 bytes, 16-byte aligned)
// data4.w carries laneCount (1-6) for multi-lane road rendering
// data5.x carries the SDF height-band index (structLayer): the array slice this
// segment is rasterised into. 0 = ground; >0 = elevated band = round(clearance/bandSize).
struct RoadSegmentGPU
{
    float4 data0;  // xy = start XZ, zw = end XZ
    float4 data1;  // xy = control1 XZ, zw = control2 XZ
    float4 data2;  // x = width, y = curveStrength, z = roadType, w = flags
    float4 data3;  // x = startY, y = endY, z = ctrl1Y, w = ctrl2Y
    float4 data4;  // x = roadID, y = accumulatedLength, z = segmentLength, w = laneCount
    float4 data5;  // x = structBand (SDF array slice), yzw = reserved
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
    // Dirty-region partial update: packed texel coords — (x & 0xFFFF) | (z << 16)
    uint   dirtyRectMin;      // 4  — min corner of dirty rect (texel space)
    uint   dirtyRectMax;      // 4  — max corner of dirty rect (texel space, inclusive)
    uint   nodeCount;         // 4  — junction node count (degree>=3) for the junction blend
};
// Total: 40 bytes (max 48)

#endif // SHADERINTEROP_ROADSDF_H
