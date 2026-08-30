#include "objectHF.hlsli"
#include "skyHF.hlsli"

float4 main(float4 pos : SV_POSITION, float2 clipspace : TEXCOORD) : SV_TARGET
{
    float4 unprojected = mul(GetCamera().inverse_view_projection, float4(clipspace, 0.0f, 1.0f));
    unprojected.xyz /= unprojected.w;

    const float3 V = normalize(unprojected.xyz - GetCamera().position);

    // MODIFY (socrep): angular size of ONE screen pixel, in radians. V is a normalized view ray, so
    // the length of its screen-space derivative is exactly that. Computed HERE, at the top level:
    // derivatives are undefined inside the divergent per-body loop below, and this is also why the
    // moon's rim AA has to be handed down as a parameter instead of taken inside GetMoonLuminance.
    // Everything on this sky dome is smaller than a few pixels, so without it a "disk" is either a
    // blurred blob (fixed soft edge) or a crawling aliased dot (hard edge).
    const float pixelAngle = length(fwidth(V));

    // Use actual camera position so we are ABOVE planet surface (not ON it).
    // Using a near-zero offset places the camera exactly on the bottom sphere,
    // causing RaySphereIntersectNearest to return t=0 which fails the t<0 ground test.
    float3 worldPosition = GetCameraPlanetPos(GetWeather().atmosphere, GetCamera().position);

    float3 moonDir = GetMoonDirection();
    // Disk colour: the game's published appearance when it has one, otherwise the weather value
    // (LightComponent colour x intensity) as before. The two are separate on purpose — the moon
    // LIGHT is a night-lighting value and is deliberately small, while the DISK has to stay a
    // clearly visible object in the sky. See wi::renderer::SetMoonDiskAppearance.
    float3 moonCol = (celestial_count.y != 0) ? celestial_moon.rgb : (float3)GetMoonColor();

    half3 moonColor = GetMoonLuminance(
        worldPosition,
        V,
        moonDir,
        moonCol,
        GetWeather().atmosphere,
        texture_transmittancelut,
        pixelAngle
    );

    // Fade moon when sun is above horizon
    float dayFade = saturate(1.0 - GetSunDirection().y * 2.0);
    moonColor *= dayFade;

    // ============================================================================================
    // MODIFY (socrep): CELESTIAL BODIES — the naked-eye planets (Venus / Mars / Jupiter / ...).
    // PIXEL SHADER stage, riding on the moon's existing fullscreen additive pass.
    //
    // Purely cosmetic: these are points of light on the sky dome, not LightComponents. Everything
    // astronomical (which way is the body, how bright is it tonight, is the sky dark enough to see
    // it) is decided ONCE per frame on the CPU in socrep::sky::CelestialSystem and arrives here as
    // a direction + a brightness. The shader only answers "how far is this pixel from that
    // direction", so the cost is a dot product per body for the ~99.99% of pixels that reject.
    //
    // A planet REFLECTS sunlight, it does not glow: it must read as a hard, tiny point, not as a
    // lamp with a corona. The first version had an exponential halo 1.5x the core radius wide — with
    // core values in the tens that saturated to white out to ~5 radii, i.e. a soft ball wider than
    // the moon. There is no halo term any more; what remains is a disk barely larger than a pixel,
    // anti-aliased against pixelAngle. Any glow visible around it on screen is BLOOM.
    //
    // No transmittance-LUT lookup and no ground test per body: both are folded into the CPU-side
    // brightness (altitude fade + extinction tint), which keeps this loop branch-coherent.
    // ============================================================================================
    float3 celestial = 0;
    {
        const uint bodyCount = min(celestial_count.x, CELESTIAL_MAX_BODIES);
        [loop]
        for (uint i = 0; i < bodyCount; ++i)
        {
            const float4 dirBrightness = celestial_direction[i];
            const float VdotB = dot(V, dirBrightness.xyz);
            // Coarse reject first — this is the branch every pixel outside the body's cone takes.
            if (VdotB < CELESTIAL_CULL_COSINE || dirBrightness.w <= 0)
                continue;

            const float4 colorRadius = celestial_color[i];
            const float angle = acos(saturate(VdotB));
            // Never let the authored dot fall below one pixel: a sub-pixel disk would flicker in and
            // out as the camera turns instead of holding still like a real point in the sky.
            const float radius = max(colorRadius.a, pixelAngle);
            // One-pixel rim. Coverage falls off with area (the squared term), which is what keeps a
            // 2-pixel dot from looking twice as big as it is once the value saturates to white.
            const float coverage = 1.0 - smoothstep(radius - pixelAngle, radius + pixelAngle, angle);

            celestial += colorRadius.rgb * (coverage * coverage * dirBrightness.w);
        }
    }

    return float4((float3)moonColor + celestial, 1);
}
