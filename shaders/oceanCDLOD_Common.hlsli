#ifndef OCEAN_CDLOD_COMMON_HLSLI
#define OCEAN_CDLOD_COMMON_HLSLI

// PERF: only the fields the PS actually reads are interpolated. flowUV / waterDepth / normal
// used to be written by the VS and never read: the PS re-samples the terrain heightmap for its
// own anti-aliased depth and computes its own Seascape wave normal, so the VS ones were dead
// weight (an extra heightmap fetch + a sqrt per vertex, plus 6 interpolated floats per pixel).
struct OceanPixelInput
{
    float4 pos           : SV_POSITION;
    float3 worldPos      : TEXCOORD0;
    float2 uv            : TEXCOORD1;
    float  depthGradient : TEXCOORD2;
};

#endif // OCEAN_CDLOD_COMMON_HLSLI
