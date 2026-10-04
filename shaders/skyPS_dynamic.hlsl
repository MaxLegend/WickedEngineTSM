#define DISABLE_SOFT_SHADOWMAP
#define TRANSPARENT_SHADOWMAP_SECONDARY_DEPTH_CHECK
#include "objectHF.hlsli"
#include "skyHF.hlsli"
#include "fogHF.hlsli"

float4 main(float4 pos : SV_POSITION, float2 clipspace : TEXCOORD) : SV_TARGET
{	
	float4 unprojected = mul(GetCamera().inverse_view_projection, float4(clipspace, 0.0f, 1.0f));
	unprojected.xyz /= unprojected.w;

	const float3 V = normalize(unprojected.xyz - GetCamera().position);
	
	bool highQuality = GetFrame().options & OPTION_BIT_REALISTIC_SKY_HIGH_QUALITY;
	bool perPixelNoise = GetFrame().options & OPTION_BIT_TEMPORALAA_ENABLED;
	bool receiveShadow = GetFrame().options & OPTION_BIT_REALISTIC_SKY_RECEIVE_SHADOW;

	// MODIFY (socrep 2026-10-04): NO SUN DISC IN THE PLANAR REFLECTION PASS.
	// Only CameraComponent::Reflect sets a clip plane, so a non-zero clip_plane identifies the
	// mirrored water camera. The disc is a ~0.5 deg HDR spot; in rtReflection (rendered at 1/2..1/16
	// of the screen) it covers about one texel, and the water reads it through a box-filtered mip
	// chain. Every time the moving sun crossed a texel the reflected blob jumped by a whole coarse-mip
	// texel and its brightness pulsed with the sub-texel coverage — the "flickering glint that cannot
	// keep up with the sun". The water shaders draw the sun as an analytic, anti-aliased specular
	// lobe instead (oceanCDLOD_PS / waterSurfacePS), so the disc here was a second, aliased copy.
	// The forward-scattering halo around the sun lives in the sky LUT and is kept.
	const bool reflectionPass = any(GetCamera().clip_plane != 0);

	// Calculate dynamic sky
	float4 color = float4(GetDynamicSkyColor(pos.xy, V, !reflectionPass, false, false, highQuality, perPixelNoise, receiveShadow), 1);

	color = saturateMediump(color);
	return color;
}
