#ifndef WI_WATER_WAVES_HF
#define WI_WATER_WAVES_HF

#include "globals.hlsli"

// ============================================================================
// PROCEDURAL WATER WAVES — shared by oceanCDLOD_PS and waterSurfacePS
// Pipeline stage: Pixel Shader.
// Wave shape after "Seascape" by Alexander Alekseev aka TDM, 2014
// https://www.shadertoy.com/view/Ms2SD1  (CC BY-NC-SA 3.0)
//
// The ocean and the dynamic water each carried their own copy of this (SEA_* / WTR_*), which is
// how they drifted apart. One implementation now, parameterised per caller.
//
// Three things were added on top of the original, all aimed at the same visible defect — a
// regular lattice of ridges over the whole water body that also crawled and moired at distance:
//
//  1. PER-OCTAVE LOD (this is the "mipmapping" a procedural surface never gets for free).
//     seaOctave is built from sin/cos, so every octave is a strictly periodic field. The octave
//     step multiplies frequency by 1.9 AND the coordinate by the rotation matrix, whose norm is
//     exactly 2.0 — so the EFFECTIVE frequency grows by 3.8x per octave. With the default
//     freq 0.16 that puts octave 0 at a ~39 m period and octave 4 at ~0.19 m. Anything under a
//     couple of pixels cannot be represented and only contributes aliasing, and the sum of
//     several such octaves is exactly the moire that shows up on distant water.
//     Each octave is now weighted by how many pixels its period covers and the loop exits once
//     the rest of the chain is sub-pixel — so distant water is both correct AND cheaper.
//
//  2. DOMAIN WARP. seaOctave evaluates 1-|sin(u)| separably in x and y and multiplies the two,
//     which is a SQUARE lattice by construction — the diagonal grid visible on open water. A
//     low-frequency warp of the input coordinate destroys the alignment without touching the
//     wave shape. Evaluated ONCE per pixel by the caller (WaterWaveWarp) and passed in as a
//     constant offset: the warp field is far lower frequency than the finite-difference epsilon,
//     so leaving it out of the gradient is not measurable, and it keeps the cost at 2 noise taps
//     per pixel instead of 6.
//
//  3. DUAL-FREQUENCY, mirroring the terrain's anti-tiling C (see terrainFBM.hlsli): the field is
//     evaluated a second time at a NON-HARMONIC scale ratio and blended by a low-frequency mask,
//     so whatever period survives is dissolved instead of repeating. Ratio 0.41 is the same
//     non-integer value the terrain uses, for the same reason: an integer ratio would re-align
//     the two lattices and change nothing.
// ============================================================================

struct WaterWaveParams
{
    int   iterations;    // octave count of the primary evaluation
    float height;        // amplitude of octave 0
    float choppy;
    float freq;          // base frequency (1/metres); octave 0 period = 2*PI/freq
    float2 warpOffset;   // world-space domain warp, from WaterWaveWarp() — see note 2
    float dualRatio;     // second evaluation's scale ratio (0 or 1 => disabled)
    float dualAmount;    // blend weight toward the second scale [0..1]
    float pixelWorld;    // world metres covered by one screen pixel at this point — see note 1
    float lodScale;      // multiplier on the LOD cutoff; >1 = softer/safer, <1 = crisper/noisier
};

static const float2x2 WATER_WAVE_OCT_M = float2x2(1.6, 1.2, -1.2, 1.6);
// |WATER_WAVE_OCT_M| per-axis norm. Kept as a named constant because the per-octave LOD below
// depends on it: get this wrong and the cutoff lands on the wrong octave.
static const float WATER_WAVE_OCT_COORD_SCALE = 2.0;
static const float WATER_WAVE_OCT_FREQ_SCALE  = 1.9;
// An octave is fully live once its period spans this many pixels, and fully dead at half of it.
static const float WATER_WAVE_LOD_PIXELS = 8.0;

float WaterWaveHash(float2 p)
{
    return frac(sin(dot(p, float2(127.1, 311.7))) * 43758.5453123);
}

float WaterWaveNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return -1.0 + 2.0 * lerp(
        lerp(WaterWaveHash(i),                WaterWaveHash(i + float2(1, 0)), u.x),
        lerp(WaterWaveHash(i + float2(0, 1)), WaterWaveHash(i + float2(1, 1)), u.x), u.y);
}

float WaterWaveOctave(float2 uv, float choppy)
{
    uv += WaterWaveNoise(uv);
    float2 wv  = 1.0 - abs(sin(uv));
    float2 swv = abs(cos(uv));
    wv = lerp(wv, swv, wv);
    return pow(1.0 - pow(wv.x * wv.y, 0.65), choppy);
}

// Low-frequency domain warp offset. Call ONCE per pixel and feed the result to every
// WaterWaveHeight evaluation of that pixel (including the finite-difference neighbours).
float2 WaterWaveWarp(float2 xz, float amount, float frequency)
{
    [branch]
    if (amount <= 0.0)
        return float2(0.0, 0.0);
    return float2(WaterWaveNoise(xz * frequency),
                  WaterWaveNoise(xz * frequency + 41.7)) * amount;
}

// One evaluation of the octave chain at a given scale. `scale` < 1 stretches the waves.
// `iterations` is passed separately so the anti-tiling pass can run a shorter chain.
float WaterWaveHeightAtScale(float2 xz, float t, WaterWaveParams p, float scale, int iterations)
{
    float  freq    = p.freq * scale;
    // Amplitude is NOT rescaled with `scale`. The second evaluation exists to change the wave
    // PATTERN, not its height: scaling the amplitude too would make the dual-frequency blend a
    // height blend as well, and the mask boundary would show up as a bulge in the normal.
    float  amp     = p.height;
    float  choppy  = p.choppy;
    // `scale` is applied to the FREQUENCY only (above), never to the coordinate: the octave
    // evaluates (uv + t) * freq, so scaling both would apply it twice (scale^2) and the second
    // evaluation would land at a completely different scale than requested.
    float2 uv      = xz + p.warpOffset;
    uv.x          *= 0.75;

    // Effective spatial frequency of the current octave, tracked explicitly: BOTH the frequency
    // multiplier and the coordinate rotation contribute to it (see note 1). Accumulated rather
    // than pow()'d per iteration.
    float  effFreq    = freq;
    float  coordScale = 1.0;
    float  h          = 0.0;

    [loop]
    for (int i = 0; i < iterations; ++i)
    {
        // Period of this octave in world metres, and how many screen pixels it spans.
        const float periodPx = (6.2831853 / max(effFreq, 1e-6)) / max(p.pixelWorld, 1e-6);
        const float cutoff   = WATER_WAVE_LOD_PIXELS * max(p.lodScale, 0.05);
        const float atten    = saturate(periodPx / max(cutoff, 1e-4) - 0.5);

        // Every later octave is strictly finer, so once this one is gone the rest are too.
        [branch]
        if (atten <= 0.0)
            break;

        float d  = WaterWaveOctave((uv + t) * freq, choppy);
              d += WaterWaveOctave((uv - t) * freq, choppy);
        h       += d * amp * atten;

        uv         = mul(uv, WATER_WAVE_OCT_M);
        freq      *= WATER_WAVE_OCT_FREQ_SCALE;
        coordScale = coordScale * WATER_WAVE_OCT_COORD_SCALE;
        effFreq    = freq * coordScale;
        amp       *= 0.22;
        choppy     = lerp(choppy, 1.0, 0.2);
    }
    return h;
}

float WaterWaveHeight(float2 xz, float t, WaterWaveParams p)
{
    float h = WaterWaveHeightAtScale(xz, t, p, 1.0, p.iterations);

    // Anti-tiling: dissolve the surviving period against a second, non-harmonic scale.
    [branch]
    if (p.dualAmount > 0.001 && p.dualRatio > 0.001 && p.dualRatio != 1.0)
    {
        // Shorter chain for the second evaluation: it is there to break up the LARGE-scale
        // repeat, and the fine octaves of the primary pass already cover the small detail. Two
        // full chains per height sample (times three for the finite difference) would double the
        // cost of the whole wave system for detail nobody can attribute to either field.
        const int dualIters = max(2, p.iterations - 2);
        const float h2 = WaterWaveHeightAtScale(xz, t, p, p.dualRatio, dualIters);
        // ~180 m mask: large enough that the two fields never swap inside one wave, small enough
        // that no single scale owns a whole bay.
        const float mix = saturate(WaterWaveNoise(xz * 0.0055) * 0.5 + 0.5);
        h = lerp(h, h2, mix * p.dualAmount);
    }
    return h;
}

// Finite-difference normal. eps should scale with view distance so distant tiles do not
// sample a gradient finer than their own footprint.
float3 WaterWaveNormal(float2 xz, float t, float eps, WaterWaveParams p)
{
    const float h0 = WaterWaveHeight(xz,                    t, p);
    const float hx = WaterWaveHeight(xz + float2(eps, 0.0), t, p) - h0;
    const float hz = WaterWaveHeight(xz + float2(0.0, eps), t, p) - h0;
    return normalize(float3(-hx, eps, -hz));
}

// World metres covered by one screen pixel at this shading point. Feeds WaterWaveParams::
// pixelWorld — the honest screen-space footprint, exactly what a mip level encodes for a texture.
// MUST be evaluated in uniform control flow (it takes derivatives).
float WaterWavePixelFootprint(float3 worldPos)
{
    const float2 dx = ddx(worldPos.xz);
    const float2 dy = ddy(worldPos.xz);
    return max(max(length(dx), length(dy)), 1e-4);
}

#endif // WI_WATER_WAVES_HF
