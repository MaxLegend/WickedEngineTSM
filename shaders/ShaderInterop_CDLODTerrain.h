#ifndef WI_SHADERINTEROP_CDLOD_TERRAIN_H
#define WI_SHADERINTEROP_CDLOD_TERRAIN_H
#include "ShaderInterop.h"

#define CDLOD_LOD_COUNT      8
#define CDLOD_GRID_DIM       32
#define CDLOD_TOTAL_VERTS   ((CDLOD_GRID_DIM + 1) * (CDLOD_GRID_DIM + 1))

struct CDLODNodeData
{
    float2 worldOffset;
    float  nodeSize;
    float  morphStart;
    float  morphEnd;
    uint   lodLevel;
    float2 _pad;
};

CBUFFER(CDLODTerrainCB, CBSLOT_CDLOD_TERRAIN)
{
    float4 lodRanges0;
    float4 lodRanges1;

    float2 terrainWorldMin;
    float  terrainWorldSizeX;
    float  terrainWorldSizeZ;

    float  heightMin;
    float  heightMax;
    float2 feedbackMapSize;
    float  xzScale;
    float  vtMaterialTilingScale;
    int    heightmapIndex;
    int    nodeCount;

    float2 vtVirtualTileCount;
    float2 vtVirtualImageDim;
    uint   vtMaxNonPackedLod;
    int    vtResidencyDescriptor;
    int    wetmapTexIndex;
    int    antiTilingMode;             // anti-tiling technique cycle (TERRAIN DEBUG): 0=off, 1=macro color variation (A), 2=decal layers (B), 3=detail dual-freq blend (C), 4=A+B+C

    // --- Detail layer: direct DDS sampling in PS for close-up sharpness ---
    // Bypasses VT bake resolution limit (vtVirtualImageDim / vtMaterialTilingScale)
    int    vtDetailBlendmapDesc;       // bindless SRV of blendmap Texture2DArray
    int    vtDetailMaterialBufDesc;    // bindless SRV of persistent material-index ByteAddressBuffer
    uint   vtDetailBlendmapLayerCount; // blendmap array_size (for safe layer access)
    uint   vtDetailMaterialBufOffset;  // byte offset into material buffer (always 0 for base terrain)
    float  vtDetailBlendStart;         // VT LOD below which detail is fully visible (e.g. 1.5)
    float  vtDetailBlendEnd;           // VT LOD above which detail fully fades (e.g. 3.5)
    int    terrainDiagMode;            // 0=off; 1=albedo_raw; 2=albedo_src; 3=normals; 4=ao; 5=roughness; 6=metalness; 7=vt_lod; 8-14=lighting modes
    float  vtLodBias;                  // virtual-texture sampling/feedback LOD bias (mips coarser; 0=off). Runtime slider.

    // --- Parallax Occlusion Mapping (detail layer) ---
    float  terrainParallaxScale;       // POM depth scale in material-UV-tile units (0 = disabled). Runtime slider.
    uint   terrainParallaxLayers;      // POM raymarch step count (e.g. 24); clamped in shader.

    // Cast-shadow lift: fraction of the BLOCKED directional sun added back into the sun's
    // cast shadow on the ground (0 = true-black cast shadow, 1 = cast shadow fully relit).
    // Compensates the missing VXGI/bounce fill on non-voxelized terrain so ground cast
    // shadows stay PALER than a building's self-shadowed wall. Runtime slider.
    float  terrainCastShadowLift;
    float  _padParallax;

    // --- Triplanar material projection (VT bake) ---
    // Removes texture stretching on steep slopes: each material is projected along the 3 world
    // axes (X/Y/Z) and blended by the geometric normal, instead of a single top-down projection.
    // Baked into the VT tile, so a change schedules a full VT re-bake (not live like POM).
    int    vtTriplanarEnabled;         // 0 = planar top-down (legacy), 1 = triplanar world-axis
    float  vtTriplanarSharpness;       // axis-blend exponent (higher = tighter transition, ~6)

    // --- Wetmap specular submersion gate (terrainCDLOD_PS) ---
    // Wet sheen (low-roughness sun glint + the water reflection layer) is an air/water
    // SURFACE effect: once the ground lies below the ocean surface it must fade out, or
    // the seabed "sparkles" with direct sun as if the ocean weren't there. The wet
    // DIFFUSE darkening is kept; only the specular terms are gated by depth below this level.
    float  oceanWaterLevel;            // world Y of the ocean surface (-100000 when no ocean → never submerged)
    float  oceanSubmergeFade;          // metres of depth over which the wet sheen fades to 0

    // Debug hard override of the VT sampling/feedback LOD everywhere on the terrain — bypasses
    // both the derivative-driven auto LOD and vtLodBias. -1 = auto/off (default). Runtime slider
    // ("VT FORCED LOD", TERRAIN DEBUG) — lets you directly dial which physical VT tile mip is
    // requested/resident/sampled, to inspect atlas texel density independent of camera distance.
    float  vtForcedLod;
    float3 _padForcedLod;
};

#endif // WI_SHADERINTEROP_CDLOD_TERRAIN_H
