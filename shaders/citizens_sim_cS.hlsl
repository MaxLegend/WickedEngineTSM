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
// Per-agent "arrived at its destination" bitset (1 bit per agent index, cleared every frame
// by the CPU). The staffing counter above only says HOW MANY people stand in a building; the
// CPU needs WHO (socrep 2026-09-19: a cargo truck is driven by one specific citizen, and it may
// only leave the depot while that person is inside). Read back like the counter.
RWStructuredBuffer<uint>      g_arrivedBits      : register(u3);
StructuredBuffer<PathNodeGPU> g_pathNodes        : register(t0);

// Visible flag + selected LOD level live in high bits of AgentGPU.flags (written here,
// read by the scatter pass) — see CITIZEN_AGENT_VISIBLE / CITIZEN_AGENT_LOD_* in the interop.
static const uint AGENT_VISIBLE_BIT = CITIZEN_AGENT_VISIBLE;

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

    const bool loop     = (a.flags & CITIZEN_AGENT_LOOP)     != 0u;
    const bool pingpong = (a.flags & CITIZEN_AGENT_PINGPONG) != 0u;
    const bool cyclic   = loop || pingpong; // never "arrives", always visible

    // --- Advance progress. Test walkers frac-loop (teleport to start on wrap); leisure
    //     wanderers ping-pong: a.progress runs 0..2 (0..1 out, 1..2 back) then wraps, so the
    //     agent walks to the far/dead-end node and TURNS AROUND instead of teleporting home.
    //     Commuters clamp at 1 (strict arrival). ---
    if (a.pathNodeCount >= 2u && a.pathTotalLength > 0.01f)
    {
        float d = (a.speed * push.deltaTime * push.timeScale) / a.pathTotalLength;
        a.progress += d;
        if (pingpong)   a.progress = frac(a.progress * 0.5f) * 2.0f; // phase in [0,2)
        else if (loop)  a.progress = frac(a.progress);
        else            a.progress = min(a.progress, 1.0f);
    }

    // Reflect the ping-pong phase onto [0,1] path progress; the return leg walks backward.
    bool returning = pingpong && (a.progress > 1.0f);
    float pathProgress = returning ? (2.0f - a.progress) : a.progress;

    // --- Evaluate position + direction along the tessellated (linear) path ---
    float  targetDist = pathProgress * a.pathTotalLength;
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

    if (returning) dir = -dir; // walking back → face the way we came

    float3 right = normalize(float3(-dir.z, 0.0f, dir.x));
    pos += right * a.lateralOffset;
    pos.y += push.heightOffset;

    a.posX = pos.x; a.posY = pos.y; a.posZ = pos.z;
    a.heading = atan2(dir.x, dir.z);

    // --- Staffing: present at the workplace when GOING and arrived (progress == 1). Cyclic
    //     agents (test walkers / leisure wanderers) never arrive and never staff anything. ---
    const bool arrived = (!cyclic) && (a.progress >= 0.999f);
    const bool going   = (a.flags & CITIZEN_AGENT_GOING) != 0u;
    if (arrived && going && a.workplaceIndex >= 0 && (uint)a.workplaceIndex < push.workplaceCount)
        InterlockedAdd(g_workplacePresent[a.workplaceIndex], 1u);
    // Same predicate, per agent: bit `id` of the arrived bitset (word id/32). The CPU sums
    // these against the counter as its self-check (ARRIVAL BITS line in AgentManager).
    if (arrived && going)
        InterlockedOr(g_arrivedBits[id >> 5u], 1u << (id & 31u));

    // --- Visibility: cyclic agents always; commuters until they arrive; then LOD distance ---
    bool visible = cyclic || (a.progress < 0.999f);

    // --- LOD selection by FULL 3D distance to the camera eye. XZ-only would keep every
    //     pedestrian at LOD0 when a top-down camera zooms out (height grows, ground
    //     distance does not), which is exactly the case this system exists to cheapen. ---
    uint lod = CITIZEN_LOD_MESH0;
    if (visible)
    {
        float3 d3 = pos - float3(push.camX, push.camY, push.camZ);
        float  d2 = dot(d3, d3);

        if (push.lodFarDist > 0.0f && d2 >= push.lodFarDist * push.lodFarDist)
        {
            visible = false; // beyond the last band → not drawn at all (sim still ran,
                             // so staffing/arrival counters stay exact)
        }
        else if (push.lodBillboardDist > 0.0f && d2 >= push.lodBillboardDist * push.lodBillboardDist)
        {
            lod = CITIZEN_LOD_BILLBOARD;
        }
        else if (push.lodMeshDist > 0.0f && d2 >= push.lodMeshDist * push.lodMeshDist)
        {
            lod = CITIZEN_LOD_MESH1;
        }
    }

    a.flags &= ~(AGENT_VISIBLE_BIT | CITIZEN_AGENT_LOD_MASK);
    if (visible)
    {
        a.flags |= AGENT_VISIBLE_BIT | (lod << CITIZEN_AGENT_LOD_SHIFT);
        // Per-(lod,type) bucket counter — becomes the indirect instance count for that draw.
        uint bucket = CITIZEN_BUCKET_INDEX(lod, a.visualType % CITIZEN_VISUAL_TYPE_COUNT);
        InterlockedAdd(g_typeCount[bucket], 1u);
    }

    g_agents[id] = a;
}
