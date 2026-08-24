// Vertex shader — VSM (virtual shadow map) page clear.
//
// The page pool's render pass uses LoadOp::LOAD, because every page that is NOT being refilled
// this frame must keep its cached depth — that cache is the entire point of the technique. So the
// pages that ARE being refilled have to be cleared explicitly first.
//
// One full-viewport triangle per instance, routed to viewport = SV_InstanceID, clears a whole
// batch of page viewports in a single draw. z = 0 is the reverse-Z far plane, matching the clear
// value the cascade atlas uses. Paired with a depth-only PSO (no pixel shader, depth func ALWAYS,
// depth write ALL).
#include "globals.hlsli"

struct VSOut
{
	float4 pos : SV_POSITION;
	uint vp : SV_ViewportArrayIndex;
};

VSOut main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
	VSOut Out;
	vertexID_create_fullscreen_triangle(vertexID, Out.pos); // writes z = 0
	Out.vp = instanceID;
	return Out;
}
