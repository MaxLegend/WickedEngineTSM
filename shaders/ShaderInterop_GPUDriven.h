#ifndef WI_SHADERINTEROP_GPUDRIVEN_H
#define WI_SHADERINTEROP_GPUDRIVEN_H
#include "ShaderInterop.h"

// Per-instance culling input, built CPU-side once when scene changes
struct GPUDrivenInstance
{
    float3 center;       // world-space bounding sphere center
    float  radius;       // bounding sphere radius
    uint   instanceIndex;// index into scene.instanceBuffer
    uint   batchIndex;   // index of the draw batch this instance belongs to
    float  drawDistance; // max draw distance (from ObjectComponent)
    uint   layerMask;    // layer filtering
};

// Per-batch static info: pre-allocated compact-buffer slot range
struct GPUDrivenBatch
{
    uint startInstanceLocation; // first slot in compactInstanceBuffer for this batch
    uint maxInstances;          // pre-allocated slot count (= total objects using this mesh)
    uint geometryIndex;         // geometry descriptor index (push to shader)
    uint materialIndex;         // material descriptor index (PSO selection)
};

// PushConstants for gpudriven_resetCS  (8 bytes)
struct GPUDrivenResetPush
{
    uint batchCount;       // total batch count
    uint drawArgsByteSize; // total byte size of drawArgsBuffer (for bounds safety, unused in shader but documents layout)
};

// PushConstants for gpudriven_cullCS  (32 bytes, within 48-byte limit)
struct GPUDrivenCullPush
{
    uint instanceCount;    // total instances in g_instances
    uint layerMask;        // visibility layer mask
    uint _pad0;
    uint _pad1;
};

#endif // WI_SHADERINTEROP_GPUDRIVEN_H
