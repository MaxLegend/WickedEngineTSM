// =============================================================================
// socui_vS.hlsl — Vertex shader (VS stage) for the socrep::ui quad batcher.
// Geometry is CPU-built in logical canvas pixels (parallelograms, ribbons,
// glyphless panels); this stage only maps px -> clip space via push constants,
// so no camera / frame constant buffer is needed in the Compose phase.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocUI.h"

PUSHCONSTANT(push, SocUIPushConstants);

struct VSInput
{
	float2 pos      : POSITION;     // logical canvas pixels
	float2 uv       : TEXCOORD0;
	float4 color    : COLOR0;       // straight RGBA
	uint   texIndex : TEXCOORD1;    // bindless SRV index, or SOCUI_NO_TEXTURE
};

struct VSOutput
{
	float4 svPos    : SV_POSITION;
	float2 uv       : TEXCOORD0;
	float4 color    : COLOR0;
	nointerpolation uint texIndex : TEXCOORD1;
};

VSOutput main(VSInput vsin)
{
	VSOutput vsout;
	vsout.svPos    = float4(vsin.pos * push.scale + push.offset, 0.0f, 1.0f);
	vsout.uv       = vsin.uv;
	vsout.color    = vsin.color;
	vsout.texIndex = vsin.texIndex;
	return vsout;
}
