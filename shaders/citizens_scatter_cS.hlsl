// =============================================================================
// citizens_scatter_cS.hlsl - GPU citizen simulation, pass 3 of 3 (individual backend).
// One thread per agent: visible agents are compacted into per-visual-type contiguous
// segments of the render-instance buffer (atomic cursor within each type's base from
// the args pass). The renderer then issues one DrawInstancedIndirect per type.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

PUSHCONSTANT(push, CitizensScatterPushConstants);

StructuredBuffer<AgentGPU>             g_agents          : register(t0);
StructuredBuffer<uint>                 g_typeBase        : register(t1);
RWStructuredBuffer<uint>               g_typeCursor      : register(u0);
RWStructuredBuffer<CitizenInstanceGPU> g_renderInstances : register(u1);

static const uint AGENT_VISIBLE_BIT = CITIZEN_AGENT_VISIBLE;

[numthreads(256, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID)
{
    uint id = dtid.x;
    if (id >= push.agentCount)
        return;

    AgentGPU a = g_agents[id];
    if ((a.flags & AGENT_VISIBLE_BIT) == 0u)
        return;

    // Compact into the (lod, visualType) bucket the sim pass picked for this agent.
    uint t      = a.visualType % CITIZEN_VISUAL_TYPE_COUNT;
    uint lod    = (a.flags & CITIZEN_AGENT_LOD_MASK) >> CITIZEN_AGENT_LOD_SHIFT;
    uint bucket = CITIZEN_BUCKET_INDEX(min(lod, (uint)CITIZEN_LOD_COUNT - 1u), t);
    uint local;
    InterlockedAdd(g_typeCursor[bucket], 1u, local);
    uint slot = g_typeBase[bucket] + local;

    CitizenInstanceGPU inst = (CitizenInstanceGPU)0;
    inst.posX = a.posX; inst.posY = a.posY; inst.posZ = a.posZ;
    inst.heading      = a.heading;
    inst.visualType   = a.visualType;
    inst.instanceSeed = a.seed;
    g_renderInstances[slot] = inst;
}
