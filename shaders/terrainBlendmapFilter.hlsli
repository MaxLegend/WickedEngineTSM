#ifndef TERRAIN_BLENDMAP_FILTER_HLSLI
#define TERRAIN_BLENDMAP_FILTER_HLSLI
// =============================================================================================
// Cubic B-spline reconstruction of the terrain blendmap (socrep 2026-09-26).
// Shared by terrainVirtualTextureUpdateCS (far field, VT bake) and terrainCDLOD_PS (detail layer),
// so both fields see the SAME weights and the detail→VT crossfade never changes a material edge.
//
// Why: the blendmap is stored at MESH resolution — xzScale 4 × meshDownsample 2 = 8 m per texel.
// Bilinear reconstruction is only C0: every iso-line of a weight (the visible material edge) is a
// chain of hyperbola pieces that kink at each texel boundary, so a round paint dab shows up as an
// 8 m staircase. The cubic B-spline is C2 — its iso-lines are smooth curves — and, because all
// its weights are positive and sum to 1, it keeps the partition of unity the bake relies on
// (surface/biome/special weights still sum to the same totals, no overshoot, no negative lobe).
// Cost: 4 bilinear taps per layer instead of 1 (GPU Gems 2, ch. 20). The tap positions depend
// only on uv, so they are computed ONCE per pixel and reused for every layer of the array.
// =============================================================================================

struct BlendmapBSpline
{
	float2 uv0;   // (x0, y0) — the other three taps mix these coordinates
	float2 uv1;   // (x1, y1)
	float4 w;     // tap weights: (x0y0, x1y0, x0y1, x1y1), sum = 1
};

BlendmapBSpline BlendmapBSplineSetup(Texture2DArray bmap, float2 uv)
{
	float2 dim;
	float elements;
	bmap.GetDimensions(dim.x, dim.y, elements);
	const float2 invDim = 1.0f / max(dim, 1.0f);

	// Texel space with integer values at texel CENTRES; i = centre of the 2nd of the 4 texels.
	const float2 st = uv * dim - 0.5f;
	const float2 i = floor(st);
	const float2 f = st - i;
	const float2 f2 = f * f;
	const float2 f3 = f2 * f;

	// Uniform cubic B-spline basis for texels i-1, i, i+1, i+2.
	const float2 w0 = (1.0f - 3.0f * f + 3.0f * f2 - f3) * (1.0f / 6.0f);
	const float2 w1 = (4.0f - 6.0f * f2 + 3.0f * f3) * (1.0f / 6.0f);
	const float2 w2 = (1.0f + 3.0f * f + 3.0f * f2 - 3.0f * f3) * (1.0f / 6.0f);
	const float2 w3 = f3 * (1.0f / 6.0f);

	// Fold each pair into ONE bilinear tap placed between the two texel centres.
	const float2 g0 = w0 + w1;
	const float2 g1 = w2 + w3;
	const float2 h0 = w1 / max(g0, 1e-6f) - 1.0f;   // in [-1, 0]
	const float2 h1 = w3 / max(g1, 1e-6f) + 1.0f;   // in [ 1, 2]

	BlendmapBSpline s;
	s.uv0 = (i + 0.5f + h0) * invDim;
	s.uv1 = (i + 0.5f + h1) * invDim;
	s.w = float4(g0.x * g0.y, g1.x * g0.y, g0.x * g1.y, g1.x * g1.y);
	return s;
}

float BlendmapSampleBSpline(Texture2DArray bmap, BlendmapBSpline s, float layer)
{
	return s.w.x * bmap.SampleLevel(sampler_linear_clamp, float3(s.uv0.x, s.uv0.y, layer), 0).r +
	       s.w.y * bmap.SampleLevel(sampler_linear_clamp, float3(s.uv1.x, s.uv0.y, layer), 0).r +
	       s.w.z * bmap.SampleLevel(sampler_linear_clamp, float3(s.uv0.x, s.uv1.y, layer), 0).r +
	       s.w.w * bmap.SampleLevel(sampler_linear_clamp, float3(s.uv1.x, s.uv1.y, layer), 0).r;
}

#endif // TERRAIN_BLENDMAP_FILTER_HLSLI
