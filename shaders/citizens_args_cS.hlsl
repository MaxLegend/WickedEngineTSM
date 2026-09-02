// =============================================================================
// citizens_args_cS.hlsl - GPU citizen simulation, pass 2 of 3 (individual backend).
// Single thread: prefix-sum the per-visual-type visible counts into per-type base
// offsets, build the DrawInstancedIndirect args per type, and reset the scatter
// cursors. Trivial (CITIZEN_VISUAL_TYPE_COUNT types). See citizens_scatter_cS.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

StructuredBuffer<uint>   g_typeCount        : register(t0);
StructuredBuffer<uint>   g_modelVertexCount : register(t1);
RWStructuredBuffer<uint> g_typeBase         : register(u0);
RWStructuredBuffer<uint> g_typeCursor       : register(u1);
RWByteAddressBuffer      g_drawArgs         : register(u2); // raw indirect-args buffer

// D3D12 DrawInstanced indirect args = 4 uints (16 bytes) per draw.
static const uint DRAW_ARGS_STRIDE = 16u;

[numthreads(1, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID)
{
    // One bucket per (LOD level, visual type) — g_modelVertexCount[] carries the vertex
    // count of THAT bucket's geometry (LOD0 mesh, LOD1 decimated mesh, or 6 for the
    // billboard quad), so this pass stays agnostic of what a bucket actually draws.
    uint base = 0u;
    for (uint b = 0u; b < CITIZEN_BUCKET_COUNT; ++b)
    {
        uint c = g_typeCount[b];
        g_typeBase[b]   = base;
        g_typeCursor[b] = 0u;

        // {VertexCountPerInstance, InstanceCount, StartVertexLocation, StartInstanceLocation}.
        // StartInstanceLocation=0: the VS adds g_typeBase[bucket] (SV_InstanceID is 0-based per draw).
        g_drawArgs.Store4(b * DRAW_ARGS_STRIDE, uint4(g_modelVertexCount[b], c, 0u, 0u));

        base += c;
    }
}
