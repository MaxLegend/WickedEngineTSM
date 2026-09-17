#ifndef WI_SHADERINTEROP_SKETCH_H
#define WI_SHADERINTEROP_SKETCH_H
#include "ShaderInterop.h"

// =============================================================================
// PLANNING-MODE SKETCH (socrep 2026-09-14) — a full-screen post-process that redraws the finished
// frame as an ink survey drawing on cream paper: object silhouettes and creases as ink lines
// (depth + normal discontinuities), the relief as height CONTOUR LINES (iso-lines of the
// reconstructed world Y), shading as diagonal cross-HATCHING by darkness, the sky as bare paper,
// and CATEGORY pixels — flat display-exact colours the producers paint in planning mode
// (socrepSketchHF.hlsli: roads, water, holograms / planned roads) — drawn by category with an
// outline, so the player's marks and the built network survive the conversion.
//
// It runs in GameState::Compose BEFORE RenderPath3D::Compose draws the last post-process RT to the
// back buffer, reading a COPY of that RT (the pass writes the RT in place) plus the resolved depth
// buffer, and it is bindless end to end: every descriptor travels in this constant buffer, so no
// engine binding is needed beyond BindCommonResources + BindCameraCB (the camera is used to turn
// depth into world positions, which is where the contour lines come from).
// =============================================================================

struct SketchConstants
{
	int   color_srv;          // COPY of the last post-process RT (LDR, tonemapped)
	int   depth_srv;          // depthBuffer_Copy: raw post-projection depth, REVERSED Z (0 = sky)
	int   output_uav;         // the last post-process RT itself (written in place)
	int   pad0;

	uint2  resolution;        // output (colour) resolution
	float2 resolution_rcp;

	uint2  depth_resolution;  // internal (depth) resolution — may differ from the output
	float2 depth_resolution_rcp;

	float  time;              // seconds, for the (slow) pen wobble animation
	float  contour_step;      // metres between height contour lines
	float  line_width_px;     // ink line width in pixels
	float  fade_distance;     // metres over which the ink fades toward the horizon

	float  edge_depth_thr;    // relative linear-depth jump that reads as a full silhouette line
	float  edge_normal_thr;   // 1 - dot(N, N') that reads as a full crease line
	float  hatch_period_px;   // pixels between hatch strokes
	float  wobble_px;         // pen wobble amplitude in pixels (0 = ruler-straight)

	float  paper_noise;       // paper grain amplitude (0..0.05)
	// Chroma (max - min of the LDR colour) above which a pixel is a CATEGORY pixel — a road,
	// water or a mark painted by a producer in planning mode (socrepSketchHF.hlsli) — and is
	// drawn by category instead of as sketch. The grid paper that used to live in this row was
	// removed (2026-09-15): it fought every line the drawing is made of.
	float  accent_saturation;
	float  pad1;
	float  pad2;
};

static const uint SKETCH_GROUPSIZE = 8; // 8x8

#define SKETCH_CBSLOT 3

#endif // WI_SHADERINTEROP_SKETCH_H
