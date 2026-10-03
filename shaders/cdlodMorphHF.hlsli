#ifndef CDLOD_MORPH_HF
#define CDLOD_MORPH_HF
// ============================================================================
// CDLOD MORPH — shared by every vertex shader that draws CDLODNodeData patches
// (terrainCDLOD_VS / _PrepassVS / _ShadowVS, snowSurfaceVS, oceanCDLOD_VS).
// Pipeline stage: VERTEX SHADER helpers.
//
// The main terrain pass writes no depth and re-tests against the Z-prepass, the shadow caster
// must match the receiver, and the snow shell must sit a constant lift above the ground — so the
// position maths has to be BIT-IDENTICAL across all of them. It lives here, once.
//
// FALLBACK QUADRANTS (CDLODNodeData::_pad.y = CDLOD_NODE_FALLBACK, socrep 2026-09-30).
// When a level-L node subdivides but one child is still outside range[L-1], that child is drawn
// at the PARENT's resolution over its own quarter. It used to be emitted as a half-size node with
// morphK forced to 1, i.e. "parent grid with the parent's morph frozen at 0" — while the parent,
// drawn whole a frame earlier, had morphK 0.3..0.8 over the same area. Every time a parent split
// or merged, its far quarters snapped by that much: the square-shaped LOD pops at LOD 2+.
// Now the quadrant carries the parent's morphStart/End and is morphed in TWO stages:
//   1) collapse its own 33x33 grid onto the parent's 17x17 sub-grid (the old forced morphK=1),
//   2) morph that parent grid toward the grandparent grid with the PARENT's morphK, evaluated at
//      the parent-grid vertex — exactly what the whole parent computes for the same vertex.
// ============================================================================
#include "ShaderInterop_CDLODTerrain.h"

// Snap odd-index grid vertices toward their even neighbour by morphK (0 = own grid, 1 = 2x coarser).
float2 CDLODMorphVertex(float2 gridUV, float2 worldXZ, float nodeSize, float morphK)
{
    float2 gridDim  = float2(CDLOD_GRID_DIM, CDLOD_GRID_DIM);
    float2 fracPart = frac(gridUV * gridDim * 0.5) * 2.0 / gridDim;
    return worldXZ - fracPart * nodeSize * morphK;
}

// Morph factor from the selection metric (camera distance, or the ocean's max(cam, k*shore)).
float CDLODMorphK(CDLODNodeData node, float metric)
{
    return smoothstep(0.0, 1.0,
                      saturate((metric - node.morphStart) /
                      max(node.morphEnd - node.morphStart, 0.001)));
}

// The grid a vertex is actually morphed in.
struct CDLODGridVertex
{
    float2 gridUV;   // position in that grid, [0,1] per node of size `size`
    float2 worldXZ;  // unmorphed world XZ (morph metric is evaluated here)
    float  size;     // node size the grid spans (parent size for a fallback quadrant)
};

CDLODGridVertex CDLODBaseVertex(CDLODNodeData node, uint col, uint row)
{
    CDLODGridVertex v;
    [branch]
    if (node._pad.y > 0.5)
    {
        // Stage 1: parent sub-grid index. The quarter's offset inside the parent is 0 or
        // GRID_DIM/2 (even), so the parity the morph reads is the same as the parent's own.
        // Integer maths + power-of-two scales keep this exact.
        const float2 p = float2(uint2(col, row) >> 1);
        v.size    = node.nodeSize * 2.0;
        v.gridUV  = p / float(CDLOD_GRID_DIM);
        v.worldXZ = node.worldOffset + p * (v.size / float(CDLOD_GRID_DIM));
    }
    else
    {
        v.size    = node.nodeSize;
        v.gridUV  = float2(col, row) / float(CDLOD_GRID_DIM);
        v.worldXZ = node.worldOffset + v.gridUV * node.nodeSize;
    }
    return v;
}

// Stage 2 (and the only stage for ordinary nodes).
float2 CDLODMorphedXZ(CDLODGridVertex v, float morphK)
{
    return CDLODMorphVertex(v.gridUV, v.worldXZ, v.size, morphK);
}

#endif // CDLOD_MORPH_HF
