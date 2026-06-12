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
    float  _cbpad2;

    // --- Detail layer: direct DDS sampling in PS for close-up sharpness ---
    // Bypasses VT bake resolution limit (vtVirtualImageDim / vtMaterialTilingScale)
    int    vtDetailBlendmapDesc;       // bindless SRV of blendmap Texture2DArray
    int    vtDetailMaterialBufDesc;    // bindless SRV of persistent material-index ByteAddressBuffer
    uint   vtDetailBlendmapLayerCount; // blendmap array_size (for safe layer access)
    uint   vtDetailMaterialBufOffset;  // byte offset into material buffer (always 0 for base terrain)
    float  vtDetailBlendStart;         // VT LOD below which detail is fully visible (e.g. 1.5)
    float  vtDetailBlendEnd;           // VT LOD above which detail fully fades (e.g. 3.5)
    int    terrainDiagMode;            // 0=off; 1=albedo_raw; 2=albedo_src; 3=normals; 4=ao; 5=roughness; 8-14=lighting modes
    float  _cbpad3;

};

#endif // WI_SHADERINTEROP_CDLOD_TERRAIN_H
