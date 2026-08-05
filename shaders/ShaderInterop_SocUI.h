#pragma once
#include "ShaderInterop.h"

// =============================================================================
// ShaderInterop_SocUI.h — shared CPU/GPU definitions for the socrep::ui batched
// 2D quad renderer (SovietGUI).
//
// Every widget rectangle used to be one wi::image::Draw (= one PSO bind + one
// dynamic CB + one draw + 2 PIX events). This renderer packs all consecutive
// quads of a UI layer into a single dynamic vertex buffer and issues ONE draw
// for them. Textures are addressed bindlessly (per-vertex descriptor index) so
// icons/minimap batch together with plain colour fills.
// =============================================================================

// Sentinel in UIVertex.texIndex: plain vertex colour, no texture fetch.
#define SOCUI_NO_TEXTURE 0xFFFFFFFFu

// Push constants — 16 bytes (limit 48)
struct SocUIPushConstants
{
	float2 scale;    // logical px -> clip: ( 2/W, -2/H )
	float2 offset;   // ( -1, +1 )
};
