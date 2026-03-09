// ============================================================================
// WATER WETMAP UPDATE COMPUTE SHADER
// Updates terrain wetmap based on GPU water simulation height texture
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_WaterWetmap.h"

PUSHCONSTANT(push, WaterWetmapPushConstants);

[numthreads(64, 1, 1)]
void main(uint DTid : SV_DispatchThreadID)
{
    ShaderMeshInstance meshinstance = load_instance(push.instanceID);
    ShaderGeometry geometry = load_geometry(meshinstance.geometryOffset);
    if (geometry.vb_pos_wind < 0)
        return;

    // Read terrain vertex world position
    Buffer<float4> vb_pos_wind = bindless_buffers_float4[descriptor_index(geometry.vb_pos_wind)];
    float3 world_pos = vb_pos_wind[DTid].xyz;
    world_pos = mul(meshinstance.transform.GetMatrix(), float4(world_pos, 1)).xyz;

    // Convert world XZ to water grid UV [0,1]
    float2 gridUV = float2(
        (world_pos.x - push.gridOriginX) / push.gridWorldSizeX,
        (world_pos.z - push.gridOriginZ) / push.gridWorldSizeZ
    );

    RWBuffer<float> wetmap = bindless_rwbuffers_float[descriptor_index(push.wetmapDescriptor)];
    float prev = wetmap[DTid];
    float current = prev;

    // Check if UV is within water grid
    if (is_saturated(float3(gridUV, 0.5)))
    {
        // Sample water depth from height texture (.x = depth, .y = velocity)
        float waterDepth = 0.0;
        if (push.waterHeightTexIndex >= 0)
        {
            Texture2D<float2> waterFlowTex = bindless_textures_float2[descriptor_index(push.waterHeightTexIndex)];
            waterDepth = waterFlowTex.SampleLevel(sampler_linear_clamp, gridUV, 0).x;
        }

        if (waterDepth > 0.001)
        {
            // Smooth wet transition: deeper = wetter, threshold controls sensitivity
float wetIntensity = smoothstep(0.0, push.wetDepthThreshold, waterDepth);
float targetWet = wetIntensity * 0.60;
current = lerp(prev, targetWet, saturate(GetDeltaTime() * push.wetSpeed));
        }
        else
        {
            // Gradual drying
            current = lerp(prev, 0.0, saturate(GetDeltaTime() * push.drySpeed));
        }
    }
    else
    {
        // Outside grid: dry out
        current = lerp(prev, 0.0, saturate(GetDeltaTime() * push.drySpeed));
    }

    wetmap[DTid] = saturate(current);
}
