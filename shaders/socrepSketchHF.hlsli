#ifndef SOCREP_SKETCH_HF
#define SOCREP_SKETCH_HF

// =============================================================================
// PLANNING SKETCH — CATEGORY COLOURS (socrep 2026-09-15)
//
// The sketch filter (sketchPostprocessCS) is a screen-space pass: it sees the finished colour and
// the depth buffer and nothing else. Roads write no depth, water after tonemapping is a dull
// blue, a translucent hologram loses its chroma against the ground — so on its own the filter
// could not tell any of them from terrain and drew them as hatching (or not at all).
//
// The contract that fixes it: in planning mode every producer that wants special treatment
// paints itself in a flat DISPLAY-EXACT category colour (SocrepDisplayToScene, so the tone curve
// cannot move the hue), and the filter classifies pixels by HUE. The hue windows below are the
// whole protocol. The category colours are NEVER seen — the filter repaints the pixel — so they
// are chosen for hue MARGIN alone: the three verdict hues of the holograms (acid green ~130 deg,
// electric blue ~215-227 deg, hot red ~0 deg) and the blueprint cyan of planned roads (~185-196
// deg after the tone curve) all have to land in the generic MARK category, at least 20 deg from
// either window. Water is therefore MAGENTA (nothing else in the scene is), roads violet-blue.
//
// Used by: roadSDF_renderPS (ROAD_DEBUG_SKETCH), waterSurfacePS / oceanCDLOD_PS (sketch mode),
// sketchPostprocessCS (the consumer).
// =============================================================================

// Display-space (sRGB 0..1) category colours, chosen for hue margin (they are never shown).
// The lead channel stays at 0.85: the display inverse of a value near 1 is an exposed linear
// value of 3-4, above the bloom threshold (2.5), and every road would glow. 0.85 inverts to
// ~1.3 — chroma 0.7-0.8, far above the filter's gate, and no bloom.
static const float3 SKETCH_CAT_ROAD_RGB  = float3(0.26f, 0.14f, 0.85f);   // violet-blue, hue ~250
static const float3 SKETCH_CAT_WATER_RGB = float3(0.85f, 0.05f, 0.80f);   // magenta,     hue ~304

// Classification result.
static const uint SKETCH_CAT_NONE  = 0;   // ordinary scene pixel — drawn as sketch
static const uint SKETCH_CAT_ROAD  = 1;   // built road (carriageway + footpath) — kerb lines, paper inside
static const uint SKETCH_CAT_WATER = 2;   // dynamic water / ocean — wash, ripple strokes, shoreline
static const uint SKETCH_CAT_MARK  = 3;   // any other chromatic mark: holograms, planned roads, viz

// Hue in degrees [0, 360) and chroma (max - min) of an LDR colour.
inline float2 SketchHueChroma(float3 c)
{
	const float mx = max(c.r, max(c.g, c.b));
	const float mn = min(c.r, min(c.g, c.b));
	const float ch = mx - mn;
	float h = 0.0f;
	[branch]
	if (ch > 1e-4f)
	{
		if (mx == c.r)      h = (c.g - c.b) / ch;
		else if (mx == c.g) h = 2.0f + (c.b - c.r) / ch;
		else                h = 4.0f + (c.r - c.g) / ch;
		h *= 60.0f;
		if (h < 0.0f) h += 360.0f;
	}
	return float2(h, ch);
}

// `minChroma` is the accent threshold: below it a pixel is scene, not a mark. The producers
// paint flat, fully saturated colours (chroma ~0.85-0.9), so the only weakly saturated pixels
// in the road / water hue windows are the one-pixel AA blend at a silhouette; they stay in
// their category as long as the blend keeps the hue, and fall to MARK (which still gets an
// outline in a dark version of its colour) when it does not.
inline uint SketchClassify(float3 c, float minChroma)
{
	const float2 hc = SketchHueChroma(c);
	if (hc.y < minChroma) return SKETCH_CAT_NONE;
	if (hc.x >= 236.0f && hc.x <= 268.0f) return SKETCH_CAT_ROAD;    // violet-blue
	if (hc.x >= 284.0f && hc.x <= 326.0f) return SKETCH_CAT_WATER;   // magenta
	return SKETCH_CAT_MARK;
}

#endif // SOCREP_SKETCH_HF
