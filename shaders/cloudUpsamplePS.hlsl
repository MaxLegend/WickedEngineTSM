// ============================================================================
// CLOUD UPSAMPLE PIXEL SHADER  (pipeline stage: PIXEL)
// The flat-slab raymarch (cloudPS.hlsl) is expensive per-pixel (stepCount x
// lightStepCount samples), so CloudRenderer::RenderHalfRes runs it into an
// offscreen half-resolution buffer instead of the full-res scene target. This
// pass is the other half: a single bilinear tap that upsamples that buffer and
// composites it over the full-res scene. The half-res buffer already holds
// PREMULTIPLIED color+alpha (cloudPS.hlsl's output format), so no relighting or
// re-raymarching happens here — the bound blend state (same premultiplied
// ONE/INV_SRC_ALPHA as before) does the compositing.
//
// MODIFY (socrep perf 2026-09-24): the raymarch now runs only every N frames
// (clouds.json raymarchInterval). Two things keep the cached buffer honest:
//  1. REPROJECTION by view direction: this pixel's view ray is projected with the
//     view-projection the buffer was marched with (w = 0 → direction only, camera
//     translation drops out). A pure rotation reprojects exactly; translation is
//     negligible for a slab >= 1200 m up.
//  2. TERRAIN GATE on the CURRENT depth: cloudPS clamps its march to the scene
//     surface, so where this frame's surface is nearer than the slab entry no
//     cloud can be in front of it — reprojected cloud never smears over terrain
//     that moved in front of it since the last march.
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Clouds.h"

PUSHCONSTANT(push, CloudUpsamplePushConstants);

struct CloudVSOut
{
    float4 pos : SV_POSITION;
    float2 uv  : TEXCOORD0;
};

struct CloudPSOut
{
    float4 color : SV_TARGET; // premultiplied; composited by the bound blend state
};

CloudPSOut main(CloudVSOut input)
{
    CloudPSOut output;

    const float3 ro = GetCamera().position;
    const float3 rd = normalize(reconstruct_position(input.uv, 0.0) - ro); // far-plane point (reversed-Z)

    // --- 2. terrain gate (current frame) ---
    const float sceneDepth = texture_depth.SampleLevel(sampler_point_clamp, input.uv, 0);
    if (sceneDepth > 0.0) // reversed-Z: > 0 = real geometry, 0 = sky
    {
        const float yb = cloudBottom;
        const float yt = cloudBottom + cloudThickness;
        float tEnter = 0.0;
        if (ro.y < yb)
            tEnter = (rd.y > 1e-4) ? (yb - ro.y) / rd.y : 1e30;
        else if (ro.y > yt)
            tEnter = (rd.y < -1e-4) ? (yt - ro.y) / rd.y : 1e30;
        const float sceneDist = distance(ro, reconstruct_position(input.uv, sceneDepth));
        if (sceneDist <= tEnter)
            discard; // the surface is in front of the whole slab
    }

    // --- 1. reprojection into the marched buffer ---
    float2 uv = input.uv;
    [branch]
    if (cloudReprojEnabled != 0)
    {
        const float4 clip = mul(cloudMarchViewProjection, float4(rd, 0.0));
        if (clip.w <= 1e-5)
            discard; // behind the camera the buffer was marched with
        uv = clip.xy / clip.w * float2(0.5, -0.5) + 0.5;
        // Newly revealed screen edges have no marched data: the clamp sampler smears the edge
        // texel, which for a soft cloud deck is the least visible fill until the next march.
    }

    output.color = bindless_textures[descriptor_index(push.halfResTexIndex)]
        .SampleLevel(sampler_linear_clamp, uv, 0);
    return output;
}
