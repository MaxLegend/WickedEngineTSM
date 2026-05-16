#ifndef OCEAN_CDLOD_COMMON_HLSLI
#define OCEAN_CDLOD_COMMON_HLSLI

struct OceanPixelInput
{
    float4 pos           : SV_POSITION;
    float3 worldPos      : TEXCOORD0;
    float2 uv            : TEXCOORD1;
    float2 flowUV        : TEXCOORD2;
    float  waterDepth    : TEXCOORD3;
    float3 normal        : NORMAL;
    float  depthGradient : TEXCOORD4;
};

#endif // OCEAN_CDLOD_COMMON_HLSLI
