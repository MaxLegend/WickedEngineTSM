// =============================================================================
// citizens_vS.hlsl - Vertex shader for instanced citizen capsule rendering
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

StructuredBuffer<CitizenInstanceGPU> g_instances : register(t10);

struct VSInput {
    float3 localPos : POSITION;
    float3 normal   : NORMAL;
    uint   iid      : SV_InstanceID;
};

struct VSOutput {
    float4 svPos    : SV_POSITION;
    float3 worldPos : TEXCOORD0;
    float3 normal   : TEXCOORD1;
    nointerpolation uint visualType : TEXCOORD2;
};

VSOutput main(VSInput input)
{
    VSOutput o;

    CitizenInstanceGPU inst = g_instances[input.iid];
    float3 instancePos = float3(inst.posX, inst.posY, inst.posZ);

    // Scale: ~0.3m capsule radius
    float3 world = input.localPos * 0.3f + instancePos;

    o.worldPos  = world;
    o.svPos     = mul(GetCamera().view_projection, float4(world, 1.0f));
    o.normal    = input.normal;
    o.visualType = inst.visualType;

    return o;
}
