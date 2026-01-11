struct MoonCB
{
    float4x4 worldViewProjection;
    float4 moonParams;      // x=brightness, y=glowIntensity, z=glowSize, w=visibility
    float4 haloParams;      // x=haloIntensity, y=haloSize, z=edgeSoftness, w=unused
    float4 glowColor;       // rgb=color, a=unused
};

ConstantBuffer<MoonCB> moonCB : register(b0);

struct VSInput
{
    float3 position : POSITION;
    float2 uv : TEXCOORD0;
};

struct VSOutput
{
    float4 position : SV_POSITION;
    float2 uv : TEXCOORD0;
};

VSOutput main(VSInput input)
{
    VSOutput output;

    output.position = mul(float4(input.position, 1.0f), moonCB.worldViewProjection);
    output.uv = input.uv;

    return output;
}
