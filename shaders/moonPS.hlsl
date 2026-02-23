#include "objectHF.hlsli"
#include "skyHF.hlsli"

float4 main(float4 pos : SV_POSITION, float2 clipspace : TEXCOORD) : SV_TARGET
{
    float4 unprojected = mul(GetCamera().inverse_view_projection, float4(clipspace, 0.0f, 1.0f));
    unprojected.xyz /= unprojected.w;

    const float3 V = normalize(unprojected.xyz - GetCamera().position);

    // Use actual camera position so we are ABOVE planet surface (not ON it).
    // Using a near-zero offset places the camera exactly on the bottom sphere,
    // causing RaySphereIntersectNearest to return t=0 which fails the t<0 ground test.
    float3 worldPosition = GetCameraPlanetPos(GetWeather().atmosphere, GetCamera().position);

    float3 moonDir = GetMoonDirection();
    float3 moonCol = GetMoonColor();

    half3 moonColor = GetMoonLuminance(
        worldPosition,
        V,
        moonDir,
        moonCol,
        GetWeather().atmosphere,
        texture_transmittancelut
    );

    // Fade moon when sun is above horizon
    float dayFade = saturate(1.0 - GetSunDirection().y * 2.0);
    moonColor *= dayFade;

    return float4((float3)moonColor, 1);
}
