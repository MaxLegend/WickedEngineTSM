// =============================================================================
// socmappreview_pS.hlsl — Pixel shader (PS stage) of the 3D map preview on the Map Settings
// screen (src/cpp/screens/MapPreview.cpp).
//
// Deliberately simple and cheap — it is a menu preview, not the game's terrain shader:
//   * albedo = the CPU hypsometric colour (sRGB-authored, decoded to linear here);
//   * one directional sun (Lambert) + hemispheric sky/ground ambient;
//   * mode 0 (terrain/skirt): topographic contour lines every mp_contourInterval metres, kept one
//     pixel wide by fwidth and faded out where they would crowd into a solid smear;
//   * mode 1 (water sheet): vertex alpha + Schlick fresnel opacity + a Blinn sun glint;
//   * mode 2 (mesh grid, Map Settings "Wireframe"): the COARSE grid that stands for the mesh
//     downsample — flat face normals + analytic triangle edges (quad edges + split diagonal);
//   * distance haze towards the panel colour, then sRGB encode (the target is RGBA8 UNORM that
//     the UI samples as-is, like every other menu texture).
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocMapPreview.h"

PUSHCONSTANT(push, SocMapPreviewPush);

struct PSInput
{
	float4 svPos  : SV_POSITION;
	float3 posW   : TEXCOORD0;
	float3 normal : TEXCOORD1;
	float4 color  : COLOR0;
};

// Coarse-grid coordinate of a point: one unit per wire cell, the narrower last strip (grid size not
// a multiple of the step) stretched onto one unit so its diagonal stays u + v = integer.
float WireCoord(float p, float origin, float cell, float fullCells, float gridEnd)
{
	const float u         = (p - origin) / cell;
	const float lastStart = origin + fullCells * cell;
	return (u > fullCells) ? fullCells + (p - lastStart) / max(gridEnd - lastStart, 1e-6f) : u;
}

float4 main(PSInput psin) : SV_TARGET
{
	float3 N = normalize(psin.normal);
	[branch]
	if (push.mode == 2)
	{
		// Mesh-grid mode draws the COARSE triangles — flat per-face normals make their facets
		// visible (smooth vertex normals would hide exactly what the setting changes).
		N = normalize(cross(ddy(psin.posW), ddx(psin.posW)));
		N = (N.y < 0.0f) ? -N : N;
	}
	const float3 V = normalize(mp_eyePos - psin.posW);
	const float3 L = mp_sunDir.xyz;

	const float3 albedo  = RemoveSRGBCurve_Fast(psin.color.rgb);
	const float  ndl     = saturate(dot(N, L));
	const float  hemi    = saturate(N.y * 0.5f + 0.5f);
	const float3 ambient = lerp(mp_groundAmbient.rgb, mp_skyAmbient.rgb, hemi);
	float3 lit   = albedo * (ambient + mp_sunColor.rgb * ndl);
	float  alpha = 1.0f;

	[branch]
	if (push.mode == 0)
	{
		[branch]
		if (mp_contourInterval > 0.0f)
		{
			// Distance (in line pitches) to the nearest contour, divided by its screen derivative
			// → a constant one-pixel line at every zoom level. When lines crowd (pitch < ~4 px)
			// they fade instead of turning the slope into a solid dark band.
			const float hm      = psin.posW.y * mp_unitsToMetres / mp_contourInterval;
			const float w       = max(fwidth(hm), 1e-5f);
			const float d       = abs(frac(hm + 0.5f) - 0.5f) / w;
			const float contour = (1.0f - saturate(d)) * saturate(1.5f - w * 4.0f);
			lit *= 1.0f - contour * mp_contourStrength;
		}
	}
	else if (push.mode == 2)
	{
		// Triangle edges of the coarse grid, analytically: quad edges at integer u / v and the
		// split diagonal (vertex (i+1,j) to (i,j+1)) at integer u + v. Divided by the screen
		// derivative → constant pixel width at any zoom (≈2 target px = 1 screen px after the
		// 2× supersample resolve). The diagonal is drawn lighter so the quads still read.
		const float u = WireCoord(psin.posW.x, mp_wireA.x, mp_wireA.z, mp_wireB.x, mp_wireB.z);
		const float v = WireCoord(psin.posW.z, mp_wireA.y, mp_wireA.w, mp_wireB.y, mp_wireB.w);
		const float3 g  = float3(u, v, u + v);
		const float3 fw = max(fwidth(g), 1e-5f);
		const float3 d  = abs(frac(g + 0.5f) - 0.5f) / fw;
		const float  edge = 1.0f - saturate(min(d.x, d.y) - 1.0f);
		const float  diag = (1.0f - saturate(d.z - 0.75f)) * 0.55f;
		const float  wire = max(edge, diag);
		lit = lerp(lit * 1.08f, float3(0.020f, 0.016f, 0.012f), wire);
	}
	else
	{
		const float  ndv  = saturate(dot(N, V));
		const float  fres = pow(1.0f - ndv, 5.0f);
		alpha = saturate(psin.color.a + fres * push.waterFresnel);
		const float3 H    = normalize(L + V);
		const float  spec = pow(saturate(dot(N, H)), 96.0f) * push.waterSpecular;
		lit += mp_sunColor.rgb * spec;
	}

	// Aerial haze with distance from the eye (preview units) — gives the diorama depth.
	const float dist = length(mp_eyePos - psin.posW);
	const float haze = saturate((dist - mp_hazeNear) / max(mp_hazeFar - mp_hazeNear, 1e-4f)) * mp_hazeColor.a;
	lit = lerp(lit, mp_hazeColor.rgb, haze);

	return float4(ApplySRGBCurve_Fast(saturate(lit)), alpha);
}
