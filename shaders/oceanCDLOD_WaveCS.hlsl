// oceanCDLOD_WaveCS.hlsl
// Wave compute shader for CDLOD ocean — uses CDLODOceanCB instead of OceanSurfaceAllParams.
// Pipeline stage: Compute. Output: x = wave VERTEX DISPLACEMENT in metres (shallow-water fade
// already baked in); .yzw are zero.
//
// PERF (this shader used to be ~4x this cost for nothing):
//   It also wrote a surface NORMAL into .yz, computed with a groupshared 18x18 tile, a
//   GroupMemoryBarrierWithGroupSync and four border-thread branches — each border thread paying a
//   second GetDepthAndShoreDir (3 heightmap fetches) plus a second full ComputeWaveHeight, i.e.
//   ~25 % of every group doing double work. Nothing ever read that normal: oceanCDLOD_VS samples
//   `.x` only, and the PS shades with its own procedural Seascape normal (waterWavesHF.hlsli).
//   The whole normal path is deleted here, and OCEAN_WAVE_TEX_SIZE dropped 1024 -> 512 on the C++
//   side (the shortest wave in ComputeWaveHeight is the shore train at k = 0.055 -> a ~114 m
//   period, still ~14 texels across at 512 over a 4 km map). Each thread now does exactly one
//   GetDepthAndShoreDir and one ComputeWaveHeight, and there are 4x fewer of them.

#include "globals.hlsli"
#include "ShaderInterop_CDLODOcean.h"

RWTexture2D<float4> outputWaveData : register(u0);

float GetDepthAndShoreDir(float2 worldXZ, out float2 shoreDir)
{
    shoreDir = float2(0, 0);
    if (oceanTerrainHeightmapIndex < 0)
        return oceanMaxVisibleDepth;

    float2 tUV = float2(
        (worldXZ.x - terrainOriginX) * terrainInvSizeX,
        (worldXZ.y - terrainOriginZ) * terrainInvSizeZ);

    if (!all(saturate(tUV) == tUV))
        return oceanMaxVisibleDepth;

    const float uvStep = 0.008;
    float h  = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV,                       0);
    float hR = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(uvStep, 0),    0);
    float hU = bindless_textures_float[descriptor_index(oceanTerrainHeightmapIndex)].SampleLevel(sampler_linear_clamp, tUV + float2(0,    uvStep), 0);

    float gx = hR - h;
    float gz = hU - h;
    float gLen = length(float2(gx, gz));
    if (gLen > 0.0001)
        shoreDir = normalize(float2(gx, gz));

    float terrainY = terrainYMin + h * terrainYRange;
    return clamp(oceanLevelY - terrainY, 0.0, oceanMaxVisibleDepth);
}

// ─── WIND SWELL (socrep 2026-10-05) ──────────────────────────────────────────────────────────
// The swell is NOT one wave train turned toward the wind. The wind direction keeps turning
// (ClimateSystem rotates it continuously) and a phase dot(x, windDir)*k at x = 8 km is ~220 rad:
// a 0.01 rad turn of the wind would slide the whole sea by a third of a wavelength per frame.
// Instead there are SWELL_TRAINS fixed directions with fixed wavenumbers, and the wind only
// decides how much ENERGY each of them carries (a cos^n directional spreading, the way a real
// wind sea is described). Turning the wind moves energy between trains — smoothly, no phase jump.
static const uint  SWELL_TRAINS     = 8;
// Non-harmonic wavenumber multipliers, so the crossing trains never re-align into a lattice.
static const float SWELL_K_MUL[8]   = { 1.00, 0.83, 1.19, 0.91, 1.07, 0.77, 1.31, 0.96 };
static const float SWELL_PHASE0[8]  = { 0.0, 2.1, 4.4, 1.3, 5.6, 3.2, 0.7, 4.9 };
static const float SWELL_DIR_OFFSET = 0.19;   // rad: no train runs exactly along a world axis
static const float SWELL_BASE_K     = 0.028;  // x oceanWaveFrequency -> ~224 m base wavelength
static const float GRAVITY          = 9.81;

// Pure procedural wave height — no terrain reads. Pass depth/shoreDir from GetDepthAndShoreDir.
//   BASE SWAY  — wind-independent breathing, on its own constant clock (oceanTime*oceanWaveSpeed);
//                the only motion left in a dead calm.
//   WIND SWELL — SWELL_TRAINS directional trains, amplitude and clock from the wind (CPU-integrated
//                oceanGeomTime), phase speed of each train from deep-water dispersion w = sqrt(g k).
//   SHORE      — the wave train running up the coast, amplitude from the wind, same wind clock.
float ComputeWaveHeight(float worldX, float worldZ, float depth, float2 shoreDir)
{
    const float  shallowFade = saturate(depth / 0.6);
    const float2 p  = float2(worldX, worldZ);
    const float  tb = oceanTime * oceanWaveSpeed;   // base clock: constant rate, wind-independent
    const float  tg = oceanGeomTime;                // wind clock: rate integrated from the wind

    float bFreq  = oceanWaveFrequency * 0.007;
    float breath = sin(worldX * bFreq        + worldZ * bFreq * 0.71 + tb * 0.60) * 0.55
                 + sin(worldX * bFreq * 1.43 - worldZ * bFreq * 0.88 + tb * 0.45) * 0.45;
    breath *= oceanBaseSwayAmplitude;

    float swell = 0.0;
    [branch]
    if (oceanSwellAmplitude > 1e-4)
    {
        float sum = 0.0, energy = 0.0;
        [unroll]
        for (uint i = 0; i < SWELL_TRAINS; ++i)
        {
            const float  ang = (float)i * (6.2831853 / (float)SWELL_TRAINS) + SWELL_DIR_OFFSET;
            const float2 d   = float2(cos(ang), sin(ang));
            // Downwind half only: a wind does not raise waves running into it.
            const float  w   = pow(saturate(dot(d, oceanWindDir)), max(oceanSwellSpread, 0.5));
            const float  k   = oceanWaveFrequency * SWELL_BASE_K * SWELL_K_MUL[i];
            const float  om  = sqrt(GRAVITY * k);
            sum    += w * sin(dot(p, d) * k - tg * om + SWELL_PHASE0[i]);
            energy += w * w;
        }
        // Energy normalisation: random-phase trains add in RMS, so the sea keeps ~the configured
        // amplitude whether the wind sits on one train or between two.
        swell = sum * rsqrt(max(energy, 1e-4)) * oceanSwellAmplitude;
    }

    float shoreProximity = saturate(1.0 - depth / 25.0);
    shoreProximity = shoreProximity * shoreProximity;

    float shoreWave = 0.0;
    [branch]
    if (oceanShoreWaveAmplitude > 1e-4 && shoreProximity > 0.002 && length(shoreDir) > 0.0001)
    {
        // Rates 1.54 / 0.275 / 0.11 = the old 2.8 / 0.5 / 0.2 x the old base speed 0.55, so a storm
        // (wind clock rate 1) surfs exactly as fast as the pre-wind sea did.
        float k     = oceanWaveFrequency * 0.055;
        float phase = dot(p, shoreDir) * k - tg * 1.54;

        shoreWave  = sin(phase)                   * 0.80
                   + sin(phase * 1.87 - tg * 0.275) * 0.25
                   + sin(phase * 0.45 - tg * 0.11)  * 0.35;

        shoreWave *= oceanShoreWaveAmplitude * shoreProximity;
    }

    return (breath + swell + shoreWave) * shallowFade * oceanWaveAmplitude;
}

[numthreads(16, 16, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    uint texW, texH;
    outputWaveData.GetDimensions(texW, texH);

    // Bounds check FIRST now. It used to sit after the group barrier (it had to: every thread of
    // the group has to reach GroupMemoryBarrierWithGroupSync or the result is undefined), which
    // meant out-of-range threads still ran the full wave evaluation. With the barrier gone they
    // can leave immediately.
    if (DTid.x >= texW || DTid.y >= texH)
        return;

    // TEXEL CENTRES (socrep 2026-10-05). Was DTid / (dim - 1), i.e. texel i evaluated at the CORNER
    // grid, while oceanCDLOD_VS samples it bilinearly at the CENTRE grid ((i + 0.5) / dim): every
    // wave was published up to half a texel (16 m on a 16 km map) away from where it was computed,
    // shifted toward -X/-Z on one half of the map and +X/+Z on the other.
    float2 uv = (float2(DTid.xy) + 0.5) / float2(texW, texH);

    // Map UV [0,1] to world XZ using CDLOD ocean coverage bounds
    float worldX = oceanWorldMin.x + uv.x * oceanWorldSizeX;
    float worldZ = oceanWorldMin.y + uv.y * oceanWorldSizeZ;

    float2 shoreDir;
    float  depth  = GetDepthAndShoreDir(float2(worldX, worldZ), shoreDir);
    float  height = ComputeWaveHeight(worldX, worldZ, depth, shoreDir);

    // Store: x = displacement (shallowFade baked in). yzw unused — see the header note.
    outputWaveData[DTid.xy] = float4(height, 0, 0, 0);
}
