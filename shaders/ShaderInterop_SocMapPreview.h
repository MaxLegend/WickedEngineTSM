#pragma once
#include "ShaderInterop.h"

// =============================================================================
// ShaderInterop_SocMapPreview.h — shared CPU/GPU definitions for the 3D map preview of the
// Map Settings screen (socmappreview_vS/pS, src/cpp/screens/MapPreview.cpp).
//
// The preview is a self-contained mini renderer on raw wi::graphics: one CPU-built mesh
// (terrain grid + diorama skirt + water sheet), drawn into its own offscreen target that the
// SovietGUI then shows as an image. Nothing of the engine's scene renderer is involved, so the
// constant-buffer slot below is free (this PSO binds nothing else).
// =============================================================================

#define CBSLOT_SOC_MAP_PREVIEW 3

// Preview units: the map's LONGER side spans 1.0, heights use the same scale (true proportions).
CBUFFER(SocMapPreviewCB, CBSLOT_SOC_MAP_PREVIEW)
{
	float4x4 mp_viewProj;
	float4   mp_sunDir;          // xyz: unit vector TOWARDS the sun; w: unused
	float4   mp_sunColor;        // rgb linear
	float4   mp_skyAmbient;      // rgb linear, ambient from above
	float4   mp_groundAmbient;   // rgb linear, ambient from below
	float4   mp_hazeColor;       // rgb linear; a = haze opacity reached at mp_hazeFar
	float3   mp_eyePos;          // preview units
	float    mp_unitsToMetres;   // preview units -> world metres (contour lines)
	float    mp_contourInterval; // metres between contour lines (0 = off)
	float    mp_contourStrength; // darkening at the centre of a contour line (0..1)
	float    mp_hazeNear;        // preview units from the eye where haze starts
	float    mp_hazeFar;         // ...and where it reaches mp_hazeColor.a
	// Mesh-downsample wireframe (mode 2). The coarse grid's vertices sit at origin + k·cell; when the
	// grid size is not a multiple of the step, the LAST strip is narrower and ends at end.xy — it is
	// remapped onto one unit cell so its edges and diagonal still land on the drawn lines.
	float4   mp_wireA;           // xy: origin (preview units), zw: coarse cell size x/z
	float4   mp_wireB;           // xy: number of full cells x/z, zw: grid end x/z
};

// Push constants — 16 bytes (project limit 48).
struct SocMapPreviewPush
{
	uint  mode;          // 0 = terrain / skirt (opaque), 1 = water sheet (alpha blended),
	                     // 2 = coarse terrain in "mesh grid" mode (faceted + wire lines)
	float waterFresnel;  // extra opacity at grazing angles (water only)
	float waterSpecular; // sun glint strength (water only)
	float pad;
};
