// =============================================================================
// socviz_vS.hlsl — Vertex shader (VS stage) for the socrep::viz overlay.
// Geometry is fully CPU-tessellated (discs, ribbons, billboards); this stage
// only transforms world-space vertices and forwards shape parameters.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocViz.h"

PUSHCONSTANT(push, SocVizPushConstants);

struct VSInput
{
	float3 pos       : POSITION;     // world space
	float4 shape     : TEXCOORD0;    // u, v, p0, p1
	float4 color     : COLOR0;       // straight RGBA
	uint   typeFlags : TEXCOORD1;    // byte0 shape, byte1 variant, byte2 flags
};

struct VSOutput
{
	float4 svPos : SV_POSITION;
	float4 shape : TEXCOORD0;
	float4 color : COLOR0;
	nointerpolation uint typeFlags : TEXCOORD1;
};

VSOutput main(VSInput vsin)
{
	VSOutput vsout;
	vsout.svPos     = mul(GetCamera().view_projection, float4(vsin.pos, 1.0f));
	vsout.shape     = vsin.shape;
	vsout.color     = vsin.color;
	vsout.typeFlags = vsin.typeFlags;
	return vsout;
}
