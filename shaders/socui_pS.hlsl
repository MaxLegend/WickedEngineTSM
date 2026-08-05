// =============================================================================
// socui_pS.hlsl — Pixel shader (PS stage) for the socrep::ui quad batcher.
// Plain vertex colour, optionally modulated by a bindless texture so icons,
// the minimap and the resource atlas batch in the same draw as colour fills.
// Output matches wi::image BLENDMODE_ALPHA (straight alpha, no premultiply).
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocUI.h"

struct PSInput
{
	float4 svPos    : SV_POSITION;
	float2 uv       : TEXCOORD0;
	float4 color    : COLOR0;
	nointerpolation uint texIndex : TEXCOORD1;
};

float4 main(PSInput psin) : SV_TARGET
{
	float4 col = psin.color;

	[branch]
	if (psin.texIndex != SOCUI_NO_TEXTURE)
	{
		col *= bindless_textures[NonUniformResourceIndex(psin.texIndex)].Sample(sampler_linear_clamp, psin.uv);
	}

	return col;
}
