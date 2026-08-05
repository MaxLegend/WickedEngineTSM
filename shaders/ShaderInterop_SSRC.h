#ifndef WI_SHADERINTEROP_SSRC_H
#define WI_SHADERINTEROP_SSRC_H
#include "ShaderInterop.h"

// ShaderInterop for Screen-Space Radiance Cascades (socrep). The screen variant runs in the engine's
// SSGI slot: it reconstructs world positions from linear depth, gathers indirect diffuse by marching
// screen-space radiance intervals (front-to-back transmittance accumulation — the core of the RC
// merge operator) against the depth buffer, sampling the lit colour buffer at occlusions, and writes
// the result to rtSSGI (which shading multiplies by receiver albedo via texture_ssgi_index).

struct SSRCConstants
{
	int lineardepth_srv;   // linear (view-space) depth
	int normal_srv;        // world-space gbuffer normal
	int color_srv;         // lit scene colour to bounce
	int output_uav;        // rtSSGI (RGBA16F)

	uint2 resolution;      float2 resolution_rcp;

	uint num_dirs;         // hemisphere directions per pixel
	uint num_steps;        // march steps per direction
	float max_distance;    // world-space march length (m)
	float intensity;       // master multiplier

	float thickness;       // screen-space occlusion thickness (m)
	uint frame_index;      // for temporal jitter
	float2 pad;
};

static const uint SSRC_GROUPSIZE = 8; // 8x8

#define SSRC_CBSLOT 3

#endif // WI_SHADERINTEROP_SSRC_H
