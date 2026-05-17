#include "globals.hlsli"
#include "ShaderInterop_GPUDriven.h"

PUSHCONSTANT(push, GPUDrivenCullPush);

// Input: flat list of all scene instances for culling
StructuredBuffer<GPUDrivenInstance>  g_instances : register(t0);
// Input: per-batch static info (startInstanceLocation, maxInstances)
StructuredBuffer<GPUDrivenBatch>     g_batches   : register(t1);

// Output: draw args (we only write InstanceCount via InterlockedAdd)
RWByteAddressBuffer                  g_drawArgs  : register(u0);
// Output: compact array of ShaderMeshInstancePointer.data (uint), indexed by draw args
RWStructuredBuffer<uint>             g_compact   : register(u1);

static const uint DRAW_ARGS_STRIDE       = 20u; // sizeof(IndirectDrawArgsIndexedInstanced)
static const uint INSTANCE_COUNT_OFFSET  = 4u;  // byte offset of InstanceCount

[numthreads(64, 1, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    uint idx = DTid.x;
    if (idx >= push.instanceCount)
        return;

    GPUDrivenInstance inst = g_instances[idx];

    // Layer mask check
    if ((inst.layerMask & push.layerMask) == 0u)
        return;

    // Camera frustum sphere test using the built-in ShaderFrustum::intersects
    ShaderCamera cam = GetCamera();
    ShaderSphere sphere;
    sphere.center = inst.center;
    sphere.radius  = inst.radius;
    if (!cam.frustum.intersects(sphere))
        return;

    // Draw distance test (squared to avoid sqrt)
    float3 toCamera = cam.position - inst.center;
    float distSq = dot(toCamera, toCamera);
    float drawDist = inst.drawDistance;
    if (drawDist > 0.0f && distSq > drawDist * drawDist)
        return;

    // Instance passed – atomically claim a slot in this batch's range
    uint batchIdx = inst.batchIndex;
    GPUDrivenBatch batch = g_batches[batchIdx];

    uint slotInBatch;
    g_drawArgs.InterlockedAdd(batchIdx * DRAW_ARGS_STRIDE + INSTANCE_COUNT_OFFSET, 1u, slotInBatch);

    // Guard against overflowing the pre-allocated range
    if (slotInBatch >= batch.maxInstances)
        return;

    // Build a ShaderMeshInstancePointer (camera_index=0, dither=0)
    // ShaderMeshInstancePointer.data layout: instanceIndex in bits[0:23]
    uint ptrData = inst.instanceIndex & 0xFFFFFFu;

    // Write into the compact buffer at the pre-allocated slot
    uint writeIdx = batch.startInstanceLocation + slotInBatch;
    g_compact[writeIdx] = ptrData;
}
