// =============================================================================
// socgrade_cS.hlsl — PIPELINE STAGE: COMPUTE (post-process).
//
// SocialistRepublic scene grade. Registered by socrep::gfx::PostGrade into
// RenderPath3D::custom_post_processes at Stage::BeforeTonemap, so it runs AFTER
// TAA/FSR2 and BEFORE DOF / bloom / tonemap — i.e. on LINEAR HDR radiance.
//
// Why a custom pass at all: the engine's own Brightness/Contrast/Saturation are
// applied in tonemapCS.hlsl AFTER ApplySRGBCurve_Fast, so they can only push an
// already-encoded image around in display space (a Photoshop "Brightness/Contrast"
// on the final frame). Contrast that genuinely separates a sunlit slope from a
// shaded one has to be applied to radiance, before the tone curve compresses it.
//
// Passes, in order:
//   1. Local contrast  — unsharp mask on LOG luminance at a large radius. This is
//                        the "clarity" knob: it re-expands mid-frequency detail
//                        (terrain folds, ridges) that a global tone curve flattens.
//   2. Linear contrast — power curve around middle grey (0.18) on luminance only,
//                        so hue/saturation stay put while lit/shadow separate.
//   3. Vibrance        — saturation boost weighted by how unsaturated a pixel is.
//   4. Vignette        — radial exposure falloff (lens-like, done in HDR so the
//                        tone curve rolls it off naturally instead of crushing).
//
// Bindings match wi::renderer::Postprocess_Custom: input SRV at t0, output UAV at
// u0, PostProcess push constants (resolution / resolution_rcp / params0 / params1).
// =============================================================================
#include "globals.hlsli"
#include "ShaderInterop_Postprocess.h"

PUSHCONSTANT(postprocess, PostProcess);

Texture2D<float4>   input  : register(t0);
RWTexture2D<float4> output : register(u0);

// params0: x = local contrast amount, y = local contrast radius (pixels),
//          z = vignette amount,       w = linear contrast (1 = neutral)
// params1: x = vibrance,              y = highlight protection strength,
//          z = middle-grey pivot,     w = exposure (preview only, see below)
//
// EXPOSURE NOTE — this pass runs BEFORE tonemapCS, which is where `result.rgb *= exposure`
// happens. So the radiance we see here is NOT yet exposed, and the usual 0.18 middle-grey
// convention does not apply to it: middle grey in this buffer sits at 0.18/exposure. Both
// the contrast pivot (params1.z) and the highlight-protection threshold (params1.w) are
// therefore derived from the live exposure on the CPU side (PostGrade::Update). Getting this
// wrong is not cosmetic: with a fixed 0.18 pivot at exposure 2.6, essentially the whole
// terrain sits ABOVE the pivot, so "more contrast" would just brighten everything uniformly.
#define grade_local_amount    postprocess.params0.x
#define grade_local_radius    postprocess.params0.y
#define grade_vignette        postprocess.params0.z
#define grade_contrast        postprocess.params0.w
#define grade_vibrance        postprocess.params1.x
#define grade_highlight_prot  postprocess.params1.y
#define grade_pivot           postprocess.params1.z
#define grade_exposure        postprocess.params1.w

// Hard clamp on the local-contrast gain. Local contrast is an unsharp mask, so it
// WILL halo around high-contrast edges (sky/ridge line); this caps how ugly that
// can get no matter what the user does with the slider.
static const float kLocalGainMin = 0.55;
static const float kLocalGainMax = 1.80;

// Two 8-tap rings, the outer one rotated 22.5 deg against the inner so the 16
// samples don't line up on 8 radial spokes (that pattern shows up as a star-shaped
// halo around bright points). Unit vectors — scaled by the radius at sample time.
static const float2 kRingInner[8] = {
    float2( 1.00000,  0.00000), float2( 0.70711,  0.70711),
    float2( 0.00000,  1.00000), float2(-0.70711,  0.70711),
    float2(-1.00000,  0.00000), float2(-0.70711, -0.70711),
    float2( 0.00000, -1.00000), float2( 0.70711, -0.70711)
};
static const float2 kRingOuter[8] = {
    float2( 0.92388,  0.38268), float2( 0.38268,  0.92388),
    float2(-0.38268,  0.92388), float2(-0.92388,  0.38268),
    float2(-0.92388, -0.38268), float2(-0.38268, -0.92388),
    float2( 0.38268, -0.92388), float2( 0.92388, -0.38268)
};

inline float Luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

[numthreads(POSTPROCESS_BLOCKSIZE, POSTPROCESS_BLOCKSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    if (DTid.x >= postprocess.resolution.x || DTid.y >= postprocess.resolution.y)
        return;

    const float2 uv = (DTid.xy + 0.5) * postprocess.resolution_rcp;

    float3 color = input[DTid.xy].rgb;
    const float lumaCenter = Luma(color);

    // ── 1. LOCAL CONTRAST ────────────────────────────────────────────────────
    // Every tap is clamped into the camera scissor: with FSR2/dynamic resolution
    // the valid region is a sub-rect of the target, and a wide blur would otherwise
    // drag uninitialised pixels in from outside it.
    [branch]
    if (grade_local_amount > 0.001 && grade_local_radius > 0.5)
    {
        const float2 radiusUV = grade_local_radius * postprocess.resolution_rcp;
        // Scissor bounds fetched once instead of 16 GetCamera() round-trips inside the loop.
        const float4 scissorUV = GetCamera().scissor_uv; // (left, top, right, bottom)

        // PER-PIXEL ROTATION of the whole tap pattern. Without it the 16 taps sit at fixed
        // screen-space offsets, so lumaBlur changes in STEPS as terrain features cross those
        // offsets — on a smooth gradient (open hillside, sky) that reads as coherent contour
        // BANDS, which is exactly what a sparse "blur" produces. Rotating by interleaved
        // gradient noise turns the sampling error from a structured band into fine grain,
        // which the low-pass nature of the effect keeps far below the banding's amplitude.
        // frameCount is deliberately 0: with Temporal AA off there is nothing to average a
        // time-varying pattern, and animating it would just make the grain crawl.
        const float  ign = InterleavedGradientNoise(float2(DTid.xy), 0);
        float sinR, cosR;
        sincos(ign * 6.2831853, sinR, cosR);
        const float2x2 rot = float2x2(cosR, -sinR, sinR, cosR);

        // Weighted low-pass: centre 1.0, inner ring (0.5r) 1.0 each, outer ring (r)
        // 0.6 each. Luminance only — the gain is applied as a scalar multiplier, so
        // the chroma of the tap does not matter and 16 float3 fetches would be wasteful.
        float lumaBlur = lumaCenter;
        float weight   = 1.0;

        [unroll]
        for (uint i = 0; i < 8; ++i)
        {
            const float2 offIn  = mul(kRingInner[i], rot) * radiusUV * 0.5;
            const float2 offOut = mul(kRingOuter[i], rot) * radiusUV;
            const float2 uvIn  = clamp(uv + offIn,  scissorUV.xy, scissorUV.zw);
            const float2 uvOut = clamp(uv + offOut, scissorUV.xy, scissorUV.zw);
            lumaBlur += Luma(input.SampleLevel(sampler_linear_clamp, uvIn,  0).rgb) * 1.0;
            lumaBlur += Luma(input.SampleLevel(sampler_linear_clamp, uvOut, 0).rgb) * 0.6;
            weight   += 1.6;
        }
        lumaBlur /= weight;

        // Detail = the pixel's deviation from its neighbourhood, measured in stops.
        // Log space is what makes this exposure-invariant: a fold in the terrain is
        // the same "0.3 stops darker than around it" in shade as it is in sunlight.
        const float detail = log2(lumaCenter + 1e-4) - log2(lumaBlur + 1e-4);

        // Highlight protection: leave mid-tones alone and only fade the effect out once
        // the pixel would blow past display white AFTER exposure — that is where an
        // unsharp mask starts drawing a dark rim (the sky/ridge boundary). 0 = no protection.
        const float displayLuma = lumaCenter * grade_exposure;
        const float protect = 1.0 / (1.0 + max(0.0, displayLuma - 1.0) * grade_highlight_prot);

        const float gain = clamp(exp2(detail * grade_local_amount * protect),
                                 kLocalGainMin, kLocalGainMax);
        color *= gain;
    }

    // ── 2. LINEAR CONTRAST (pre-tonemap S-curve) ─────────────────────────────
    // Applied to luminance only and re-multiplied into the colour, so raising it
    // does not also inflate saturation the way a per-channel pow() would.
    [branch]
    if (abs(grade_contrast - 1.0) > 0.001 && grade_pivot > 1e-5)
    {
        const float l  = max(Luma(color), 1e-5);
        const float lc = grade_pivot * pow(l / grade_pivot, grade_contrast);
        color *= lc / l;
    }

    // ── 3. VIBRANCE ──────────────────────────────────────────────────────────
    // Boost weighted by (1 - current saturation): already-saturated pixels (the
    // sun disc, a red roof) are left alone, washed-out mid-tones get the lift.
    [branch]
    if (abs(grade_vibrance) > 0.001)
    {
        const float mx  = max(color.r, max(color.g, color.b));
        const float mn  = min(color.r, min(color.g, color.b));
        const float sat = (mx > 1e-5) ? saturate((mx - mn) / mx) : 0.0;
        const float l   = Luma(color);
        color = lerp(l.xxx, color, 1.0 + grade_vibrance * (1.0 - sat));
    }

    // ── 4. VIGNETTE ──────────────────────────────────────────────────────────
    // Aspect-corrected so it stays circular on 21:9 instead of stretching into an
    // ellipse. Multiplicative in HDR = a lens falloff, not a black overlay.
    [branch]
    if (grade_vignette > 0.001)
    {
        const float aspect = (float)postprocess.resolution.x / max(1.0, (float)postprocess.resolution.y);
        const float2 d = (uv - 0.5) * float2(aspect, 1.0);
        const float  r = length(d) / max(0.5 * sqrt(aspect * aspect + 1.0), 1e-4);
        color *= 1.0 - grade_vignette * smoothstep(0.35, 1.0, r);
    }

    output[DTid.xy] = float4(max(color, 0.0), 1.0);
}
