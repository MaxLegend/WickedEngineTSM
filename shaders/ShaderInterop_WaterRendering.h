#ifndef SHADERINTEROP_WATER_RENDERING_H
#define SHADERINTEROP_WATER_RENDERING_H

#include "ShaderInterop.h"

// Per-cell freeze field resolution. Defined here (guarded) instead of including
// ShaderInterop_Water.h — that header's WaterRenderParams CBUFFER shares member
// names (deepWaterColor/waveAmplitude/waveFrequency) with WaterSurfaceParams
// below, and two CBUFFERs with the same member names collide in HLSL. Keep the
// value in sync with ShaderInterop_Water.h.
#ifndef WATER_FREEZE_FIELD_DIM
#define WATER_FREEZE_FIELD_DIM 128
#endif

// ============================================================================
// WATER RENDERING SHADER INTEROP
// Shared structures between C++ and HLSL for water surface rendering
// ============================================================================

// Constant buffer for water surface rendering parameters
// Using constant buffer instead of push constants because push constants
// are limited to 48 bytes (12 * 4) in WickedEngine
CBUFFER(WaterSurfaceParams, CBSLOT_RENDERER_WATER_SURFACE)
{
    float4 waterColor;              // Base water color (RGBA)
    float4 deepWaterColor;          // Deep water color (RGBA)

    float3 gridOrigin;              // World space origin of water grid
    float cellSize;                 // Size of each grid cell in world units

    uint gridWidth;                 // Number of cells in X direction
    uint gridHeight;                // Number of cells in Z direction
    float time;                     // Current time for animation
    float waveSpeed;                // Speed of wave animation

    float waveAmplitude;            // Height of animated waves
    float waveFrequency;            // Frequency of waves
    float fresnelPower;             // Fresnel effect power
    float reflectionStrength;       // Strength of reflections [0-1]

    float refractionStrength;       // Strength of refractions [0-1]
    float foamThreshold;            // Threshold for foam generation
    float foamIntensity;            // Intensity of foam effect
    float specularPower;            // Specular highlight power

    float3 extinctionColor;         // Light extinction in water
    float maxVisibleDepth;          // Maximum depth for visibility

    int waterHeightTextureIndex;    // Bindless texture index for water height
    int waterFlowTextureIndex;      // Bindless texture index for water flow
    int terrainDepthTextureIndex;   // Bindless texture index for terrain depth
    float surfacePadding0;

    // --- Per-pixel shoreline (see waterSurfacePS) ---------------------------------
    // The CDLOD heightfield itself, so the PS can compute the REAL depth at every pixel
    // (surfaceY - terrainY) instead of trusting the per-cell depth of the simulation
    // grid. Without it the water edge is quantised to sim cells — which shows up as
    // visible squares as soon as the terrain is edited under an existing pool.
    uint biomeType;
    int   terrainHeightmapIndex;    // bindless SRV of the CDLOD heightmap (-1 = unavailable)
    float terrainHeightMin;         // world Y of heightmap value 0
    float terrainHeightMax;         // world Y of heightmap value 1

    // Prefixed `water*` on purpose: HLSL cbuffer members live in the GLOBAL namespace, so two
    // CBUFFERs visible in the same translation unit may not share member names (same reason
    // WATER_FREEZE_FIELD_DIM is duplicated above instead of including ShaderInterop_Water.h).
    // Plain `terrainWorldMin`/`terrainWorldSize` collided with CDLODTerrainCB
    // (ShaderInterop_CDLODTerrain.h) and CDLODWetmapCB — oceanCDLOD_VS/PS pull in both this
    // header (via waterSurfaceHF.hlsli) and the CDLOD terrain interop (via ShaderInterop_CDLODOcean.h).
    float2 waterTerrainWorldMin;    // world XZ of heightmap uv (0,0)
    float2 waterTerrainWorldSize;   // world XZ extents covered by the heightmap
    // NOTE: freezing is per-cell now (waterFreezeField buffer at register t2), not a
    // global scalar — see iceSurfaceHF.hlsli / waterSimulationCS.hlsl.

    // --- Reflections (see waterReflectionHF.hlsli) ---------------------------------
    // Same `water*` prefix rule as above: oceanCDLOD_PS sees this CB and CDLODOceanCB at
    // once, so unprefixed names would collide with the ocean's own SSR fields.
    float waterSpecularStrength;    // sun/moon glint scale, split off from reflectionStrength
    float waterSSRMaxDistance;      // world metres the reflection ray may travel
    float waterSSRThickness;        // world metres behind the depth buffer that count as a hit
    int   waterSSRSteps;            // march steps; 0 disables screen-space reflections

    // rgb = waterline tint, a = its depth band in metres. Same meaning as oceanShoreColor —
    // the two water systems share one colour model now, which is why they no longer disagree.
    float4 waterShoreColor;

    // --- Wave anti-tiling / anti-aliasing (see waterWavesHF.hlsli) ---
    float waterWaveWarpAmount;
    float waterWaveWarpFrequency;
    float waterWaveDualRatio;
    float waterWaveDualAmount;

    // --- Planar reflection ---
    float waterPlanarStrength;      // 0 = off
    float waterPlanarDistortion;
    float waterWaveLodScale;
    float waterFreshTint;           // blend toward the green-teal freshwater tint [0..1]

    // --- PERF: per-effect view-distance gates (0 = no gate, legacy behaviour) ---------------
    // Both of these guard a branch that is expensive per pixel and invisible past a few hundred
    // metres, and both are pure cost gates: nothing below the gate changes at all.
    //   SSR  — a 20+ step march with a projection and a depth fetch per step. Past this range
    //          the reflection is a couple of pixels wide, fogged, and the sky/probe/planar
    //          fallback is indistinguishable from it.
    //   FOAM — two FBM evaluations (5 gradient-noise taps) for a shoreline detail that is
    //          sub-pixel at range.
    float waterSSRFadeDistance;     // metres; SSR fades out over the last 30 % of this
    float waterFoamFadeDistance;    // metres; foam fades out over the last 25 % of this
    // --- Planar reflection LOD (same model as the ocean, see ShaderInterop_CDLODOcean.h) ---
    // rtReflection_resolved carries a mip chain; the mip read ramps to waterPlanarMaxLod at
    // waterPlanarFadeDistance and that top mip is then KEPT to the horizon (far cascade always
    // on, 2026-09-12 — the sample is no longer dropped). 0 = always mip 0.
    float waterPlanarFadeDistance;
    float waterPlanarMaxLod;

    // --- Wave detail LOD (WaterWaveDetailLOD, waterWavesHF.hlsli) ---
    float waterWaveFadeFootprint;   // world m/px at which the whole wave chain is skipped (0 = off)
    // Primary octave count — the hardest lever on NEAR water cost (one octave = 6 noise+pow per
    // pixel once the finite-difference normal is counted). Was a static const in the shader.
    int   waterWaveIterations;

    // --- SCENE INTEGRATION (replaces the terrain wetmap) ---
    // The wetmap darkened the ground under the water grid per terrain VERTEX, which never lined
    // up with the per-pixel shoreline. Instead the water grounds itself:
    //   * screen-space AO (camera texture_ao_index) scales ambient + sky/probe reflection, so
    //     water in a gorge or under a bridge is no longer lit as if it were in the open;
    //   * a CONTACT band darkens the last waterContactDepth metres of depth toward the shore
    //     by waterContactStrength, which reads as the contact shadow of the bank.
    float waterContactDepth;        // metres of depth the contact band spans (0 = off)
    float waterContactStrength;     // 0 = no darkening, 1 = black at the waterline

    // --- DRAW THRESHOLD (visual only, the simulation keeps every drop) ---
    // A spreading river leaves a trail of cells holding thousandths of a millimetre of water.
    // They are physically real but read as a rash of flat grey puddles with no shoreline, which
    // is exactly what a sheet-flow river should NOT look like. Anything shallower than
    // waterMinDrawDepth is simply not drawn; the band above it ramps alpha in so the new edge
    // is a shoreline, not a hard cut.
    float waterMinDrawDepth;        // metres; 0 = draw everything (old behaviour)
    float waterDrawFadeBand;        // metres above the threshold that alpha ramps over

    // --- FLOW-DRIVEN RIPPLES (waterFlowWavesHF.hlsli) --------------------------------------
    // The dynamic water used to be shaded with the ocean's Seascape octave chain, a field of
    // world position and time that knows nothing about the simulation: a lake and a river got
    // the same open-sea chop and the direction the water actually runs was invisible. These
    // drive a wave field built from the SIMULATION's per-cell velocity (flow texture .zw), so
    // ripples only exist where water is moving from one cell to the next, and they travel
    // along that movement. A cell in equilibrium (level neighbours ⇒ no net outflow ⇒ velocity
    // decays to ~0) keeps only the still swell, i.e. a level mirror.
    //
    // mode: 0 = LEGACY Seascape chain (the ocean look, kept for A/B), 1 = flow-driven,
    //       2 = DEBUG overlay (R = flow activity, GB = flow direction).
    int   waterFlowWaveMode;
    float waterFlowWaveStrength;    // ripple intensity multiplier; 0 = no ripples at all
    float waterFlowWaveScale;       // ripple features per metre (0.35 ≈ 3 m features)
    // Downstream travel per ping-pong cycle, in RIPPLE FEATURES (dimensionless, hard-capped at
    // 1.5 in the shader). It is NOT a speed and must NOT be made per-pixel: a travel derived
    // from the simulation velocity folds the sampling map, which showed up as ripples building
    // up more and more distortion and then snapping back to flat noise every cycle. Apparent
    // crawl = travelFeatures / rippleScale / WATER_FLOW_CYCLE_SECONDS metres per second.
    float waterFlowTravel;

    // The still/moving split, in SIMULATION velocity units (WaterCell::velocityX/Z, i.e. the
    // net outflow of one step scaled by 10 — see waterSimulationCS STEP 5, not m/s). At or
    // below stillSpeed the surface is fully still; at fullSpeed the ripples are at full
    // strength; in between it is a smoothstep, so a settling pond calms down instead of
    // snapping flat. The SIM PROFILER's "max vel" readout is the number to set these from.
    float waterFlowStillSpeed;
    float waterFlowFullSpeed;
    // Amplitude of the calm large-scale swell that EVERY pixel gets, moving or not, as a
    // fraction of the ripple amplitude. This is what a lake looks like: 0 = a perfect mirror.
    float waterFlowStillAmount;

    // --- BIOME TINT (socrepBiomeTintHF.hlsli) ------------------------------------------------
    // Bindless SRV of the RGBA8 biome-weight map baked by SurfaceTerrain over the terrain XZ
    // bounds (R/G/B/A = equatorial/tropical/temperate/polar, sum 1). -1 = no tint. The map is
    // addressed with the SAME uv as the heightmap (waterTerrainWorldMin/Size), so a lake that
    // straddles a biome boundary changes colour across it, per pixel.
    int   waterBiomeMapIndex;
    // 0 = the palette is ignored (identical to the pre-tint look), 1 = full palette.
    float waterBiomeTintStrength;
    // --- SHORE ALPHA FADE ---------------------------------------------------------------------
    // Width of the FINAL alpha ramp at the waterline, as a multiple of the per-pixel foam band
    // (foamThr in the PS, i.e. foamThreshold raised to the screen-width floor). Applied AFTER
    // every alpha floor (foam, contact band, Fresnel), which is what makes the edge soft: the
    // floors used to sit after the old drawFadeBand ramp and re-opened alpha to ~1 right at the
    // terrain, so the water met the ground as a hard line. <= 0 = legacy drawFadeBand ramp only.
    float waterShoreFadeScale;
    // ^ waterFlowStillAmount / waterBiomeMapIndex / waterBiomeTintStrength / waterShoreFadeScale
    //   complete a 16-byte row, so the float4s below start on a row boundary in BOTH languages
    //   (HLSL would silently pad before a float4, C++ would not — the layouts must never rely
    //   on that). Keep the struct a whole number of rows: the CB is created with sizeof().

    // Per-biome colour multipliers (rgb; a unused), desert variants already resolved on the CPU.
    // Order == BIOME_TYPE: 0 equatorial, 1 tropical, 2 temperate, 3 polar.
    float4 waterBiomeTint0;
    float4 waterBiomeTint1;
    float4 waterBiomeTint2;
    float4 waterBiomeTint3;

    // --- PLANNING SKETCH (socrepSketchHF.hlsli) ----------------------------------------------
    // 1 = the surface is painted as the flat, display-exact WATER category colour (no lighting,
    // no reflection, no fog) so sketchPostprocessCS can classify it by hue and draw the survey
    // symbol (wash + ripple strokes + shoreline). Exposure / tonemap are GraphicsConfig's live
    // values for the exact inverse (socrepDisplayInverseHF.hlsli).
    int   waterSketchMode;
    float waterSketchExposure;
    uint  waterSketchTonemap;
    float waterSketchPad;

    // --- NEAR-FIELD REFRACTION (waterNearRefractionHF.hlsli) ----------------------------------
    // Bindless SRV of RenderPath3D::rtWaterRefraction (full-res opaque scene copy taken right
    // before this pass). -1 = off this frame (camera far from water / disabled in water.json).
    int   waterNearRefrIndex;
    float waterNearRefrDistance;   // m: full effect below 0.5x, gone at 1x
    float waterNearRefrStrength;   // multiplier on the physical bottom shift
    float waterNearRefrPad;
};
// Push constants for water surface rendering
// struct WaterSurfacePushConstants
// {
//     float4 waterColor;              // Base water color (RGBA)
//     float4 deepWaterColor;          // Deep water color (RGBA)
//
//     float3 gridOrigin;              // World space origin of water grid
//     float cellSize;                 // Size of each grid cell in world units
//
//     uint gridWidth;                 // Number of cells in X direction
//     uint gridHeight;                // Number of cells in Z direction
//     float time;                     // Current time for animation
//     float waveSpeed;                // Speed of wave animation
//
//     float waveAmplitude;            // Height of animated waves
//     float waveFrequency;            // Frequency of waves
//     float fresnelPower;             // Fresnel effect power
//     float reflectionStrength;       // Strength of reflections [0-1]
//
//     float refractionStrength;       // Strength of refractions [0-1]
//     float foamThreshold;            // Threshold for foam generation
//     float foamIntensity;            // Intensity of foam effect
//     float specularPower;            // Specular highlight power
//
//     float3 extinctionColor;         // Light extinction in water
//     float maxVisibleDepth;          // Maximum depth for visibility
//
//     int waterHeightTextureIndex;    // Bindless texture index for water height
//     int waterFlowTextureIndex;      // Bindless texture index for water flow
//     int terrainDepthTextureIndex;   // Bindless texture index for terrain depth
//     float padding0;
// };
#ifdef __cplusplus

using WaterSurfacePushConstants = WaterSurfaceParams;
#endif
// Vertex output structure for water surface
struct WaterVertexOutput
{
    float4 position;        // Clip space position (SV_POSITION)
    float3 worldPos;        // World space position
    float2 uv;              // UV coordinates for texture sampling
    float2 flowUV;          // UV for flow map sampling
    float waterDepth;       // Water depth at this vertex
    float3 normal;          // Surface normal
};

// Constants for water rendering
#define WATER_GRID_VERTEX_COUNT(w, h) ((w) * (h))
#define WATER_GRID_INDEX_COUNT(w, h) (((w) - 1) * ((h) - 1) * 6)

// Water effect flags
#define WATER_FLAG_ENABLE_REFLECTIONS   (1 << 0)
#define WATER_FLAG_ENABLE_REFRACTIONS   (1 << 1)
#define WATER_FLAG_ENABLE_FOAM          (1 << 2)
#define WATER_FLAG_ENABLE_CAUSTICS      (1 << 3)
#define WATER_FLAG_ENABLE_WAVES         (1 << 4)
#define WATER_FLAG_DEBUG_NORMALS        (1 << 5)
#define WATER_FLAG_DEBUG_DEPTH          (1 << 6)

#endif // SHADERINTEROP_WATER_RENDERING_H
