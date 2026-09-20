// =============================================================================
// socui_calib_pS.hlsl — Pixel shader (PS stage) of the display-calibration
// preview in the Graphics Settings screen.
//
// The settings screen is a flat 2D menu — there is no 3D frame to look at while
// the player drags Exposure / Brightness / Contrast / Saturation / Gamma. This
// shader re-plays the DISPLAY part of the engine's chain on a static picture so
// the sliders can be judged live, in the same order the real frame gets it:
//
//   tonemapCS.hlsl:  radiance * exposure -> tone curve -> ApplySRGBCurve_Fast
//                    -> (c - 0.5) * contrast + 0.5 + brightness
//                    -> saturationMatrix(saturation)
//   socgamma_cS:     pow(c, 1 / gamma)                       (AfterTonemap)
//
// The picture is display-referred (8-bit sRGB), so "exposure" cannot be exact:
// it is applied as a linear gain RELATIVE to the reference exposure the picture
// was authored for (exposureScale = exposure / 2.6) between an sRGB decode and
// re-encode, with a Reinhard roll-off so pushing exposure up brightens the way a
// tone-mapped frame does instead of clipping flat. Everything after the encode
// is the engine's own arithmetic, taken from tonemapCS.hlsl / socgamma_cS.hlsl.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocUI.h"

PUSHCONSTANT(push, SocUICalibPushConstants);

struct PSInput
{
	float4 svPos : SV_POSITION;
	float2 uv    : TEXCOORD0;
};

float4 main(PSInput psin) : SV_TARGET
{
	float3 c = bindless_textures[NonUniformResourceIndex(push.texIndex)].Sample(sampler_linear_clamp, psin.uv).rgb;

	// Exposure: decode, gain relative to the reference, tone roll-off, re-encode.
	// At exposureScale == 1 the picture passes through unchanged (x / (1 + x) is
	// undone by the matching inverse), so the default exposure shows it as authored.
	float3 lin = RemoveSRGBCurve_Fast(c);
	lin = lin / max(1e-4, 1.0 - lin * 0.999);   // inverse Reinhard: picture -> "radiance"
	lin *= push.exposureScale;
	lin = lin / (1.0 + lin);                     // Reinhard, as tonemapCS' default curve
	c = ApplySRGBCurve_Fast(saturate(lin));

	// tonemapCS.hlsl display-space stage (verbatim arithmetic).
	c = (c - 0.5) * push.contrast + 0.5 + push.brightness;
	c = (float3)mul(saturationMatrix((half)push.saturation), (half3)c);

	// socgamma_cS.hlsl display gamma.
	c = pow(saturate(c), push.invGamma);

	return float4(c, 1.0);
}
