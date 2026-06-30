// =============================================================================
// citizens_sim_cS.hlsl - GPU citizen simulation, pass 1 of 3 (individual backend).
// One thread per persistent agent: advance progress, evaluate world position + heading
// along its tessellated path, run distance-LOD visibility, count visible agents per
// visual type, and aggregate "present at workplace" for staffing. Positions are
// authoritative on the GPU. See ShaderInterop_Citizens.h / CLAUDE_CITIZENS.md §0.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

PUSHCONSTANT(push, CitizensGpuSimPushConstants);

RWStructuredBuffer<AgentGPU>  g_agents           : register(u0);
RWStructuredBuffer<uint>      g_typeCount        : register(u1);
RWStructuredBuffer<uint>      g_workplacePresent : register(u2);
StructuredBuffer<PathNodeGPU> g_pathNodes        : register(t0);

// Visible flag lives in a high bit of AgentGPU.flags (set here, read by the scatter pass).
static const uint AGENT_VISIBLE_BIT = 0x10000000u;

[numthreads(256, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID)
{
    uint id = dtid.x;
    if (id >= push.agentCount)
        return;

    AgentGPU a = g_agents[id];

    // Idle agents (no path / at home) are neither simulated nor drawn.
    if ((a.flags & CITIZEN_AGENT_ACTIVE) == 0u)
    {
        a.flags &= ~AGENT_VISIBLE_BIT;
        g_agents[id] = a;
        return;
    }

    const bool loop = (a.flags & CITIZEN_AGENT_LOOP) != 0u;

    // --- Advance progress (clamp at arrival; wander/test walkers loop with frac) ---
    if (a.pathNodeCount >= 2u && a.pathTotalLength > 0.01f)
    {
        float d = (a.speed * push.deltaTime * push.timeScale) / a.pathTotalLength;
        a.progress += d;
        a.progress = loop ? frac(a.progress) : min(a.progress, 1.0f);
    }

    // --- Evaluate position + direction along the tessellated (linear) path ---
    float  targetDist = a.progress * a.pathTotalLength;
    uint   off = a.pathNodeOffset;
    uint   cnt = a.pathNodeCount;
    float3 pos = PathNodePos(g_pathNodes[off]);
    float3 dir = float3(0, 0, 1);

    for (uint i = 0; i + 1u < cnt; ++i)
    {
        float d0 = g_pathNodes[off + i].accumulatedDistance;
        float d1 = g_pathNodes[off + i + 1u].accumulatedDistance;
        if (targetDist >= d0 && targetDist <= d1)
        {
            float  t  = (d1 - d0) > 0.0001f ? (targetDist - d0) / (d1 - d0) : 0.0f;
            float3 p0 = PathNodePos(g_pathNodes[off + i]);
            float3 p1 = PathNodePos(g_pathNodes[off + i + 1u]);
            pos = lerp(p0, p1, t);
            float3 seg = p1 - p0;
            if (dot(seg, seg) > 1e-6f) dir = normalize(seg);
            break;
        }
    }

    float3 right = normalize(float3(-dir.z, 0.0f, dir.x));
    pos += right * a.lateralOffset;
    pos.y += push.heightOffset;

    a.posX = pos.x; a.posY = pos.y; a.posZ = pos.z;
    a.heading = atan2(dir.x, dir.z);

    // --- Staffing: present at the workplace when GOING and arrived (progress == 1) ---
    const bool arrived = (!loop) && (a.progress >= 0.999f);
    const bool going   = (a.flags & CITIZEN_AGENT_GOING) != 0u;
    if (arrived && going && a.workplaceIndex >= 0 && (uint)a.workplaceIndex < push.workplaceCount)
        InterlockedAdd(g_workplacePresent[a.workplaceIndex], 1u);

    // --- Visibility: walking (looping agents always) + within LOD distance ---
    bool visible = loop || (a.progress < 0.999f);
    if (visible && push.lodFarDist > 0.0f)
    {
        float dx = pos.x - push.camX;
        float dz = pos.z - push.camZ;
        if ((dx * dx + dz * dz) > (push.lodFarDist * push.lodFarDist))
            visible = false; // far → not drawn (sim still ran, so staffing stays exact)
    }

    if (visible)
    {
        a.flags |= AGENT_VISIBLE_BIT;
        InterlockedAdd(g_typeCount[a.visualType % CITIZEN_VISUAL_TYPE_COUNT], 1u);
    }
    else
    {
        a.flags &= ~AGENT_VISIBLE_BIT;
    }

    g_agents[id] = a;
}
