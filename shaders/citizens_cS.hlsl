// =============================================================================
// citizens_cS.hlsl - Compute shader for citizen position animation
// Moves citizen instances along their cached road paths each frame
// =============================================================================
// [LEGACY / CONSERVED] Used ONLY by the population/flow backend (FlowManager +
// CitizensGPU::UpdateGPU). The new INDIVIDUAL backend (AgentManager) evaluates each
// agent's position on CPU and uploads final instances via UpdateInstancesDirect, so
// this compute shader is NOT dispatched when SOCREP_CITIZENS_INDIVIDUAL=1. The vertex/
// pixel shaders (citizens_vS/pS) are shared by both backends. See CLAUDE_CITIZENS.md.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

PUSHCONSTANT(push, CitizensSimPushConstants);

RWStructuredBuffer<CitizenInstanceGPU> g_instances : register(u0);
StructuredBuffer<PathNodeGPU>          g_pathNodes  : register(t0);

[numthreads(256, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID)
{
    if (dtid.x >= push.instanceCount)
        return;

    CitizenInstanceGPU inst = g_instances[dtid.x];

    // No path — leave in place
    if (inst.pathNodeCount < 2 || inst.pathTotalLength < 0.01f)
    {
        g_instances[dtid.x] = inst;
        return;
    }

    // Advance progress along path
    float progressDelta = (inst.speed * push.deltaTime * push.timeScale) / inst.pathTotalLength;
    inst.progress = frac(inst.progress + progressDelta);

    float targetDist = inst.progress * inst.pathTotalLength;
    uint  offset     = inst.pathNodeOffset;
    uint  count      = inst.pathNodeCount;

    float3 pos = PathNodePos(g_pathNodes[offset]);
    float3 dir = float3(0, 0, 1);

    for (uint i = 0; i < count - 1; ++i)
    {
        float d0 = g_pathNodes[offset + i].accumulatedDistance;
        float d1 = g_pathNodes[offset + i + 1].accumulatedDistance;

        if (targetDist >= d0 && targetDist < d1)
        {
            float t  = (d1 - d0) > 0.001f ? (targetDist - d0) / (d1 - d0) : 0.0f;
            float3 p0 = PathNodePos(g_pathNodes[offset + i]);
            float3 p1 = PathNodePos(g_pathNodes[offset + i + 1]);
            pos = lerp(p0, p1, t);
            float3 seg = p1 - p0;
            if (dot(seg, seg) > 0.0001f)
                dir = normalize(seg);
            break;
        }
    }

    // Lateral offset (perpendicular on XZ plane)
    float3 right = normalize(float3(-dir.z, 0.0f, dir.x));
    pos += right * inst.lateralOffset;
    pos.y += push.heightOffset;

    inst.posX = pos.x;
    inst.posY = pos.y;
    inst.posZ = pos.z;

    // Facing direction (yaw) for the render path to orient the FBX model.
    inst.heading = atan2(dir.x, dir.z);

    g_instances[dtid.x] = inst;
}
