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
    uint base = 0u;
    for (uint t = 0u; t < CITIZEN_VISUAL_TYPE_COUNT; ++t)
    {
        uint c = g_typeCount[t];
        g_typeBase[t]   = base;
        g_typeCursor[t] = 0u;

        // {VertexCountPerInstance, InstanceCount, StartVertexLocation, StartInstanceLocation}.
        // StartInstanceLocation=0: the VS adds g_typeBase[type] (SV_InstanceID is 0-based per draw).
        g_drawArgs.Store4(t * DRAW_ARGS_STRIDE, uint4(g_modelVertexCount[t], c, 0u, 0u));

        base += c;
    }
}
