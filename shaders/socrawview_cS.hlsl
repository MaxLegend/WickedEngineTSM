// =============================================================================
// socrawview_cS.hlsl — PIPELINE STAGE: COMPUTE (post-process, Stage::BeforeTonemap).
//
// "Raw frame" diagnostic view for SocialistRepublic (socrep::gfx::RawView). Registered into
// RenderPath3D::custom_post_processes BEFORE the tonemap, i.e. it reads the scene-referred
// LINEAR HDR radiance the renderer produced (after TAA/underwater, before DoF / motion blur /
// bloom / exposure / tone curve / colour grading / sharpen / FXAA / gamma).
//
// The engine tonemap still runs after this pass. RawView forces it neutral (Reinhard, exposure 1,
// brightness 0, contrast 1, saturation 1, no LUT, no dither, no bloom) and this pass writes the
// value that the Reinhard + sRGB encode maps back EXACTLY onto the display value we want:
//     want display-linear d  ->  write d / (1 - d)          (inverse Reinhard)
// so the engine .lib needs no rebuild. On an HDR swap chain (no curve in tonemapCS) d is written
// as is. Overlay colours (false colour / clipping) go through SocrepDisplayToScene, the same
// inverse the road / water debug views use.
//
// Modes (params0.x):
//   0  passthrough (only used while a histogram measurement runs in the normal view)
//   1  raw linear:            d = saturate(hdr * gain)
//   2  raw linear x exposure: d = saturate(hdr * exposure * gain)   (what the tone curve gets)
//   3  false colour:          EV of luminance*exposure*gain relative to middle grey 0.18
//   4  clipping:              mode 2 + magenta where any channel >= 1, blue where < 1/1024
//
// Optional histogram (params1.x = bindless RW raw buffer index, < 0 = off): log2 of the
// SCENE-referred luminance (no exposure, no gain), 128 bins of 0.25 EV from -16 EV, split into
// geometry and sky (reversed-Z depth == 0), plus clip / black counters at the PLAYER exposure.
// Layout must match RawView.cpp (kHist*).
//
// Bindings match wi::renderer::Postprocess_Custom: input SRV t0, output UAV u0, PostProcess push
// constants (resolution / resolution_rcp / params0 / params1).
// =============================================================================
#include "globals.hlsli"
#include "ShaderInterop_Postprocess.h"
#include "socrepDisplayInverseHF.hlsli"

PUSHCONSTANT(postprocess, PostProcess);

Texture2D<float4>   input  : register(t0);
RWTexture2D<float4> output : register(u0);

#define raw_mode       ((uint)postprocess.params0.x)
#define raw_gain       postprocess.params0.y          // 2^stops (manual offset)
#define raw_exposure   postprocess.params0.z          // the PLAYER's exposure (tonemapCS gets 1)
#define raw_srgb_out   (postprocess.params0.w > 0.5)  // SDR swap chain -> tonemapCS applies Reinhard+sRGB
#define raw_hist_index ((int)postprocess.params1.x)

static const uint  RAW_HIST_BINS      = 128;
static const uint  RAW_HIST_SKY_BASE  = 128;
static const uint  RAW_CNT_GEO        = 256;
static const uint  RAW_CNT_SKY        = 257;
static const uint  RAW_CNT_GEO_CLIP   = 258;
static const uint  RAW_CNT_SKY_CLIP   = 259;
static const uint  RAW_CNT_GEO_BLACK  = 260;
static const uint  RAW_CNT_SKY_BLACK  = 261;
static const uint  RAW_HIST_WORDS     = 262;
static const float RAW_HIST_EV_MIN    = -16.0;
static const float RAW_HIST_BINS_PER_EV = 4.0;
static const uint  RAW_THREADS        = POSTPROCESS_BLOCKSIZE * POSTPROCESS_BLOCKSIZE;

static const float3 kLumaWeights = float3(0.2126, 0.7152, 0.0722);

groupshared uint gs_hist[RAW_HIST_WORDS];

// Display-linear d -> HDR value the neutral tonemap turns back into d.
float3 EncodeLinear(float3 d)
{
	d = saturate(d);
	if (!raw_srgb_out)
		return d;
	d = min(d, 0.9995);   // Reinhard is asymptotic: d = 1 has no finite pre-image
	return d / (1.0 - d);
}

// sRGB display colour (as the screen should show it) -> HDR value.
float3 EncodeDisplay(float3 v)
{
	if (!raw_srgb_out)
		return pow(saturate(v), 2.2);
	return SocrepDisplayToScene(v, 1.0, SOCREP_TONEMAP_REINHARD);
}

// EV bands relative to middle grey. Index 7 = middle grey +-1/3 EV. Legend: RawView::kFalseColorLegend.
float3 FalseColorBand(float ev)
{
	static const float3 kBands[14] =
	{
		float3(0.00, 0.00, 0.00),  //  0  < -6 EV
		float3(0.25, 0.00, 0.35),  //  1  -6..-5  dark violet
		float3(0.45, 0.00, 0.75),  //  2  -5..-4  violet
		float3(0.10, 0.10, 0.90),  //  3  -4..-3  blue
		float3(0.00, 0.45, 1.00),  //  4  -3..-2  azure
		float3(0.00, 0.75, 0.75),  //  5  -2..-1  teal
		float3(0.10, 0.55, 0.10),  //  6  -1..-1/3 dark green
		float3(0.50, 0.50, 0.50),  //  7  middle grey +-1/3
		float3(0.40, 0.85, 0.20),  //  8  +1/3..+1 light green
		float3(0.95, 0.95, 0.20),  //  9  +1..+2  yellow
		float3(1.00, 0.60, 0.10),  // 10  +2..+3  orange
		float3(1.00, 0.20, 0.10),  // 11  +3..+4  red
		float3(1.00, 0.40, 0.80),  // 12  +4..+5  pink
		float3(1.00, 1.00, 1.00),  // 13  >= +5   white
	};
	int band;
	if (ev < -6.0)                 band = 0;
	else if (ev >= 5.0)            band = 13;
	else if (abs(ev) <= 1.0 / 3.0) band = 7;
	else if (ev < 0.0)             band = (ev >= -1.0) ? 6 : 6 + (int)floor(ev) + 1;
	else                           band = (ev <= 1.0) ? 8 : 8 + (int)ceil(ev) - 1;
	return kBands[clamp(band, 0, 13)];
}

[numthreads(POSTPROCESS_BLOCKSIZE, POSTPROCESS_BLOCKSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID, uint groupIndex : SV_GroupIndex)
{
	const bool hist   = raw_hist_index >= 0;   // uniform across the dispatch (push constant)
	const bool inside = DTid.x < (uint)postprocess.resolution.x && DTid.y < (uint)postprocess.resolution.y;

	if (hist)
	{
		for (uint i = groupIndex; i < RAW_HIST_WORDS; i += RAW_THREADS)
			gs_hist[i] = 0;
		GroupMemoryBarrierWithGroupSync();
	}

	if (inside)
	{
		const float4 src = input[DTid.xy];
		const float3 hdr = max(src.rgb, 0.0);   // NaN/negatives would poison the inverse

		if (hist)
		{
			const float2 uv    = (DTid.xy + 0.5) * postprocess.resolution_rcp;
			const int    depthIdx = GetCamera().texture_depth_index;
			// Reversed-Z: the sky / far plane is depth 0. Without a depth texture everything is "geometry".
			const float  depth = depthIdx >= 0
				? bindless_textures[descriptor_index(depthIdx)].SampleLevel(sampler_point_clamp, uv, 0).r
				: 1.0;
			const bool   sky   = depth <= 0.0;

			const float lum = dot(hdr, kLumaWeights);
			uint bin = 0;
			if (lum > 0.0)
				bin = (uint)clamp((log2(lum) - RAW_HIST_EV_MIN) * RAW_HIST_BINS_PER_EV, 0.0, (float)(RAW_HIST_BINS - 1));
			InterlockedAdd(gs_hist[(sky ? RAW_HIST_SKY_BASE : 0) + bin], 1u);
			InterlockedAdd(gs_hist[sky ? RAW_CNT_SKY : RAW_CNT_GEO], 1u);
			const float3 exposed = hdr * raw_exposure;
			if (max(exposed.r, max(exposed.g, exposed.b)) >= 1.0)
				InterlockedAdd(gs_hist[sky ? RAW_CNT_SKY_CLIP : RAW_CNT_GEO_CLIP], 1u);
			if (lum * raw_exposure < 1.0 / 1024.0)
				InterlockedAdd(gs_hist[sky ? RAW_CNT_SKY_BLACK : RAW_CNT_GEO_BLACK], 1u);
		}

		float3 outColor = hdr;   // mode 0: passthrough (normal image, only measuring)
		[branch]
		if (raw_mode == 1)
		{
			outColor = EncodeLinear(hdr * raw_gain);
		}
		else if (raw_mode == 2)
		{
			outColor = EncodeLinear(hdr * raw_exposure * raw_gain);
		}
		else if (raw_mode == 3)
		{
			const float lum = dot(hdr, kLumaWeights) * raw_exposure * raw_gain;
			const float ev  = lum > 0.0 ? log2(lum / 0.18) : -100.0;
			outColor = EncodeDisplay(FalseColorBand(ev));
		}
		else if (raw_mode == 4)
		{
			const float3 exposed = hdr * raw_exposure * raw_gain;
			const float  peak    = max(exposed.r, max(exposed.g, exposed.b));
			if (peak >= 1.0)
				outColor = EncodeDisplay(float3(1.0, 0.0, 1.0));    // clipped channel
			else if (peak < 1.0 / 1024.0)
				outColor = EncodeDisplay(float3(0.0, 0.25, 1.0));   // crushed to black
			else
				outColor = EncodeLinear(exposed);
		}
		output[DTid.xy] = float4(outColor, src.a);
	}

	if (hist)
	{
		GroupMemoryBarrierWithGroupSync();
		RWByteAddressBuffer histBuffer = bindless_rwbuffers[descriptor_index(raw_hist_index)];
		for (uint i = groupIndex; i < RAW_HIST_WORDS; i += RAW_THREADS)
		{
			const uint v = gs_hist[i];
			if (v != 0)
				histBuffer.InterlockedAdd(i * 4, v);
		}
	}
}
