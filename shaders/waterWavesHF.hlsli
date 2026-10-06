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
//
//  4. DISTANCE ANTI-TILING (added because 1-3 all die exactly where the repeat becomes readable).
//     The dual chain is screen-footprint gated (WATER_WAVE_DUAL_PIXEL_CUTOFF) and the per-octave
//     LOD only removes octaves that are already sub-pixel — so on a wide shot the ONLY surviving
//     structure is octave 0, a strictly periodic ~39 m square lattice at full amplitude. That is
//     the visible "repeating texture" on open water. Three things fix it, all footprint-driven so
//     near water is untouched:
//       a) the base domain is ROTATED off the world axes (WATER_WAVE_BASE_ROT) and the dual
//          evaluation gets its OWN rotation, so the two lattices are not parallel;
//       b) the domain warp AMPLITUDE grows with the footprint (WATER_WAVE_WARP_FAR_BOOST) —
//          it is the cheapest per-pixel anti-tiling there is (2 noise taps for the whole pixel)
//          and it is the one that has to carry the far field alone;
//       c) a low-frequency AMPLITUDE ENVELOPE (WATER_WAVE_ENVELOPE_*) fades in exactly as the
//          dual chain fades out, breaking the uniform lattice into swell groups for ONE noise
//          tap instead of the 2-3 octave second chain it replaces (so it is a net saving).
//
//  5. WHOLE-CHAIN LOD. Past a configured footprint (waveFadeFootprint, per caller) no wave of any
//     octave can be represented at all, so the caller skips the entire chain and lets the normal
//     converge to flat — the reflection blur (probe mip / planar mip) stands in for the lost
//     roughness. This is the ocean's real shading LOD: at a city-builder camera the far sea is
//     most of the frame and it used to pay the full wave cost per pixel.
//
//  6. THREE TIERS instead of "waves -> mirror" (socrep 2026-09-26). Note 5 alone switched the
//     surface from the full chain straight to a flat mirror at ~110 m, which read as a visible
//     ring where the sun glitter and the ripples simply stopped. Now:
//       NEAR   (pixelWorld <  nearFootprint)          full chain + dual chain;
//       MID    (nearFootprint .. midFootprint)        the SAME chain cut to its first
//              midIterations octaves, no dual chain (envelope + warp boost still fight the
//              lattice) — same wave shape and amplitude, so the hand-over is a loss of fine
//              octaves, not a change of material; ~1/4 of the near cost;
//       MIRROR (past midFootprint, flat at 2x)        chain skipped, reflection blur takes over.
//     The near->mid transition is NOT a cross-fade of two fields: the tail octaves and the dual
//     chain are weighted by nearWeight inside ONE evaluation, so the band never pays twice.
//
//  7. WIND TRAVEL WITH DISPERSION (socrep 2026-10-05, ocean only — fresh water passes 0).
//     Seascape's own motion is the counter-moving pair (uv + t) / (uv - t): the surface "boils" in
//     place, it does not GO anywhere. WaterWaveParams::travel is the downwind distance octave 0 has
//     travelled (world metres, integrated on the CPU from the wind). A wave field translated by the
//     same distance at every scale reads as a texture sliding over the water, so each finer octave
//     travels WATER_WAVE_TRAVEL_DISPERSION times less: deep-water phase speed goes as sqrt(lambda)
//     and the effective wavelength shrinks by 3.8x per octave (note 1), i.e. 1/sqrt(3.8) = 0.513.
//     In octave-k coordinates a world shift D_k maps to D_k * M^k, so the offset is carried through
//     the loop as  tv <- (tv * M) * 0.513  — its magnitude grows only by (2 * 0.513)^k ~ 1.03^k, which
//     keeps the fine octaves numerically quiet however long the wind has been blowing.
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
    // THREE-TIER LOD (note 6). Octaves [0, midIterations) are the MID tier's coarse chain and are
    // always evaluated; octaves >= midIterations AND the dual chain belong to the NEAR tier only
    // and are weighted by nearWeight (1 = full near chain, 0 = mid chain only, loop exits early).
    // nearWeight = 1 with midIterations = iterations is exactly the old single-tier chain.
    int   midIterations;
    float nearWeight;
    // NEAR-FIELD DISTORTION GATE (socrep 2026-10-04). The dual chain lives only in the near tier,
    // and up close it does not dissolve a repeat — it visibly blends two wave shapes into one.
    // 1 = dual chain allowed in the near tier (legacy), 0 = never evaluated. The caller gates the
    // domain warp the same way (it is computed outside, see WaterWaveWarp).
    float nearDistort;
    // WIND TRAVEL (note 7): downwind distance octave 0 has moved, world metres (XZ). 0 = still.
    float2 travel;
    // VIEW-INDEPENDENT ENVELOPE (socrep 2026-10-06). 0 = legacy: the swell-group envelope (note 4c)
    // fades in with the screen footprint, so a patch of water gets calmer or rougher as the camera
    // zooms. 1 = the envelope is a function of the world only (full strength everywhere).
    float envelopeFixed;
};

static const float2x2 WATER_WAVE_OCT_M = float2x2(1.6, 1.2, -1.2, 1.6);
// |WATER_WAVE_OCT_M| per-axis norm. Kept as a named constant because the per-octave LOD below
// depends on it: get this wrong and the cutoff lands on the wrong octave.
static const float WATER_WAVE_OCT_COORD_SCALE = 2.0;
static const float WATER_WAVE_OCT_FREQ_SCALE  = 1.9;
// Per-octave travel ratio (note 7): 1 / sqrt(COORD_SCALE * FREQ_SCALE) = 1 / sqrt(3.8).
static const float WATER_WAVE_TRAVEL_DISPERSION = 0.5130;
// An octave is fully live once its period spans this many pixels, and fully dead at half of it.
static const float WATER_WAVE_LOD_PIXELS = 8.0;
// PERF: screen-space cutoff for the SECOND (anti-tiling) evaluation, in world metres per pixel.
// The dual chain exists to dissolve the LARGE-scale repeat of the primary field — a pattern that
// is only readable while a wave period still covers a decent number of pixels. Past this footprint
// the two fields differ by less than the per-octave LOD already removes, so the second chain (2-3
// more octaves, evaluated THREE times per pixel for the finite-difference normal) is paid for an
// effect nobody can see. Fully live at <= CUTOFF m/px, fully off at 2x that.
// NOTE: everything the dual chain stops doing past this point is picked up by the envelope +
// warp boost below (note 4) — the cutoff is a cost gate, not a licence to tile.
static const float WATER_WAVE_DUAL_PIXEL_CUTOFF = 0.20;
// PERF, the NEAR end of the same gate. The dual chain dissolves a LARGE-SCALE repeat, and a repeat
// needs at least a few periods on screen to be readable. Right up against the surface one octave-0
// period (~39 m on the ocean) spans most of the viewport, so there is no pattern to dissolve — and
// this is exactly the case where water fills the frame at 1:1 pixel density and the chain is the
// most expensive thing in it. Fully OFF below MIN, fully on at 2.5x MIN. Roughly 30-40 % of the
// wave cost back for the closest water, with nothing to see for it.
static const float WATER_WAVE_DUAL_PIXEL_MIN = 0.04;

// Base domain rotations (note 4a). seaOctave is a separable product of sin() in x and y, i.e. an
// AXIS-ALIGNED square lattice — which is why the repeat reads as an engine grid rather than as
// water. Rotating the base coordinate turns it into a swell direction; the dual evaluation gets a
// second, different angle so the two lattices cannot re-align. Both are orthonormal (no scaling —
// scaling here would change the effective frequency and break the per-octave LOD accounting).
static const float2x2 WATER_WAVE_BASE_ROT = float2x2( 0.8988, -0.4384,  0.4384, 0.8988); // ~26 deg
static const float2x2 WATER_WAVE_DUAL_ROT = float2x2( 0.6494,  0.7605, -0.7605, 0.6494); // ~-49 deg

// Extra domain-warp amplitude at distance (note 4b), as a multiple of the configured amount.
// Ramps in over the same footprint window the dual chain ramps out on.
static const float WATER_WAVE_WARP_FAR_BOOST = 2.5;
// Low-frequency amplitude envelope (note 4c): ~270 m features, +/-55 % of wave height.
static const float WATER_WAVE_ENVELOPE_FREQ   = 0.0037;
static const float WATER_WAVE_ENVELOPE_AMOUNT = 0.55;

float WaterWaveHash(float2 p)
{
    // Sin-based hashes DEGENERATE at world scale: p reaches a few hundred here (world metres x
    // frequency), dot() pushes the argument of sin() to ~1e5, and a float32 has ~7 bits of
    // fraction left at that magnitude. The "random" value then becomes a coherent function of
    // position — a large, soft, axis-aligned checker that is indistinguishable from texture
    // tiling and that no amount of warping removes, because it is not a period, it is precision
    // loss. Integer-style hash (Hoskins hash12): well conditioned at any coordinate, and cheaper
    // than the sin it replaces.
    float3 p3 = frac(float3(p.x, p.y, p.x) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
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
//
// pixelWorld drives the far boost (note 4b): past the dual chain's cutoff the warp is the only
// thing still fighting the lattice, so its amplitude ramps up to WARP_FAR_BOOST x the configured
// value. It stays OUT of the finite difference on purpose (the warp field is far lower frequency
// than eps); the boost makes that approximation slightly worse — a smooth few-percent slope
// under-read at long range, where the normal is being faded to flat anyway.
float2 WaterWaveWarp(float2 xz, float amount, float frequency, float pixelWorld)
{
    [branch]
    if (amount <= 0.0)
        return float2(0.0, 0.0);
    const float farRamp = saturate(pixelWorld / max(WATER_WAVE_DUAL_PIXEL_CUTOFF * 2.0, 1e-4) - 1.0);
    amount *= 1.0 + WATER_WAVE_WARP_FAR_BOOST * farRamp;
    return float2(WaterWaveNoise(xz * frequency),
                  WaterWaveNoise(xz * frequency + 41.7)) * amount;
}

// One evaluation of the octave chain at a given scale. `scale` < 1 stretches the waves.
// `iterations` is passed separately so the anti-tiling pass can run a shorter chain.
// `travel` = the wind travel of octave 0 (note 7) ALREADY rotated into the same frame as `xz`.
float WaterWaveHeightAtScale(float2 xz, float t, WaterWaveParams p, float scale, int iterations,
                             float2 travel)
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
    // Travel offset in the octave frame (note 7): same 0.75 squash as the coordinate, then carried
    // through the loop with the coordinate's rotation and the dispersion ratio.
    float2 tv      = travel;
    tv.x          *= 0.75;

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
        // Tier weight (note 6): the octaves past the mid chain fade out with the NEAR tier. Every
        // later octave is also past it, so a zero here ends the loop exactly like atten does.
        const float tier     = (i < p.midIterations) ? 1.0 : p.nearWeight;
        const float atten    = saturate(periodPx / max(cutoff, 1e-4) - 0.5) * tier;

        // Every later octave is strictly finer, so once this one is gone the rest are too.
        [branch]
        if (atten <= 0.0)
            break;

        const float2 uvt = uv - tv;   // downwind-travelled octave coordinate (note 7)
        float d  = WaterWaveOctave((uvt + t) * freq, choppy);
              d += WaterWaveOctave((uvt - t) * freq, choppy);
        h       += d * amp * atten;

        uv         = mul(uv, WATER_WAVE_OCT_M);
        tv         = mul(tv, WATER_WAVE_OCT_M) * WATER_WAVE_TRAVEL_DISPERSION;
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
    // Rotated base domain (note 4a) — the lattice is no longer aligned with the world axes. The
    // wind travel is a world vector, so it is rotated with exactly the same matrix as xz.
    float h = WaterWaveHeightAtScale(mul(xz, WATER_WAVE_BASE_ROT), t, p, 1.0, p.iterations,
                                     mul(p.travel, WATER_WAVE_BASE_ROT));

    // PERF: screen-footprint WINDOW on the anti-tiling chain (see the two cutoff constants).
    // Computed from the same pixelWorld the per-octave LOD uses. Far water drops a whole second
    // octave chain per height sample (the envelope below takes over); water right under the
    // camera drops it too, because a repeat that big cannot be read from that close.
    const float dualFar  = saturate(2.0 - p.pixelWorld / max(WATER_WAVE_DUAL_PIXEL_CUTOFF, 1e-4));
    const float dualNear = smoothstep(WATER_WAVE_DUAL_PIXEL_MIN,
                                      WATER_WAVE_DUAL_PIXEL_MIN * 2.5, p.pixelWorld);
    const float dualFade = dualFar * dualNear;
    // The dual chain is a NEAR-tier luxury (note 6): the mid tier drops it and keeps only the
    // envelope below, which is keyed on the configured amount and therefore stays on.
    const float dualAmount = p.dualAmount * dualFade * p.nearWeight * p.nearDistort;

    // Anti-tiling: dissolve the surviving period against a second, non-harmonic scale.
    [branch]
    if (dualAmount > 0.001 && p.dualRatio > 0.001 && p.dualRatio != 1.0)
    {
        // Shorter chain for the second evaluation: it is there to break up the LARGE-scale
        // repeat, and the fine octaves of the primary pass already cover the small detail. Two
        // full chains per height sample (times three for the finite difference) would double the
        // cost of the whole wave system for detail nobody can attribute to either field.
        const int dualIters = max(2, p.iterations - 2);
        // Second rotation as well: at the same scale ratio but a parallel lattice the blend only
        // beats between two aligned grids, which is a moire, not a dissolve.
        // Its waves are 1/dualRatio longer, so by the same dispersion rule they travel
        // 1/sqrt(dualRatio) faster than the primary octave 0 (note 7).
        const float h2 = WaterWaveHeightAtScale(mul(xz, WATER_WAVE_DUAL_ROT), t, p, p.dualRatio, dualIters,
                                                mul(p.travel, WATER_WAVE_DUAL_ROT) * rsqrt(p.dualRatio));
        // ~180 m mask: large enough that the two fields never swap inside one wave, small enough
        // that no single scale owns a whole bay.
        const float mix = saturate(WaterWaveNoise(xz * 0.0055) * 0.5 + 0.5);
        h = lerp(h, h2, mix * dualAmount);
    }

    // Far-field anti-tiling (note 4c). Fades IN as the dual chain fades out, so the total anti-
    // tiling budget never drops to zero: one noise tap replacing a 2-3 octave chain. Modulating
    // the amplitude turns the uniform lattice into swell groups — calm patches next to rough ones
    // — which is what actually removes the "same tile everywhere" read at a wide camera angle.
    // The envelope is smooth over ~270 m, so the extra term it adds to the finite-difference
    // gradient is a long, gentle undulation, not a normal artefact.
    // Driven by dualFar, NOT dualFade: the near gate above turns the dual chain off because there
    // is no readable repeat that close, so the replacement must stay off there too — keying it on
    // dualFade would switch the envelope to full strength right under the camera.
    // Scaled by the configured dualAmount as well, because this IS the dual chain's replacement:
    // setting waveDualAmount to 0 means "no anti-tiling", and it has to mean that at every range.
    const float envAmount = WATER_WAVE_ENVELOPE_AMOUNT * lerp(1.0 - dualFar, 1.0, saturate(p.envelopeFixed))
                          * saturate(p.dualAmount * 2.0);
    [branch]
    if (envAmount > 0.001)
    {
        const float env = WaterWaveNoise(xz * WATER_WAVE_ENVELOPE_FREQ); // [-1,1]
        h *= 1.0 + env * envAmount;
    }
    return h;
}

// Finite-difference normal. eps should scale with view distance so distant tiles do not
// sample a gradient finer than their own footprint.
//
// outHeight returns the CENTRE sample. Both callers also need the wave height itself (foam
// pulses on crests) and used to call WaterWaveHeight a fourth time for it — a whole extra
// octave chain per pixel for a value this function had already computed and thrown away.
float3 WaterWaveNormal(float2 xz, float t, float eps, WaterWaveParams p, out float outHeight)
{
    const float h0 = WaterWaveHeight(xz,                    t, p);
    const float hx = WaterWaveHeight(xz + float2(eps, 0.0), t, p) - h0;
    const float hz = WaterWaveHeight(xz + float2(0.0, eps), t, p) - h0;
    outHeight = h0;
    return normalize(float3(-hx, eps, -hz));
}

// Overload for callers that do not need the centre height.
float3 WaterWaveNormal(float2 xz, float t, float eps, WaterWaveParams p)
{
    float unusedHeight;
    return WaterWaveNormal(xz, t, eps, p, unusedHeight);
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

// Whole-chain wave LOD (note 5). 1 = evaluate the waves normally, 0 = the caller must SKIP the
// chain and use a flat normal; in between the caller lerps its normal toward flat so the tier
// change is a gradient, not a ring.
//
// Driven by the footprint rather than by distance, so it means the same thing at any FOV, camera
// height or resolution: `fadeFootprint` is "how many world metres one pixel has to cover before a
// wave is no longer a wave". Note that the per-octave LOD alone never reaches this point in
// practice — octave 0 of the ocean has a ~39 m period, which is still 4 pixels wide at 10 m/px,
// so without this the coarse lattice survives (at full amplitude) all the way to the horizon.
// 0 disables the LOD entirely.
float WaterWaveDetailLOD(float pixelWorld, float fadeFootprint)
{
    [branch]
    if (fadeFootprint <= 0.0)
        return 1.0;
    return 1.0 - smoothstep(fadeFootprint, fadeFootprint * 2.0, pixelWorld);
}

// Three-tier wave LOD (note 6).
//   nearWeight: 1 = full near chain, 0 = mid chain only (feeds WaterWaveParams::nearWeight);
//   alive:      1 = waves, 0 = flat mirror — the caller skips the chain at 0 and lerps its
//               normal toward flat in between (the job WaterWaveDetailLOD used to do alone).
// midFootprint <= 0 disables the mid tier (legacy: alive == nearWeight, mirror right after the
// near tier). The mid tier may not start before the near one has fully faded (2x nearFootprint),
// otherwise alive would drop while tail octaves are still being faded — a double fade.
struct WaterWaveTiers
{
    float nearWeight;
    float alive;
};

WaterWaveTiers WaterWaveTierWeights(float pixelWorld, float nearFootprint, float midFootprint)
{
    WaterWaveTiers t;
    t.nearWeight = WaterWaveDetailLOD(pixelWorld, nearFootprint);
    t.alive      = t.nearWeight;
    [branch]
    if (nearFootprint > 0.0 && midFootprint > 0.0)
    {
        const float m = max(midFootprint, nearFootprint * 2.0);
        t.alive = 1.0 - smoothstep(m, m * 2.0, pixelWorld);
    }
    return t;
}

#endif // WI_WATER_WAVES_HF
