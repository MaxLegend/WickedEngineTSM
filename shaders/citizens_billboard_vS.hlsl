// =============================================================================
// citizens_billboard_vS.hlsl - Vertex shader, citizen LOD2 (2D impostor).
// STAGE: Vertex. Procedural 6-vertex quad (no vertex buffer, no index buffer),
// one quad per compacted instance of a (LOD2, visualType) bucket.
//
// Y-axis billboard: the quad spins around world +Y to face the camera but stays
// upright, which is what a pedestrian impostor wants (a full spherical billboard
// would lie down under a top-down city camera). Feet sit at the instance position.
// Pairs with citizens_billboard_pS.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Citizens.h"

PUSHCONSTANT(push, CitizensBillboardPushConstants);

StructuredBuffer<CitizenInstanceGPU> g_instances : register(t10);
StructuredBuffer<uint>               g_typeBase  : register(t12);

// Two triangles: (0,0) (1,0) (1,1) / (0,0) (1,1) (0,1) in [across, up] corner space.
static const float2 kBillboardCorners[6] = {
    float2(0, 0), float2(1, 0), float2(1, 1),
    float2(0, 0), float2(1, 1), float2(0, 1)
};

struct VSOutput {
    float4 svPos    : SV_POSITION;
    float3 worldPos : TEXCOORD0;
    float3 normal   : TEXCOORD1;
    float2 uv       : TEXCOORD2;   // u: 0 left → 1 right, v: 0 top → 1 feet
    nointerpolation uint visualType : TEXCOORD3;
};

VSOutput main(uint vid : SV_VertexID, uint iid : SV_InstanceID)
{
    VSOutput o;

    // SV_InstanceID is 0-based per draw; add the GPU-computed per-bucket base offset.
    uint instIdx = g_typeBase[push.bucketIndex] + iid;
    CitizenInstanceGPU inst = g_instances[instIdx];

    float2 c = kBillboardCorners[vid % 6u];

    float3 feet = float3(inst.posX, inst.posY, inst.posZ);

    // Face the camera around Y only.
    float3 toCam = GetCamera().position - feet;
    toCam.y = 0.0f;
    float  len   = length(toCam);
    float3 fwd   = (len > 1e-4f) ? (toCam / len) : float3(0, 0, 1);
    float3 right = normalize(cross(float3(0, 1, 0), fwd));

    float3 world = feet
                 + right * ((c.x - 0.5f) * push.halfWidth * 2.0f)
                 + float3(0, 1, 0) * (c.y * push.height);

    // Slightly rounded normal (card bent toward the camera at the silhouette edges) so the
    // impostor does not read as a flat cut-out when the sun grazes it.
    float3 n = normalize(fwd * 1.0f + right * ((c.x - 0.5f) * 0.9f) + float3(0, 0.25f, 0));

    o.worldPos   = world;
    o.svPos      = mul(GetCamera().view_projection, float4(world, 1.0f));
    o.normal     = n;
    o.uv         = float2(c.x, 1.0f - c.y);
    o.visualType = inst.visualType;
    return o;
}
