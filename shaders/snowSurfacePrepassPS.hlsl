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
// shared verbatim with snowSurfacePS.
//
// STENCIL (2026-10-19): the PSO also sets the snow stencil bit (SnowStencil.h, 0x80) on every
// pixel that survives the discard AND the depth test. The colour pass shades only those pixels,
// so this shader is now the ONLY place that pays for the decision on rejected pixels.
//
// SV_DepthLessEqual (conservative depth): the resolved surface is never NEARER than the
// rasterised shell. In theory that keeps early rejection of occluded fragments; on RDNA1 the
// counters say it does not (the PS ran behind buildings too) — which is why the colour pass no
// longer exports depth at all.
// ============================================================================

#include "globals.hlsli"
#include "snowSurfaceHF.hlsli"

void main(SnowPSInput input, out float outDepth : SV_DepthLessEqual)
{
    const SnowSurfaceHit hit = SnowResolveSurface(input.worldPos, normalize(input.normal),
                                                  GetCamera().position);
    if (!hit.present)
        discard;
    outDepth = SnowHitDepth(hit, input.pos.z);
}
