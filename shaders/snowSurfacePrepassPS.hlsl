// ============================================================================
// SNOW COVER — Z-PREPASS PIXEL SHADER  (socrep)
// Pipeline stage: PIXEL SHADER, depth-only pass (no render target).
//
// Why a PS at all in a depth-only pass: the snow shell is the whole terrain, and whether a given
// pixel actually HAS snow is decided per pixel — the world-space patch mask, the slope mask, the
// ocean plane and the dynamic-water flow texture all discard. A null-PS prepass would stamp the
// shell's depth over bare rock and over open water, and then AO / SSGI / SSR / contact shadows
// would shade a snow surface that the main pass never draws.
//
// The discard logic here MUST stay identical to snowSurfacePS's — the main pass runs with
// depth_func GREATER_EQUAL against what this wrote, so a pixel accepted here and rejected there
// (or the reverse) is a hole or a floating patch of depth. Both read the same CB, sample the
// same textures with the same UVs, and share `SnowCoverageMask` in snowSurfaceHF.hlsli precisely
// so the two cannot drift apart.
// ============================================================================

#include "globals.hlsli"
#include "snowSurfaceHF.hlsli"

void main(SnowPSInput input)
{
    if (!SnowCoverageMask(input.worldPos, normalize(input.normal), input.GetDistance()))
        discard;
}
