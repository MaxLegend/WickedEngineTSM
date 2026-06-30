// =============================================================================
// socviz_pS.hlsl — Pixel shader (PS stage) for the socrep::viz overlay.
// All styling happens here: SDF evaluation with fwidth() anti-aliasing,
// soft brush discs with bright rims, dash / chevron scrolling on ribbons,
// and billboard markers (dot / ring / diamond / square / reticle / cross).
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_SocViz.h"

PUSHCONSTANT(push, SocVizPushConstants);

struct PSInput
{
	float4 svPos : SV_POSITION;
	float4 shape : TEXCOORD0;    // u, v, p0, p1
	float4 color : COLOR0;
	nointerpolation uint typeFlags : TEXCOORD1;
};

// 1 inside the band [lo, hi] with AA-soft edges (w = pixel footprint of x)
inline float aa_band(float x, float lo, float hi, float w)
{
	return saturate((x - lo) / max(w, 1e-5)) * saturate((hi - x) / max(w, 1e-5));
}

float4 main(PSInput psin) : SV_TARGET
{
	const uint shape   = psin.typeFlags & 0xFFu;
	const uint variant = (psin.typeFlags >> 8u) & 0xFFu;
	const uint flags   = (psin.typeFlags >> 16u) & 0xFFu;

	const float u  = psin.shape.x;
	const float v  = psin.shape.y;
	const float p0 = psin.shape.z;
	const float p1 = psin.shape.w;

	float4 col = psin.color;
	float alpha = 1.0f;

	[branch]
	switch (shape)
	{
	default:
	case SOCVIZ_SHAPE_SOLID:
	{
		break;
	}

	case SOCVIZ_SHAPE_BRUSH:
	{
		// u: 0 at center → 1 at edge. Soft translucent fill + bright rim at the edge.
		const float w    = fwidth(u);
		const float rimW = max(p0, w * 2.0f);                      // rim band width (fraction)
		const float fill = saturate((1.0f - u) / max(w, 1e-5));    // hard AA cut at u = 1
		const float rim  = aa_band(u, 1.0f - rimW, 1.0f, w);
		// fill fades slightly toward the edge for a "pool of light" look
		const float fillGrad = lerp(1.0f, 0.55f, smoothstep(0.0f, 1.0f, u));
		alpha = fill * max(p1 * fillGrad, rim);
		// brighten rim color toward white for a hot edge
		col.rgb = lerp(col.rgb, lerp(col.rgb, float3(1, 1, 1), 0.35f), rim);
		break;
	}

	case SOCVIZ_SHAPE_RING:
	{
		// Annulus between p0 (inner frac) and 1.0 (outer), AA on both edges.
		const float w = fwidth(u);
		alpha = aa_band(u, p0, 1.0f, w);
		// subtle radial gradient: brighter at outer edge
		alpha *= lerp(0.75f, 1.0f, saturate((u - p0) / max(1.0f - p0, 1e-4)));
		break;
	}

	case SOCVIZ_SHAPE_STRIPE:
	{
		// u = meters along ribbon, v = across in -1..1, p0 = dash period (m), p1 = scroll speed (m/s)
		const float wv = fwidth(v);
		alpha = saturate((1.0f - abs(v)) / max(wv, 1e-5));         // AA side edges

		[branch]
		if (p0 > 0.001f)
		{
			float k = (u - push.time * p1) / p0;                   // dash phase
			if (flags & SOCVIZ_FLAG_CHEVRON)
				k += abs(v) * 0.5f;                                // skew phase by |v| → V-shaped arrows
			const float duty = 0.5f;
			const float fr = frac(k);
			const float wk = fwidth(k);
			// AA dash mask: band [0, duty] of frac(k)
			float dash = aa_band(fr, 0.0f, duty, wk);
			// handle wrap seam: also test fr-1 window
			dash = max(dash, aa_band(fr - 1.0f, 0.0f, duty, wk));
			alpha *= dash;
		}
		break;
	}

	case SOCVIZ_SHAPE_MARKER:
	{
		// uv in -1..1 billboard space
		const float r = length(float2(u, v));
		const float w = max(fwidth(r), 1e-4);
		const float thick = max(p1, w * 2.0f);

		[branch]
		switch (variant)
		{
		default:
		case SOCVIZ_MARKER_DOT:
		{
			// hot core + soft falloff halo (p0 = softness exponent)
			const float core = 1.0f - smoothstep(0.0f, 0.35f, r);
			const float halo = pow(saturate(1.0f - r), max(p0, 1.0f));
			alpha = saturate(core + halo * 0.6f);
			col.rgb = lerp(col.rgb, float3(1, 1, 1), core * 0.5f);
			break;
		}
		case SOCVIZ_MARKER_RING:
		{
			alpha = aa_band(r, 0.8f - thick, 0.8f, w);
			break;
		}
		case SOCVIZ_MARKER_DIAMOND:
		{
			const float d = abs(u) + abs(v);                       // L1 norm → diamond
			const float wd = max(fwidth(d), 1e-4);
			alpha = aa_band(d, 0.85f - thick, 0.85f, wd);
			alpha = max(alpha, (1.0f - smoothstep(0.0f, 0.30f, d)) * 0.9f); // soft core dot
			break;
		}
		case SOCVIZ_MARKER_SQUARE:
		{
			const float d = max(abs(u), abs(v));                   // Linf norm → square
			const float wd = max(fwidth(d), 1e-4);
			alpha = aa_band(d, 0.85f - thick, 0.85f, wd);
			break;
		}
		case SOCVIZ_MARKER_RETICLE:
		{
			// ring + 4 cross ticks that stop short of the center (selection target)
			const float ring = aa_band(r, 0.72f - thick, 0.72f, w);
			const float armW = max(0.08f, fwidth(u) * 1.5f);
			const float horiz = aa_band(abs(v), 0.0f, armW, fwidth(v)) * aa_band(abs(u), 0.38f, 1.0f, fwidth(u));
			const float vert  = aa_band(abs(u), 0.0f, armW, fwidth(u)) * aa_band(abs(v), 0.38f, 1.0f, fwidth(v));
			alpha = saturate(ring + horiz + vert);
			break;
		}
		case SOCVIZ_MARKER_CROSS:
		{
			const float armW = max(0.10f, fwidth(u) * 1.5f);
			const float horiz = aa_band(abs(v), 0.0f, armW, fwidth(v));
			const float vert  = aa_band(abs(u), 0.0f, armW, fwidth(u));
			alpha = saturate(horiz + vert) * aa_band(r, 0.0f, 1.0f, w);
			break;
		}
		}
		break;
	}
	}

	if (flags & SOCVIZ_FLAG_PULSE)
	{
		alpha *= 0.75f + 0.25f * sin(push.time * 4.0f);
	}

	col.a = saturate(col.a * alpha * push.globalOpacity);
	if (col.a < 0.002f)
		discard;

	// Keep the overlay from "contributing to lighting": clamping the color to LDR
	// (<=1) stops bright primitives / additive rims from feeding the HDR bloom &
	// auto-exposure. Enable contributeLighting to let them bloom again.
	if (push.contributeLighting == 0u)
		col.rgb = saturate(col.rgb);

	// premultiply for both ALPHA (src=ONE, dst=INV_SRC_ALPHA) and ADDITIVE (src=ONE, dst=ONE)
	col.rgb *= col.a;
	return col;
}
