// ============================================================================
// OCEAN WETMAP UPDATE COMPUTE SHADER
// Marks terrain vertices as wet based on proximity to ocean level (world Y=0).
// Used instead of waterWetmapUpdateCS for the ocean, which has no GPU grid.
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_OceanWetmap.h"

PUSHCONSTANT(push, OceanWetmapPushConstants);

[numthreads(64, 1, 1)]
void main(uint DTid : SV_DispatchThreadID)
{
  ShaderMeshInstance meshinstance = load_instance(push.instanceID);
    ShaderGeometry geometry = load_geometry(meshinstance.geometryOffset);
    if (geometry.vb_pos_wind < 0)
        return;

    Buffer<float4> vb_pos_wind = bindless_buffers_float4[descriptor_index(geometry.vb_pos_wind)];
    float3 world_pos = vb_pos_wind[DTid].xyz;
    world_pos = mul(meshinstance.transform.GetMatrix(), float4(world_pos, 1)).xyz;

    RWBuffer<float> wetmap = bindless_rwbuffers_float[descriptor_index(push.wetmapDescriptor)];
    float prev    = wetmap[DTid];
    float current = prev;

    float heightAboveOcean = world_pos.y - push.oceanLevel;
    // Wave crest reach: areas within waveAmplitude of ocean level get periodically covered
    float waveReach = max(push.waveAmplitude, 0.0f);

    if (heightAboveOcean <= 0.0f)
    {
        // Fully submerged — cap at 0.6 to match WaterRenderer wetmap
        current = lerp(prev, 0.6f, saturate(GetDeltaTime() * push.wetSpeed));
    }
    else if (heightAboveOcean < waveReach)
    {
        // Within wave reach — wet proportionally to distance from ocean level
        float t = 1.0f - (heightAboveOcean / waveReach);
        t = t * t;
        current = lerp(prev, t * 0.6f, saturate(GetDeltaTime() * push.wetSpeed));
    }
    else if (heightAboveOcean < push.shoreHeight)
    {
        // Shore zone beyond wave reach — gentle wet fade
        float t = 1.0f - (heightAboveOcean / push.shoreHeight);
        t = t * t;
        current = lerp(prev, t * 0.54f, saturate(GetDeltaTime() * push.wetSpeed));
    }
    else
    {
        current = lerp(prev, 0.0f, saturate(GetDeltaTime() * push.drySpeed));
    }

    wetmap[DTid] = saturate(current);
}
