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
    output.color = bindless_textures[descriptor_index(push.halfResTexIndex)]
        .SampleLevel(sampler_linear_clamp, input.uv, 0);
    return output;
}
