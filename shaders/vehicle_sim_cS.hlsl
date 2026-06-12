// =============================================================================
// vehicle_sim_cS.hlsl - Per-vehicle GPU integrator with IDM car-following.
//
// Stage 6: Intelligent Driver Model (Treiber et al., 2000)
//   a = a_max * (1 - (v/v0)^4 - (s*/s)^2)
//   s* = s0 + v*T + (v*Δv) / (2*sqrt(a*b))
//
// Position/speed/distance integrated on GPU; CPU only does routing decisions.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Traffic.h"

PUSHCONSTANT(push, VehicleSimPushConstants);

RWStructuredBuffer<VehicleInstanceGPU> g_vehicles : register(u0);
StructuredBuffer<LaneEdgeGPU>          g_edges    : register(t0);

// IDM tuning
static const float IDM_MIN_GAP       = 2.0f;   // s0 — minimum stopping distance (m)
static const float IDM_TIME_HEADWAY  = 1.5f;   // T — safe time headway (s)
static const float IDM_DELTA         = 4.0f;   // acceleration exponent

[numthreads(256, 1, 1)]
void main(uint3 dtid : SV_DispatchThreadID)
{
    if (dtid.x >= push.instanceCount)
        return;

    VehicleInstanceGPU v = g_vehicles[dtid.x];

    const bool alive = (v.flags & 1u) != 0u;
    if (!alive || v.edgeIndex >= push.edgeCount) {
        g_vehicles[dtid.x] = v;
        return;
    }

    LaneEdgeGPU edge = g_edges[v.edgeIndex];

    const float dt = push.deltaTime * push.timeScale;

    // ---- IDM acceleration ----
    float v_speed = max(0.0f, v.speed);
    float v0      = max(0.1f, v.targetSpeed);
    float a_max   = max(0.1f, v.acceleration);
    float b_max   = max(0.1f, v.braking);

    // Default = free-flow term only
    float idmAccel = a_max * (1.0f - pow(v_speed / v0, IDM_DELTA));

    // Interaction term if a leader is present (leadDistance < 1e8)
    if (v.leadDistance < 1.0e8f) {
        float dv     = v_speed - v.leadSpeed;
        float s      = max(0.1f, v.leadDistance);
        float s_star = IDM_MIN_GAP
                     + v_speed * IDM_TIME_HEADWAY
                     + (v_speed * dv) / (2.0f * sqrt(a_max * b_max));
        s_star       = max(IDM_MIN_GAP, s_star);
        idmAccel    -= a_max * (s_star / s) * (s_star / s);
    }

    // Mandatory stop request (red light / yield) — apply braking-to-stop at edge end
    if ((v.flags & 4u) != 0u) {
        float distToEnd = max(0.0f, edge.length - v.distanceOnEdge);
        if (distToEnd > 0.01f) {
            float reqB = (v_speed * v_speed) / (2.0f * distToEnd);
            if (reqB > 0.5f * b_max) idmAccel = min(idmAccel, -reqB);
        } else {
            idmAccel = -b_max; // already at stop line
        }
    }

    idmAccel = clamp(idmAccel, -b_max, a_max);

    v.speed = max(0.0f, v_speed + idmAccel * dt);
    v.distanceOnEdge += v.speed * dt;

    // Clamp at edge end so CPU brain can pop next edge
    if (v.distanceOnEdge >= edge.length) {
        v.distanceOnEdge = edge.length;
    }

    // Evaluate pose
    float t = (edge.length > 0.001f) ? saturate(v.distanceOnEdge / edge.length) : 0.0f;
    float3 pos = BezEval3(edge, t);
    float3 tng = BezDeriv3(edge, t);
    float  yaw = (dot(tng, tng) > 1e-6f) ? atan2(tng.x, tng.z) : v.heading;

    v.posX       = pos.x;
    v.posY       = pos.y;
    v.posZ       = pos.z;
    v.heading    = yaw;
    v.edgeLength = edge.length;

    g_vehicles[dtid.x] = v;
}
