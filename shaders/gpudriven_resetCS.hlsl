#include "globals.hlsli"
#include "ShaderInterop_GPUDriven.h"

// drawArgsBuffer layout per batch (IndirectDrawArgsIndexedInstanced = 5 uints = 20 bytes):
//   [0] IndexCountPerInstance
//   [1] InstanceCount          <-- we reset this
//   [2] StartIndexLocation
//   [3] BaseVertexLocation
//   [4] StartInstanceLocation

PUSHCONSTANT(push, GPUDrivenResetPush);

RWByteAddressBuffer g_drawArgs : register(u0);

static const uint DRAW_ARGS_STRIDE = 20u; // sizeof(IndirectDrawArgsIndexedInstanced)
static const uint INSTANCE_COUNT_OFFSET = 4u; // byte offset of InstanceCount within the struct

[numthreads(64, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    uint batchIdx = DTid.x;
    if (batchIdx >= push.batchCount)
        return;

    // Reset InstanceCount to 0; other fields remain from CPU initialization
    g_drawArgs.Store(batchIdx * DRAW_ARGS_STRIDE + INSTANCE_COUNT_OFFSET, 0u);
}
