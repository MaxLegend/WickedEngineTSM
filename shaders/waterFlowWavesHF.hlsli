#ifndef WI_WATER_FLOW_WAVES_HF
#define WI_WATER_FLOW_WAVES_HF

#include "globals.hlsli"
#include "waterWavesHF.hlsli"   // WaterWaveNoise / WaterWavePixelFootprint

// ============================================================================
// FLOW-DRIVEN WATER RIPPLES — dynamic (simulated) water ONLY.
// Pipeline stage: Pixel Shader (waterSurfacePS).
//
// WHY THIS EXISTS
// ---------------
// The dynamic water used to be shaded with the SAME Seascape octave chain as the ocean
// (waterWavesHF.hlsli). That field is a function of world position and time alone: it knows
// nothing about the simulation, so a lake and a river got identical open-sea chop and the
// direction the water is actually running was invisible. On a body with almost no current
// that chop is pure noise on top of a surface that should read as level.
//
// Here the wave field is driven by the SIMULATION's own per-cell velocity (flow texture .zw,
// written by waterBufferToTextureCS from WaterCell::velocityX/Z), so:
//   * a cell whose water is moving to a neighbour gets ripples ALIGNED WITH and TRAVELLING
//     ALONG that movement — the surface itself shows where the water goes;
//   * a cell in equilibrium (all 8 neighbours at the same level ⇒ the solver produces no net
//     outflow ⇒ velocity decays to ~0) gets only a very slow, very large swell, i.e. a level
//     mirror. That is the "lake" case.
// The still/moving split is a smoothstep over the velocity magnitude, not a hard test, so a
// pond settling down loses its ripples over a second instead of snapping flat.
//
// THREE THINGS WORTH KNOWING BEFORE TOUCHING THIS
// -----------------------------------------------
//  1. NEVER PROJECT WORLD COORDINATES ONTO A VARYING DIRECTION. The obvious way to build a
//     ripple train across the flow is sin(k * dot(xz, dir)). It is wrong here: `dir` varies
//     from pixel to pixel, so the gradient of dot(xz,dir) picks up a term (d dir/dx)·xz, and
//     |xz| is a world coordinate in the thousands. The "wave" then has an apparent frequency
//     hundreds of times the intended one and aliases into hash. Everything below is built
//     only from POSITION OFFSETS (xz ± dir*d), whose gradient stays near identity.
//
//  2. ANISOTROPY FOR FREE. Two noise taps separated along the flow give both cues at once:
//     their SUM is a low-pass along the flow (features stretched downstream = streamlines),
//     their DIFFERENCE is a high-pass along the flow (crest lines lying across it). One pair
//     of taps, both looks — which is what keeps this cheaper than the octave chain it
//     replaces (12 gradient-noise taps per pixel including the finite-difference normal, vs
//     ~24 noise taps plus ~50 transcendentals for the 4-octave Seascape chain + dual pass).
//
//  3. PING-PONG ADVECTION WITH A UNIFORM, BOUNDED TRAVEL — and both words matter.
//     Advecting by dir*speed*time shears without bound: the offset grows with time, so its
//     spatial derivative grows with it too, and a velocity field that differs cell to cell
//     degenerates into ever finer stripes. The ping-pong (two copies half a cycle apart, each
//     offset reset every cycle, triangle cross-fade) bounds the offset to ONE CYCLE of travel
//     — but that is only a fix if one cycle of travel is itself small.
//
//     THE FIRST VERSION OF THIS FILE GOT THAT WRONG and the failure is worth recording,
//     because it is the exact symptom that was reported: "the ripples build up more and more
//     distortion, then snap back to default". Travel per cycle was speed * advect * CYCLE with
//     the RAW simulation velocity, and that velocity turned out to reach ~8 (not the ~0.01 the
//     model was sized for — a strong source drives the deep centre cells into the solver's
//     0.125*depth outflow clamp). At advect 15 and a 2 s cycle that is ~250 m of travel per
//     cycle against a ~4 m ripple: the sampling map folds over itself many times, the field
//     turns to hash, and every cycle boundary snaps it back to the undistorted noise.
//
//     The rule that keeps it stable: the sampling map q = xz - dir*offset must not fold, i.e.
//     |grad(dir*offset)| < 1. Two independent terms:
//       * offset * |grad dir|  — unavoidable (the flow field turns), bounded by keeping the
//         offset to about one ripple feature;
//       * |grad offset|        — ELIMINATED by making the offset magnitude UNIFORM across the
//         draw. That is why travel is derived from the ripple scale and a dimensionless
//         constant, and NOT from the per-pixel speed. The sense of "how fast" is carried by
//         the ripple AMPLITUDE (which is already scaled by flowAmount) and by the direction
//         itself; buying a speed-proportional crawl back would cost exactly the instability
//         this note exists to prevent.
// ============================================================================

// Seconds per ping-pong cycle (see note 3). Also a feature's whole visible LIFETIME: it fades
// in at offset 0, streams the full travel distance, and fades out. Must be a COMPILE-TIME
// CONSTANT, never per-pixel — frac() of a spatially varying phase puts wrap seams between
// neighbouring pixels. Crawl = travel / cycle.
static const float WATER_FLOW_CYCLE_SECONDS = 2.5;
// Hard ceiling on travel per cycle, in ripple features, whatever the configuration asks for.
// This is the fold budget: the surviving distortion term is offset * |grad dir|, so 6 features
// (~15 m at a 2.5 m ripple) folds only where the flow direction turns a full radian inside 15 m,
// which the bilinear 16 m flow field practically only does at a reversal — where the speed, and
// therefore the ripple amplitude, is near zero anyway.
static const float WATER_FLOW_MAX_TRAVEL_FEATURES = 6.0;
// World-space domain offset applied to the SECOND ping-pong copy so the two layers sample
// DECORRELATED noise (~50 lattice cells apart at the default scale).
//
// Both copies used to read the same field at offsets exactly 0.5*travel apart, and the triangle
// weights make the weighted-mean offset EXACTLY 0.5*travel at every instant — so the two copies
// ghosted against each other into a pattern whose ensemble never advanced. That is the reported
// "the ripples wobble but stand still, they do not flow". Decorrelating the layers removes both
// the double image and that cancellation: each layer streams its own features from 0 to travel
// while fading in and out, and the hand-over reads as a cross-dissolve between two moving
// fields instead of one field beating against a shifted copy of itself.
static const float2 WATER_FLOW_LAYER1_DOMAIN = float2(137.0, 61.0);

// Directional tap separation as a fraction of one noise feature (see note 2). Small enough
// that the two taps stay correlated — that is what makes their difference a directional
// derivative instead of two unrelated samples.
static const float WATER_FLOW_TAP_SEPARATION = 0.40;

// Split of the two taps into the two cues. streak = along the flow, band = across it.
static const float WATER_FLOW_STREAK_WEIGHT = 0.35;
static const float WATER_FLOW_BAND_WEIGHT   = 0.65;

// Still-water swell: ~18 m features drifting a couple of centimetres a second. This is what a
// LAKE is allowed to have — enough that the mirror is not a plastic plane, far too slow and
// too large to read as chop.
static const float WATER_FLOW_STILL_FREQ  = 0.055;
static const float WATER_FLOW_STILL_DRIFT = 0.013;

struct WaterFlowWaveParams
{
    float2 dir;        // unit flow direction in world XZ (any value when amount == 0)
    float  amount;     // [0..1] how much this pixel counts as MOVING (still → 0)
    float  scale;      // ripple features per metre (0.35 ≈ 3 m features)
    float  amplitude;  // metres of ripple height at amount == 1 (normal only, no displacement)
    float  stillAmp;   // metres of the calm swell (applied everywhere, moving or not)
    // Travel per ping-pong cycle in RIPPLE FEATURES — dimensionless, and the same value for
    // every pixel of the draw. See note 3: making this per-pixel is what folded the sampling
    // map. Clamped to WATER_FLOW_MAX_TRAVEL_FEATURES here regardless of what the caller asks.
    float  travelFeatures;
    float  time;
    // THREE-TIER LOD (see WaterFlowWaveTierWeights). nearWeight scales the full ripple field
    // (two directional taps per layer); midWeight scales the COARSE mid field — same advected
    // ping-pong, but one tap per layer at midScale (< scale, i.e. bigger features that stay
    // representable further out). nearWeight = 1, midWeight = 0 is the old single-tier field.
    float  nearWeight;
    float  midWeight;
    float  midScale;
};

// Mid-tier layer: ONE tap instead of the directional pair — the streak/band split needs a
// feature spanning several pixels to be readable, which is exactly what the mid range no
// longer has; what survives there is "moving roughness", and that is one noise tap.
float WaterFlowLayerCoarse(float2 xz, float2 dir, float scale, float offset)
{
    return WaterWaveNoise((xz - dir * offset) * scale);
}

// One ping-pong half. `offset` is how far UPSTREAM the sampling position is pulled, in metres.
float WaterFlowLayer(float2 xz, float2 dir, float scale, float offset)
{
    const float2 q = xz - dir * offset;                       // advected sampling position
    const float  d = WATER_FLOW_TAP_SEPARATION / max(scale, 1e-4);
    const float  a = WaterWaveNoise((q + dir * d) * scale);
    const float  b = WaterWaveNoise((q - dir * d) * scale);
    // sum  = smoothed ALONG the flow  → streaks running downstream
    // diff = sharpened ALONG the flow → crest lines lying across the flow
    return (a + b) * WATER_FLOW_STREAK_WEIGHT
         + (a - b) * WATER_FLOW_BAND_WEIGHT;
}

float WaterFlowWaveHeight(float2 xz, WaterFlowWaveParams p)
{
    float h = 0.0;

    // ── STILL SURFACE ────────────────────────────────────────────────────────
    // Present at every pixel. On a cell in equilibrium this is the ONLY term, which is the
    // whole point: a lake gets a level surface, not sea chop.
    [branch]
    if (p.stillAmp > 1e-5)
    {
        const float2 drift = float2(p.time * WATER_FLOW_STILL_DRIFT,
                                    p.time * -WATER_FLOW_STILL_DRIFT * 0.7);
        h += WaterWaveNoise(xz * WATER_FLOW_STILL_FREQ + drift) * p.stillAmp;
    }

    // ── MOVING SURFACE ───────────────────────────────────────────────────────
    [branch]
    if (p.amount > 0.001)
    {
        const float phase = p.time / WATER_FLOW_CYCLE_SECONDS;
        const float f0    = frac(phase);
        const float f1    = frac(phase + 0.5);
        // Metres of travel per cycle. UNIFORM across the draw (a ripple-feature count over the
        // ripple scale, both constants of the frame) — this is what makes |grad offset| exactly
        // zero and the sampling map non-folding. See note 3.
        const float travel = min(p.travelFeatures, WATER_FLOW_MAX_TRAVEL_FEATURES)
                           / max(p.scale, 1e-4);
        // Each copy's offset ramps 0 -> travel over its own cycle and then SNAPS back to 0.
        // The one thing the cross-fade has to guarantee is that the snap happens while that
        // copy has ZERO weight. Copy 0 resets at f0 = 0 and 1, copy 1 at f0 = 0.5, so:
        //     weight(copy 0) = 1 - |1 - 2*f0|   → 0 at f0 = 0 and 1   ✓
        //     weight(copy 1) =     |1 - 2*f0|   → 0 at f0 = 0.5       ✓
        // which is lerp(l0, l1, w). GETTING THIS PAIR THE WRONG WAY ROUND — lerp(l1, l0, w) —
        // gives each copy FULL weight exactly at its own reset, and the whole field snaps back
        // a full travel every cycle ("the waves creep forward, then jerk and jump back").
        // Verify by checking the cycle seam: at f0 -> 1 the result is layer 1 at 0.5*travel,
        // and at f0 = 0 it is layer 1 at 0.5*travel — identical, so the seam is continuous.
        //
        // Continuity alone is NOT enough to read as flow, and both of the remaining pieces had
        // to be got right too (see the constants above): the two layers must sample
        // DECORRELATED noise, or their weighted-mean offset is pinned at 0.5*travel and the
        // pattern wobbles in place instead of advancing; and `travel` has to span several
        // ripple widths, or a feature dies before the eye can follow it.
        const float w  = abs(1.0 - 2.0 * f0);
        [branch]
        if (p.nearWeight > 0.001)
        {
            const float l0 = WaterFlowLayer(xz,                            p.dir, p.scale, f0 * travel);
            const float l1 = WaterFlowLayer(xz + WATER_FLOW_LAYER1_DOMAIN, p.dir, p.scale, f1 * travel);
            h += lerp(l0, l1, w) * p.amplitude * p.amount * p.nearWeight;
        }

        // MID tier. Same cycle, same weights, same UNIFORM travel rule (note 3) — only the
        // feature size differs, and travel is re-derived from it so the mid field crawls the
        // same number of its OWN features per cycle. Amplitude is scaled by scale/midScale so
        // the SLOPE (what the normal and the sun glitter actually see) matches the near field:
        // the hand-over changes the feature size, not how rough the water reads.
        [branch]
        if (p.midWeight > 0.001 && p.midScale > 1e-4)
        {
            const float travelMid = min(p.travelFeatures, WATER_FLOW_MAX_TRAVEL_FEATURES) / p.midScale;
            const float m0 = WaterFlowLayerCoarse(xz,                            p.dir, p.midScale, f0 * travelMid);
            const float m1 = WaterFlowLayerCoarse(xz + WATER_FLOW_LAYER1_DOMAIN, p.dir, p.midScale, f1 * travelMid);
            const float slopeMatch = p.scale / p.midScale;
            h += lerp(m0, m1, w) * p.amplitude * p.amount * slopeMatch * p.midWeight;
        }
    }

    return h;
}

// Finite-difference normal. `eps` should follow the screen footprint so a distant pixel does
// not sample a gradient finer than itself. outHeight returns the centre sample (the foam
// crest pulse needs it, and re-evaluating the field for it would be a 4th chain).
float3 WaterFlowWaveNormal(float2 xz, float eps, WaterFlowWaveParams p, out float outHeight)
{
    const float h0 = WaterFlowWaveHeight(xz,                    p);
    const float hx = WaterFlowWaveHeight(xz + float2(eps, 0.0), p) - h0;
    const float hz = WaterFlowWaveHeight(xz + float2(0.0, eps), p) - h0;
    outHeight = h0;
    return normalize(float3(-hx, eps, -hz));
}

// Screen-footprint LOD for the ripple field, derived from the RIPPLE'S OWN feature size
// instead of the shared waterWaveFadeFootprint. The shared value is tuned for the ocean's
// ~39 m octave-0 swell, and reusing it here would kill the ripples at ~95 m — but the ripples
// are the only readable evidence that the water is moving, and a 3 m feature is still a
// dozen pixels wide far past that. Fades out when one feature drops below ~6 px and is gone
// at ~3 px, which is the honest representable limit.
// 1 = evaluate normally, 0 = caller must SKIP the chain and use the flat grid normal.
float WaterFlowWaveDetailLOD(float pixelWorld, float scale)
{
    const float featureWorld = 1.0 / max(scale, 1e-3);
    return 1.0 - smoothstep(featureWorld / 6.0, featureWorld / 3.0, pixelWorld);
}

// Three-tier flow LOD (same model as WaterWaveTierWeights, waterWavesHF note 6):
//   NEAR   the full ripple field, until its own features stop being representable;
//   MID    coarse ripples at scale*midScaleMul, until THEIR features stop being representable
//          or midFootprint (m/px) is reached, whichever is first;
//   MIRROR the flat grid normal.
// Unlike the ocean (one chain, tail octaves faded) near and mid here are two DIFFERENT fields,
// so the band between them cross-fades with an energy-preserving pair of weights — a plain
// w / (1-w) mix of two independent noises loses ~30 % of its slope in the middle, which would
// read as a calm ring exactly where the tiers meet. Only that band evaluates both.
// midFootprint <= 0 or midScaleMul <= 0 disables the mid tier (legacy single-tier behaviour).
// `alive` is the blend weight toward the wave normal; legacy: alive == the near LOD.
struct WaterFlowWaveTiers
{
    float nearWeight;
    float midWeight;
    float midScale;
    float alive;
};

WaterFlowWaveTiers WaterFlowWaveTierWeights(float pixelWorld, float scale, float midScaleMul,
                                            float midFootprint)
{
    WaterFlowWaveTiers t;
    const float nearLod = WaterFlowWaveDetailLOD(pixelWorld, scale);
    t.nearWeight = 1.0;
    t.midWeight  = 0.0;
    t.midScale   = 0.0;
    t.alive      = nearLod;
    [branch]
    if (midFootprint > 0.0 && midScaleMul > 0.0 && midScaleMul < 1.0)
    {
        t.midScale = scale * midScaleMul;
        const float midLod  = WaterFlowWaveDetailLOD(pixelWorld, t.midScale)
                            * (1.0 - smoothstep(midFootprint, midFootprint * 2.0, pixelWorld));
        const float wn   = nearLod;
        const float wm   = 1.0 - nearLod;
        const float norm = rsqrt(max(wn * wn + wm * wm, 1e-4));
        t.nearWeight = wn * norm;
        t.midWeight  = wm * norm * midLod;
        t.alive      = saturate(nearLod + wm * midLod);
    }
    return t;
}

#endif // WI_WATER_FLOW_WAVES_HF
