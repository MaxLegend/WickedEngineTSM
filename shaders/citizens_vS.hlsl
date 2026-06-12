// =============================================================================
// citizens_vS.hlsl - Vertex shader for instanced citizen rendering.
// Reads a de-indexed FBX-derived vertex buffer (one mesh per visual type) and
// places each vertex by the instance position + heading (yaw). When no library
// vertex buffer is bound the renderer falls back to the procedural box path
// (kept below for safety, selected via the g_useVertexBuffer push flag).
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

PUSHCONSTANT(push, CitizensRenderPushConstants);

StructuredBuffer<CitizenInstanceGPU> g_instances : register(t10);
StructuredBuffer<CitizenVertex>      g_vertices  : register(t11);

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

    // Add per-type base via push constant (SV_InstanceID is 0-based per draw and does
    // NOT include StartInstanceLocation on D3D12 — so we offset manually here).
    uint instIdx = iid + (uint)push.instanceOffset;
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
