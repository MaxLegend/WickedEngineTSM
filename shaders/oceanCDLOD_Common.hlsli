#ifndef OCEAN_CDLOD_COMMON_HLSLI
#define OCEAN_CDLOD_COMMON_HLSLI

// PERF: only the fields the PS actually reads are interpolated. flowUV / waterDepth / normal
// used to be written by the VS and never read: the PS re-samples the terrain heightmap for its
// own anti-aliased depth and computes its own Seascape wave normal, so the VS ones were dead
// weight (an extra heightmap fetch + a sqrt per vertex, plus 6 interpolated floats per pixel).
//
// depthGradient went the same way, for a stronger reason. It cost THREE heightmap SampleLevel
// calls PER VERTEX (~1089 verts per CDLOD node, on every node of the sea) and it is consumed in
// exactly ONE place: the shore-foam block of the PS, which only runs on the thin band where the
// water is shallower than oceanFoamThreshold. The PS already samples that same heightmap texel
// for its own pixelDepth, so recomputing the gradient THERE costs 2 taps on the foam band alone
// instead of 3 taps on the whole ocean — and it is per-pixel rather than vertex-interpolated,
// so the surf line follows the real slope instead of a 32x32 grid approximation of it.
struct OceanPixelInput
{
    float4 pos           : SV_POSITION;
    float3 worldPos      : TEXCOORD0;
    float2 uv            : TEXCOORD1;
    // DEBUG WIREFRAME only (oceanWireframe != 0): the CDLOD level of the node this vertex belongs
    // to, flat per node, so the PS can colour the grid by LOD. One uint, never interpolated —
    // costs nothing measurable and is ignored by the normal shading path.
    nointerpolation uint lodLevel : TEXCOORD2;
    // Shading-rate edge in pixels of the draw this node is in (1 = fine draw, 2 = the RATE_2X2
    // VRS draw), flat per node, from CDLODNodeData::_pad.x. Under coarse shading ddx/ddy span a
    // whole coarse pixel, so WaterWavePixelFootprint reads TWICE the real footprint there — the
    // PS divides it back out, or every footprint-driven wave LOD (per-octave, near/mid/mirror
    // tiers) would jump at the VRS partition boundary and draw a seam across the sea.
    nointerpolation float shadingRateScale : TEXCOORD3;
};

#endif // OCEAN_CDLOD_COMMON_HLSLI
