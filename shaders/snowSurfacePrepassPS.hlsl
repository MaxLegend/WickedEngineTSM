// ============================================================================
// SNOW COVER — Z-PREPASS PIXEL SHADER  (socrep)
// Pipeline stage: PIXEL SHADER, depth-only pass (no render target).
//
// Why a PS at all in a depth-only pass: whether a given pixel HAS snow is decided per pixel —
// the world-space patch mask, the slope mask, the ocean plane, the dynamic-water flow texture
// and (since 2026-10-07) the ROAD TROUGHS of the clearance field all discard, and a trough also
// MOVES the surface below the drawn shell. A null-PS prepass would stamp the shell's depth over
// bare rock, open water and every cleared road, and AO / SSGI / SSR / contact shadows would then
// shade a snow surface the main pass never draws.
//
// The decision and the depth come from SnowResolveSurface + SnowHitDepth (snowSurfaceHF.hlsli),
// shared verbatim with snowSurfacePS — the main pass runs with depth_func GREATER_EQUAL against
// what this wrote, so the two must agree pixel for pixel.
//
// SV_DepthLessEqual (conservative depth): the resolved surface is never NEARER than the
// rasterised shell, so the hardware can still reject occluded fragments before the march runs.
// ============================================================================

#include "globals.hlsli"
#include "snowSurfaceHF.hlsli"

void main(SnowPSInput input, out float outDepth : SV_DepthLessEqual)
{
    const SnowSurfaceHit hit = SnowResolveSurface(input.worldPos, normalize(input.normal),
                                                  GetCamera().position);
    if (!hit.present)
        discard;
    outDepth = SnowHitDepth(hit, input.pos.z, false);
}
