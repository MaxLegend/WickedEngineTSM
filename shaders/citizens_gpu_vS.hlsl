// =============================================================================
// citizens_gpu_vS.hlsl - Vertex shader for the GPU-sim individual backend.
// Same as citizens_vS, but the per-type instance base is GPU-computed (from the
// compaction args pass) and read from g_typeBase[push.bucketIndex] instead of a
// CPU push constant. Used with DrawInstancedIndirect, one draw per visual type.
// Pairs with citizens_pS (which reads albedoTextureIndex at push offset 0).
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

PUSHCONSTANT(push, CitizensGpuRenderPushConstants);

StructuredBuffer<CitizenInstanceGPU> g_instances : register(t10);
StructuredBuffer<CitizenVertex>      g_vertices  : register(t11);
StructuredBuffer<uint>               g_typeBase  : register(t12);

struct VSOutput {
    float4 svPos     : SV_POSITION;
    float3 worldPos  : TEXCOORD0;
    float3 normal    : TEXCOORD1;
    float2 uv        : TEXCOORD2;
    nointerpolation uint visualType : TEXCOORD3;
};

VSOutput main(uint vid : SV_VertexID, uint iid : SV_InstanceID)
{
    VSOutput o;

    // SV_InstanceID is 0-based per draw; add the GPU-computed per-BUCKET base offset
    // (bucket = LOD level × visual type — see ShaderInterop_Citizens.h). The bound
    // g_vertices is that bucket's geometry: the full mesh for LOD0, the decimated one for LOD1.
    uint instIdx = g_typeBase[push.bucketIndex] + iid;
    CitizenInstanceGPU inst = g_instances[instIdx];
    CitizenVertex      v    = g_vertices[vid];

    float3 lp = float3(v.px, v.py, v.pz);
    float3 ln = float3(v.nx, v.ny, v.nz);

    // Rotate around +Y by the instance heading so the model faces its travel dir.
    float s = sin(inst.heading);
    float c = cos(inst.heading);
    float3 rp = float3(c * lp.x + s * lp.z, lp.y, -s * lp.x + c * lp.z);
    float3 rn = float3(c * ln.x + s * ln.z, ln.y, -s * ln.x + c * ln.z);

    float3 world = rp + float3(inst.posX, inst.posY, inst.posZ);

    o.worldPos   = world;
    o.svPos      = mul(GetCamera().view_projection, float4(world, 1.0f));
    o.normal     = rn;
    o.uv         = float2(v.u, v.v);
    o.visualType = inst.visualType;
    return o;
}
