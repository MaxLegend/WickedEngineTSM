#pragma once
#include "ShaderInterop.h"

// =============================================================================
// ShaderInterop_SocViz.h — shared CPU/GPU definitions for the socrep::viz
// custom visual-feedback renderer (brush discs, AA ribbons, markers, glows).
// =============================================================================

// Shape types (byte 0 of VizVertex.typeFlags)
#define SOCVIZ_SHAPE_SOLID   0u   // plain vertex color
#define SOCVIZ_SHAPE_BRUSH   1u   // soft disc / poly fill: u = radial 0..1, p0 = rim width frac, p1 = fill opacity mul
#define SOCVIZ_SHAPE_RING    2u   // annulus: u = radial 0..1 (outer edge at 1), p0 = inner edge frac
#define SOCVIZ_SHAPE_STRIPE  3u   // ribbon: u = meters along, v = across -1..1, p0 = dash period (0 = solid), p1 = scroll speed m/s
#define SOCVIZ_SHAPE_MARKER  4u   // billboard: uv = -1..1 quad, variant in byte 1, p0 = softness, p1 = outline thickness

// Marker variants (byte 1 of typeFlags when shape == MARKER)
#define SOCVIZ_MARKER_DOT      0u // soft glow dot
#define SOCVIZ_MARKER_RING     1u // hollow circle outline
#define SOCVIZ_MARKER_DIAMOND  2u // rotated square outline + soft core
#define SOCVIZ_MARKER_SQUARE   3u // square outline
#define SOCVIZ_MARKER_RETICLE  4u // ring + cross with center gap (selection target)
#define SOCVIZ_MARKER_CROSS    5u // plain + cross

// Flag bits (byte 2 of typeFlags)
#define SOCVIZ_FLAG_CHEVRON  1u   // STRIPE: dash pattern becomes direction chevrons (arrows along +u)
#define SOCVIZ_FLAG_PULSE    2u   // alpha pulse from push.time (subtle, 25%)

// Push constants — 16 bytes (limit 48)
struct SocVizPushConstants
{
	float time;               // seconds, wraps at 3600
	float globalOpacity;      // master fade for the whole overlay
	uint  contributeLighting; // 0 = clamp output to LDR (no bloom/exposure contribution); 1 = full HDR
	uint  padB;
};
