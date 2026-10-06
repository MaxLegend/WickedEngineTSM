// =============================================================================
// socmappreview_vS.hlsl — Vertex shader (VS stage) of the 3D map preview on the Map Settings
// screen (src/cpp/screens/MapPreview.cpp). One CPU-built mesh in "preview units" (the map's
// longer side = 1): terrain grid, diorama skirt and water sheet share this vertex layout.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocMapPreview.h"

PUSHCONSTANT(push, SocMapPreviewPush);

struct VSInput
{
	float3 pos    : POSITION;   // preview units
	float4 normal : NORMAL;     // R8G8B8A8_SNORM (xyz used)
	float4 color  : COLOR0;     // R8G8B8A8_UNORM, sRGB-authored albedo; a = water opacity
};

struct VSOutput
{
	float4 svPos  : SV_POSITION;
	float3 posW   : TEXCOORD0;
	float3 normal : TEXCOORD1;
	float4 color  : COLOR0;
};

VSOutput main(VSInput vsin)
{
	VSOutput vsout;
	vsout.svPos  = mul(mp_viewProj, float4(vsin.pos, 1.0f));
	vsout.posW   = vsin.pos;
	vsout.normal = vsin.normal.xyz;
	vsout.color  = vsin.color;
	return vsout;
}
