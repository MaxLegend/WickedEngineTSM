// =============================================================================
// socui_calib_vS.hlsl — Vertex shader (VS stage) of the display-calibration
// preview quad in the Graphics Settings screen (socrep::ui::UIBatch::GradedQuad).
// Same px -> clip mapping as socui_vS; the only reason it exists is that a
// pipeline's push-constant block has to be declared identically in every stage,
// and the calibration PS needs the 48-byte SocUICalibPushConstants.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocUI.h"

PUSHCONSTANT(push, SocUICalibPushConstants);

struct VSInput
{
	float2 pos      : POSITION;     // logical canvas pixels
	float2 uv       : TEXCOORD0;
	float4 color    : COLOR0;       // unused (kept so the socui vertex layout is shared)
	uint   texIndex : TEXCOORD1;    // unused (texture comes from the push constants)
};

struct VSOutput
{
	float4 svPos : SV_POSITION;
	float2 uv    : TEXCOORD0;
};

VSOutput main(VSInput vsin)
{
	VSOutput vsout;
	vsout.svPos = float4(vsin.pos * push.scale + push.offset, 0.0f, 1.0f);
	vsout.uv    = vsin.uv;
	return vsout;
}
