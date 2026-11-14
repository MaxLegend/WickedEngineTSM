// =============================================================================
// treeImpostor_depthPS.hlsl — PIXEL stage of the far-forest billboard DEPTH PRE-PASS (socrep
// 2026-11-04). Colour writes are masked off in its PSO; only the depth of the frontmost covered
// billboard texel survives, and treeImpostor_pS then shades that texel alone (GREATER_EQUAL,
// no depth write). Same coverage test as the shading pass (treeImpostorPSHF.hlsli).
// =============================================================================

#include "treeImpostorPSHF.hlsli"

void main(PSInput input)
{
	ImpostorCoverage(input);
}
