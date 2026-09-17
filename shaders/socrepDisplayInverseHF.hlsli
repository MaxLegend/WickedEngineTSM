#ifndef SOCREP_DISPLAY_INVERSE_HF
#define SOCREP_DISPLAY_INVERSE_HF

// =============================================================================
// DISPLAY-CHAIN INVERSE (socrep) — write a colour into the HDR scene target so that it lands on
// screen EXACTLY as the display value you asked for.
//
// Pipeline stage: any PIXEL SHADER that renders into the HDR scene target (road / water / ocean
// debug and sketch views). tonemapCS does, per pixel: `c * exposure` -> tone curve -> sRGB encode.
// This is that chain solved backwards:
//     want:  sRGBencode( Tone( c * E ) ) == v      =>     c = ToneInverse( sRGBdecode(v) ) / E
// Both tone curves the game can be set to are analytically invertible:
//   * REINHARD  x/(x+1) = L   ->  x = L / (1 - L)
//   * ACES (the BakingLab fit) is INmat -> RRTAndODTFit -> OUTmat -> saturate; the matrices are
//     inverted by their literal inverses and RRTAndODTFit is a ratio of two quadratics, so its
//     inverse is one quadratic solve.
// Anything else falls back to the exposure divide alone. Values are clamped just under 1: every
// tone curve is asymptotic, so v = 1 has no finite pre-image (and bloom would smear +inf).
//
// Lifted verbatim out of roadSDF_renderPS.hlsl (RoadDebugDisplay) so the water and ocean sketch
// views can hit the same colours the road does — the planning sketch classifies pixels by HUE,
// and an approximate inverse on one producer and an exact one on another would drift apart.
// =============================================================================

// Tonemap ids as GraphicsConfig enumerates them ("tonemap" combo, GraphicsConfig.cpp).
static const uint SOCREP_TONEMAP_REINHARD = 0;
static const uint SOCREP_TONEMAP_ACES     = 4;

// Numerically inverted from the two matrices in tonemapCS.hlsl (det 0.430026 / 1.853591). Sanity
// check if they are ever re-derived: every row of both originals sums to 1, so every row of both
// inverses must sum to 1 as well — which these do to five decimals.
static const float3x3 SocrepACESInputMatInv =
{
	{ 1.76474f, -0.67578f, -0.08896f},
	{-0.14703f,  1.16025f, -0.01322f},
	{-0.03634f, -0.16244f,  1.19877f}
};
static const float3x3 SocrepACESOutputMatInv =
{
	{0.64304f, 0.31119f, 0.04578f},
	{0.05927f, 0.93144f, 0.00929f},
	{0.00596f, 0.06393f, 0.93012f}
};

inline float3 SocrepRRTAndODTFitInverse(float3 y)
{
	// y = (v^2 + 0.0245786 v - 0.000090537) / (0.983729 v^2 + 0.432951 v + 0.238081)
	// => (1 - 0.983729 y) v^2 + (0.0245786 - 0.432951 y) v - (0.000090537 + 0.238081 y) = 0
	float3 a = 1.0f      - 0.983729f * y;
	float3 b = 0.0245786f - 0.432951f * y;
	float3 c = -(0.000090537f + 0.238081f * y);
	float3 disc = max(b * b - 4.0f * a * c, 0.0f);
	// The physical root is the positive one; `a` stays positive for every y a display can hold.
	return (-b + sqrt(disc)) / (2.0f * max(a, 1e-4f));
}

// Display-space colour v (0..1, sRGB-encoded as the screen shows it) -> scene-linear HDR value.
inline float3 SocrepDisplayToScene(float3 v, float exposure, uint tonemapMode)
{
	v = saturate(v);
	float invE = 1.0f / max(exposure, 1e-3f);

	[branch]
	if (tonemapMode == SOCREP_TONEMAP_ACES || tonemapMode == SOCREP_TONEMAP_REINHARD)
	{
		// Undo the display encode. ApplySRGBCurve_Fast in tonemapCS is the 1/2.2 power form, so
		// its inverse is pow(v, 2.2) — matched deliberately, not the piecewise sRGB standard.
		float3 lin = pow(min(v, 0.985f), 2.2f);
		float3 pre;
		[branch]
		if (tonemapMode == SOCREP_TONEMAP_ACES)
		{
			float3 ap1 = mul(SocrepACESOutputMatInv, lin);
			pre = mul(SocrepACESInputMatInv, SocrepRRTAndODTFitInverse(ap1));
		}
		else
		{
			pre = lin / max(1.0f - lin, 1e-3f);      // inverse Reinhard
		}
		return max(pre, 0.0f) * invE;
	}
	return v * invE;   // unknown curve: exposure only
}

#endif // SOCREP_DISPLAY_INVERSE_HF
