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

};

#endif // WI_SHADERINTEROP_CDLOD_TERRAIN_H
