// ============================================================================
// CLOUD VERTEX SHADER  (pipeline stage: VERTEX)
// Emits a single fullscreen triangle at the far plane (reversed-Z: z=0). The PS
// raymarches the cloud slab for every sky pixel. Depth test EQUAL-far masks the
// pass to sky-only pixels (geometry depth != 0 -> early-z rejects).
// ============================================================================

#include "globals.hlsli"

struct CloudVSOut
{
    float4 pos : SV_POSITION;
    float2 uv  : TEXCOORD0;
};

CloudVSOut main(uint vertexID : SV_VertexID)
{
    CloudVSOut output;
    vertexID_create_fullscreen_triangle(vertexID, output.pos, output.uv);
    return output;
}
