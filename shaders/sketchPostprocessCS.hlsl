// =============================================================================
// sketchPostprocessCS.hlsl — PLANNING-MODE SKETCH (socrep 2026-09-14, categories 2026-09-15)
// Compute Stage: full-screen post-process, one thread per output pixel.
//
// Turns the finished, tonemapped frame into an ink survey drawing on cream paper:
//   * INK LINES   — silhouettes (relative linear-depth jumps, and anything next to the sky) and
//                   creases (the depth Laplacian: a fold between two planes has no depth jump but
//                   a kink in the depth gradient);
//   * CONTOURS    — iso-lines of the reconstructed world height on up-facing surfaces, which is
//                   what a surveyor's plan draws the relief with; suppressed where the ground is
//                   flat (a line there would be kilometres wide) and where it is so steep that the
//                   lines would merge into a smear;
//   * HATCHING    — diagonal strokes by darkness of the lit frame (one, two, then three
//                   directions), with a coarse "hand pressure" modulation;
//   * PAPER       — cream ground with grain (the grid paper was dropped: it fought every line);
//   * CATEGORIES  — the part a screen-space filter cannot see on its own. In planning mode the
//                   producers paint themselves in flat, display-exact CATEGORY colours
//                   (socrepSketchHF.hlsli) and this pass classifies every pixel by hue:
//                     ROAD  — kerb lines where the colour stops, bare paper inside, no contours;
//                     WATER — a light wash, horizontal ripple strokes, a shoreline line;
//                     MARK  — any other chromatic pixel (building holograms, road previews,
//                             planned roads, viz markers): a wash of its own colour plus a dark
//                             OUTLINE of that colour where it meets anything else.
//                   Categories are read at the UNWOBBLED pixel with point loads, so a 1-2 px
//                   preview edge line survives (the bilinear, wobbled read below is for the
//                   sketch geometry only — it used to smear thin marks below the accent gate).
// The sky is bare paper. Ink fades toward the horizon (a distant ridge is a lighter line).
// All sketch lookups are offset by a slow low-frequency wobble so the lines are drawn by a hand,
// not a plotter; the WRITE position is never offset, so nothing swims.
//
// Reads: a COPY of the last post-process RT (this pass writes that RT in place), the resolved
// raw depth (REVERSED Z: 0 = sky). Needs BindCommonResources + BindCameraCB (world reconstruction).
// =============================================================================
#include "globals.hlsli"
#include "ShaderInterop_Sketch.h"
#include "socrepSketchHF.hlsli"

ConstantBuffer<SketchConstants> sk : register(b3); // SKETCH_CBSLOT

static const float3 kPaper     = float3(0.965f, 0.952f, 0.905f);   // cream
static const float3 kInk       = float3(0.130f, 0.170f, 0.300f);   // navy drawing ink
static const float3 kWaterWash = float3(0.640f, 0.790f, 0.900f);   // light blue wash (water body)
static const float3 kWaterInk  = float3(0.170f, 0.300f, 0.520f);   // blue ink (ripples, shoreline)
static const float3 kRoadPaper = float3(0.985f, 0.980f, 0.955f);   // a touch lighter than the paper

float sk_hash(float2 p)
{
	p = frac(p * float2(123.34f, 456.21f));
	p += dot(p, p + 45.32f);
	return frac(p.x * p.y);
}
// Value noise, [0,1], smooth — the pen wobble and the hand-pressure modulation.
float sk_noise(float2 p)
{
	const float2 i = floor(p), f = frac(p);
	const float2 u = f * f * (3.0f - 2.0f * f);
	const float a = sk_hash(i), b = sk_hash(i + float2(1, 0)), c = sk_hash(i + float2(0, 1)), d = sk_hash(i + float2(1, 1));
	return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

float sk_depth(int2 pd)
{
	pd = clamp(pd, int2(0, 0), int2(sk.depth_resolution) - 1);
	return bindless_textures[descriptor_index(sk.depth_srv)].Load(int3(pd, 0)).r;
}
float3 sk_world(int2 pd, float z)
{
	const float2 uvd = (float2(pd) + 0.5f) * sk.depth_resolution_rcp;
	return reconstruct_position(uvd, z, GetCamera().inverse_view_projection);
}
float sk_linear(float z)
{
	return (z > 0.0f) ? compute_lineardepth(z) : 1e6f;   // reversed Z: 0 = far plane = sky
}
// Unfiltered colour of one output pixel (the category read — never wobbled, never bilinear).
float3 sk_color(int2 p)
{
	p = clamp(p, int2(0, 0), int2(sk.resolution) - 1);
	return saturate(bindless_textures[descriptor_index(sk.color_srv)].Load(int3(p, 0)).rgb);
}
// One pen stroke of a hatch family: h = position inside the period [0,1), w = line width as a
// fraction of the period. Anti-aliased on its own width.
float sk_stroke(float h, float w)
{
	const float d = min(h, 1.0f - h);
	return 1.0f - smoothstep(w * 0.5f, w, d);
}

[numthreads(SKETCH_GROUPSIZE, SKETCH_GROUPSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
	if (any(DTid.xy >= sk.resolution))
		return;
	const int2 pix = int2(DTid.xy);
	RWTexture2D<float4> outTex = bindless_rwtextures[descriptor_index(sk.output_uav)];

	// PEN WOBBLE — the lookup drifts by up to wobble_px on a ~65 px feature, slowly animated; the
	// output pixel stays put.
	const float2 wob = (float2(sk_noise(float2(pix) * 0.015f + sk.time * 0.05f),
	                           sk_noise(float2(pix) * 0.015f + 37.0f - sk.time * 0.04f)) - 0.5f) * 2.0f * sk.wobble_px;
	const float2 uvS = (float2(pix) + 0.5f + wob) * sk.resolution_rcp;
	const int2   pd  = clamp(int2(floor(uvS * float2(sk.depth_resolution))), int2(0, 0), int2(sk.depth_resolution) - 1);

	const float z   = sk_depth(pd);
	const bool  sky = (z <= 0.0f);

	const float3 col = bindless_textures[descriptor_index(sk.color_srv)].SampleLevel(sampler_linear_clamp, saturate(uvS), 0).rgb;
	const float  lum = dot(saturate(col), float3(0.299f, 0.587f, 0.114f));

	// --- CATEGORY (unwobbled, point loads) ----------------------------------------------------
	// This pixel and its 8 neighbours: the neighbours give the OUTLINE (a category boundary) and,
	// for a MARK boundary, the colour the outline is drawn in. Taken 2 px out so the line is two
	// pixels wide on either side — a survey outline, not a hairline.
	const float3 col0 = sk_color(pix);
	const uint   cat  = sky ? SKETCH_CAT_NONE : SketchClassify(col0, sk.accent_saturation);
	uint   edgeCat  = SKETCH_CAT_NONE;   // the OTHER category across the boundary (highest wins)
	float3 edgeCol  = col0;              // colour of the mark side of the boundary
	bool   catEdge  = false;
	{
		const int2 offs[8] = { int2(2, 0), int2(-2, 0), int2(0, 2), int2(0, -2),
		                       int2(2, 2), int2(-2, 2), int2(2, -2), int2(-2, -2) };
		[unroll]
		for (int k = 0; k < 8; ++k)
		{
			const float3 cn = sk_color(pix + offs[k]);
			const uint   kn = SketchClassify(cn, sk.accent_saturation);
			if (kn != cat)
			{
				catEdge = true;
				if (kn > edgeCat) { edgeCat = kn; if (kn == SKETCH_CAT_MARK) edgeCol = cn; }
			}
		}
		if (cat == SKETCH_CAT_MARK) edgeCol = col0;
	}
	const bool flatCat = (cat == SKETCH_CAT_ROAD) || (cat == SKETCH_CAT_WATER);

	// --- Geometry around the pixel (depth resolution) ----------------------------------------
	const float zR = sk_depth(pd + int2(1, 0)), zL = sk_depth(pd - int2(1, 0));
	const float zD = sk_depth(pd + int2(0, 1)), zU = sk_depth(pd - int2(0, 1));
	const float lin  = sk_linear(z);
	const float linR = sk_linear(zR), linL = sk_linear(zL), linD = sk_linear(zD), linU = sk_linear(zU);
	const float3 P  = sk_world(pd, z);
	const float3 PR = sk_world(pd + int2(1, 0), zR), PL = sk_world(pd - int2(1, 0), zL);
	const float3 PD = sk_world(pd + int2(0, 1), zD), PU = sk_world(pd - int2(0, 1), zU);
	// Normal from the nearer-in-depth neighbour on each axis so a silhouette does not smear it.
	const float3 dX = (abs(linR - lin) < abs(linL - lin)) ? (PR - P) : (P - PL);
	const float3 dY = (abs(linD - lin) < abs(linU - lin)) ? (PD - P) : (P - PU);
	float3 N = normalize(cross(dY, dX));
	if (dot(N, GetCamera().position - P) < 0.0f) N = -N;   // always face the viewer

	// --- INK LINES -------------------------------------------------------------------------
	// Silhouette: a relative jump in linear depth to any of the four neighbours (or the sky).
	const float dz    = max(max(abs(linR - lin), abs(linL - lin)), max(abs(linD - lin), abs(linU - lin)));
	float edge = saturate((dz / max(lin, 1.0f)) / sk.edge_depth_thr);
	// Crease: the depth Laplacian — a fold between two planes has a kink, not a jump.
	const float lap = abs(linR + linL - 2.0f * lin) + abs(linD + linU - 2.0f * lin);
	edge = max(edge, saturate((lap / max(lin, 1.0f)) / sk.edge_normal_thr));
	if (sky) edge = 0.0f;

	// --- CONTOUR LINES (relief) -------------------------------------------------------------
	// Iso-lines of world height, one line-width wide in SCREEN space: gradPx is metres of height
	// per pixel, so a line of line_width_px pixels is wIso metres of height either side of the iso.
	const float hgt    = P.y;
	const float gradPx = max(abs(PR.y - P.y) + abs(PD.y - P.y), 1e-5f);
	const float fc     = frac(hgt / sk.contour_step);
	const float dIso   = min(fc, 1.0f - fc) * sk.contour_step;
	const float wIso   = sk.line_width_px * gradPx;
	float contour = 1.0f - smoothstep(wIso * 0.5f, wIso * 1.5f, dIso);
	// Pixels between two consecutive iso-lines: too few = a smear, too many = a flat plane on
	// which a single iso would light up as a lake-sized blot.
	const float spacingPx = sk.contour_step / gradPx;
	contour *= smoothstep(3.0f, 8.0f, spacingPx) * (1.0f - smoothstep(600.0f, 3000.0f, spacingPx));
	contour *= saturate(N.y * 1.5f);   // relief only: walls get their creases, not stripes
	if (sky || flatCat) contour = 0.0f;   // no contours across a road or a water body

	// --- HATCHING by darkness ---------------------------------------------------------------
	const float  shade  = saturate(1.0f - lum);
	const float2 hp     = float2(pix) + wob;
	const float  period = max(sk.hatch_period_px, 2.0f);
	const float  lw     = saturate(sk.line_width_px / period);
	const float  s1 = sk_stroke(frac((hp.x + hp.y) / period), lw);                 // 45°
	const float  s2 = sk_stroke(frac((hp.x - hp.y) / period), lw);                 // -45°
	const float  s3 = sk_stroke(frac((hp.x + hp.y * 0.35f) / (period * 0.7f)), lw); // shallow, denser
	// Thresholds sit in the SHADOW range of a tonemapped frame: sunlit ground (lum ~0.5-0.7)
	// stays bare paper with its contour lines, the shadow side of a hill gets one family,
	// deep shade (building shadows, canopies) two, near-black three.
	float hatch = s1 * smoothstep(0.55f, 0.68f, shade);
	hatch = max(hatch, s2 * smoothstep(0.70f, 0.82f, shade));
	hatch = max(hatch, s3 * smoothstep(0.86f, 0.95f, shade));
	hatch *= 0.55f + 0.45f * sk_noise(hp * 0.05f);   // hand pressure
	// A category pixel's luminance is that of its flat colour, not of the scene — never hatch it.
	if (sky || cat != SKETCH_CAT_NONE) hatch = 0.0f;

	// --- WATER SYMBOL: horizontal ripple strokes -----------------------------------------------
	// The classic map symbol: rows of short dashes, phase-shifted per row, drawn with the same
	// pen (wobble, pressure). Screen-aligned on purpose — it reads as a symbol, not as a texture.
	float ripple = 0.0f;
	[branch]
	if (cat == SKETCH_CAT_WATER)
	{
		const float rowP     = period * 2.4f;
		const float row      = hp.y / rowP;
		const float rowIdx   = floor(row);
		// ("line" is an HLSL keyword — the GS primitive type — hence rowStroke.)
		const float rowStroke = sk_stroke(frac(row), saturate(sk.line_width_px / rowP) * 0.9f);
		const float dash     = frac(hp.x / (period * 5.0f) + sk_hash(float2(rowIdx, 3.7f)));
		ripple = rowStroke * smoothstep(0.30f, 0.40f, dash) * (1.0f - smoothstep(0.82f, 0.92f, dash));
		ripple *= 0.60f + 0.40f * sk_noise(hp * 0.05f);
	}

	// --- Composite ---------------------------------------------------------------------------
	const float fade = sky ? 0.0f : lerp(0.30f, 1.0f, exp(-lin / max(sk.fade_distance, 1.0f)));
	// Category lines fade less: a plan must stay readable to the horizon.
	const float fadeCat = sky ? 0.0f : max(fade, 0.65f);

	const float  grain = (sk_hash(float2(pix)) - 0.5f) * 2.0f * sk.paper_noise;
	const float3 paper = kPaper + grain;

	float3 outCol = paper;
	float3 inkCol = kInk;
	float  ink    = 0.0f;

	[branch]
	if (cat == SKETCH_CAT_ROAD)
	{
		// Bare, slightly lighter paper between the kerb lines (the outline below draws them).
		outCol = kRoadPaper + grain;
		ink    = saturate(edge) * fade * 0.5f;   // a real step in the ground under the road still shows
	}
	else if (cat == SKETCH_CAT_WATER)
	{
		outCol = lerp(paper, kWaterWash, 0.60f);
		inkCol = kWaterInk;
		ink    = saturate(ripple * 0.75f + edge * 0.5f) * fadeCat;
	}
	else if (cat == SKETCH_CAT_MARK)
	{
		// A wash of the mark's own colour; dark chromatic pixels (a preview's kerb lines) are ink.
		const float lum0 = dot(col0, float3(0.299f, 0.587f, 0.114f));
		outCol = lerp(paper, col0, 0.55f);
		inkCol = col0 * 0.45f;
		ink    = (1.0f - smoothstep(0.30f, 0.50f, lum0)) * fadeCat;
	}
	else
	{
		ink = saturate(edge + contour * 0.80f + hatch * 0.65f) * fade;
	}
	outCol = lerp(outCol, inkCol, ink);

	// OUTLINE — the boundary of every category: kerb lines of a road, the shoreline of water,
	// the contour of a hologram. Drawn last, over everything, in the ink of the mark side
	// (navy for road / water, the mark's own colour darkened for a hologram or a planned road).
	[branch]
	if (catEdge)
	{
		const uint   lineCat = max(cat, edgeCat);
		const float3 lineCol = (lineCat == SKETCH_CAT_MARK)  ? edgeCol * 0.40f
		                     : (lineCat == SKETCH_CAT_WATER) ? kWaterInk
		                                                     : kInk;
		outCol = lerp(outCol, lineCol, fadeCat);
	}

	outTex[pix] = float4(outCol, 1.0f);
}
