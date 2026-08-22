// UV-space CDLOD terrain wetmap update.
// Each texel maps to a terrain UV; world XZ is reconstructed from terrain bounds.
// Reads water sim texture, writes wetness to RWTexture2D (r-channel).

#include "globals.hlsli"
#include "ShaderInterop_CDLODWetmap.h"

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    if (DTid.x >= wetmapResolution.x || DTid.y >= wetmapResolution.y)
        return;

    RWTexture2D<float4> wetmap = bindless_rwtextures[descriptor_index(wetmapRW)];
    float prev = wetmap[DTid.xy].x; // r-channel = wetness [0,1]
    // Sanitize: an uninitialized/garbage half-float texel can be NaN/Inf, which the drying
    // multiply (prev * pow(..)) would propagate forever and show as bright/dark speckles in
    // the PS. Anything outside [0,1] (NaN and Inf both fail this test) is reset so a bad
    // texel self-heals on the very next update instead of persisting.
    if (!(prev >= 0.0f && prev <= 1.0f)) prev = 0.0f;

    // Reconstruct world XZ from terrain UV
    float2 uv      = (DTid.xy + 0.5f) / float2(wetmapResolution);
    float2 worldXZ = terrainOrigin + uv * terrainWorldSize;
    // World-space size of one wetmap texel (for shore spread sampling)
    float2 worldTexelSize = terrainWorldSize / float2(wetmapResolution);

    float current      = prev;
    bool  dryingEnabled = true;

    // =====================================================================
    // DYNAMIC WATER (rivers / lakes / player-placed)
    // =====================================================================
    if (hasWater && waterHeightTexIndex >= 0)
    {
        float2 waterUV = (worldXZ - waterGridOrigin) / waterGridSize;
        if (all(waterUV >= 0.0f) && all(waterUV <= 1.0f))
        {
            Texture2D<float> waterTex = bindless_textures_float[descriptor_index(waterHeightTexIndex)];
            float waterDepth = waterTex.SampleLevel(sampler_linear_clamp, waterUV, 0).r;

            if (waterDepth > 0.001f)
            {
                // Under water: smooth wetness ramp based on depth
                float wetness = smoothstep(0.0f, wetDepthThreshold, waterDepth);
                current      = lerp(prev, wetness * 0.85f, saturate(deltaTime * wetSpeed));
                dryingEnabled = false;
            }
            else
            {
                // SHORE SPREAD: check 4 cardinal neighbors for water proximity.
                // If any neighbor has water, apply reduced wetness (damp ground).
                float shoreWet = 0.0f;
                float spreadDist = 3.0f; // wetmap texels to spread beyond water edge

                [unroll]
                for (int i = 0; i < 4; i++)
                {
                    float2 dir = float2((i == 0) - (i == 1), (i == 2) - (i == 3));
                    float2 nearWorldXZ = worldXZ + dir * worldTexelSize * spreadDist;
                    float2 nearWaterUV = (nearWorldXZ - waterGridOrigin) / waterGridSize;

                    if (all(nearWaterUV >= 0.0f) && all(nearWaterUV <= 1.0f))
                    {
                        float nd = waterTex.SampleLevel(sampler_linear_clamp, nearWaterUV, 0).r;
                        if (nd > 0.001f)
                        {
                            // Falloff based on how far the neighbor is from water edge
                            float neighborWet = smoothstep(0.0f, wetDepthThreshold, nd);
                            float distFalloff = 1.0f / spreadDist; // one-step falloff
                            shoreWet = max(shoreWet, neighborWet * distFalloff * 0.25f);
                        }
                    }
                }

                if (shoreWet > 0.001f)
                {
                    current = max(current, shoreWet);
                    dryingEnabled = false;
                }
            }
        }
    }

    // =====================================================================
    // OCEAN (static water body with wave displacement)
    // =====================================================================
    if (dryingEnabled && hasOcean && terrainHeightmapIndex >= 0)
    {
        Texture2D<float> hmap = bindless_textures_float[descriptor_index(terrainHeightmapIndex)];
        float normH = hmap.SampleLevel(sampler_linear_clamp, uv, 0).r;
        float worldY = terrainYMin + normH * terrainYRange;

        // Effective ocean surface: base level + max wave displacement
        float effectiveOceanLevel = oceanLevel + waveAmplitude;
        float depth = effectiveOceanLevel - worldY;

        if (depth > 0.0f)
        {
            float underwaterDepth = oceanLevel - worldY;

            if (underwaterDepth > 0.0f)
            {
                // Truly underwater: fast saturation (0 → 1.0m)
                float wetness = smoothstep(0.0f, 1.0f, underwaterDepth);
                current = lerp(prev, wetness * 0.95f, saturate(deltaTime * wetSpeed));
            }
            else
            {
                // Wave splash zone: terrain is between oceanLevel and oceanLevel+waveAmplitude
                // Waves periodically submerge this area — apply partial wetness
                float splashFactor = 1.0f - (worldY - oceanLevel) / max(waveAmplitude, 0.01f);
                splashFactor = saturate(splashFactor);
                float wetness = splashFactor * 0.6f;
                current = lerp(prev, wetness, saturate(deltaTime * wetSpeed));
            }
            dryingEnabled = false;
        }
    }

    // =====================================================================
    // DRYING
    // =====================================================================
    if (dryingEnabled)
    {
        float base = 1.0f - drySpeed * 0.1f;
        current = prev * pow(base, deltaTime * 60.0f);
    }

    // =====================================================================
    // RAIN (socrep)
    // =====================================================================
    // Rain falls on EVERYTHING, so it acts as a floor under the water-driven wetness: puddles,
    // riverbanks and the shoreline stay wetter (they keep their own higher value), while plain
    // ground is pinned to the current global rain level. When the rain stops the CPU-side level
    // decays and the drying multiply above takes the texel the rest of the way down.
    current = max(current, rainWetness);

    wetmap[DTid.xy] = float4(saturate(current), 0.0f, 0.0f, 0.0f);
}
