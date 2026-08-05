#ifndef WI_SHADERINTEROP_CDLOD_TERRAIN_H
#define WI_SHADERINTEROP_CDLOD_TERRAIN_H
#include "ShaderInterop.h"

#define CDLOD_LOD_COUNT      8
#define CDLOD_GRID_DIM       32
#define CDLOD_TOTAL_VERTS   ((CDLOD_GRID_DIM + 1) * (CDLOD_GRID_DIM + 1))

struct CDLODNodeData
{
    float2 worldOffset;
    float  nodeSize;
    float  morphStart;
    float  morphEnd;
    uint   lodLevel;
    float2 _pad;
};

CBUFFER(CDLODTerrainCB, CBSLOT_CDLOD_TERRAIN)
{
    float4 lodRanges0;
    float4 lodRanges1;

    float2 terrainWorldMin;
    float  terrainWorldSizeX;
    float  terrainWorldSizeZ;

    float  heightMin;
    float  heightMax;
    float2 feedbackMapSize;
    float  xzScale;
    float  vtMaterialTilingScale;
    int    heightmapIndex;
    int    nodeCount;

    float2 vtVirtualTileCount;
    float2 vtVirtualImageDim;
    uint   vtMaxNonPackedLod;
    int    vtResidencyDescriptor;
    int    wetmapTexIndex;
    int    antiTilingMode;             // anti-tiling technique cycle (TERRAIN DEBUG): 0=off, 1=macro color variation (A), 2=decal layers (B), 3=detail dual-freq blend (C), 4=A+B+C

    // --- Detail layer: direct DDS sampling in PS for close-up sharpness ---
    // Bypasses VT bake resolution limit (vtVirtualImageDim / vtMaterialTilingScale)
    int    vtDetailBlendmapDesc;       // bindless SRV of blendmap Texture2DArray
    int    vtDetailMaterialBufDesc;    // bindless SRV of persistent material-index ByteAddressBuffer
    uint   vtDetailBlendmapLayerCount; // blendmap array_size (for safe layer access)
    uint   vtDetailMaterialBufOffset;  // byte offset into material buffer (always 0 for base terrain)
    float  vtDetailBlendStart;         // VT LOD below which detail is fully visible (e.g. 1.5)
    float  vtDetailBlendEnd;           // VT LOD above which detail fully fades (e.g. 3.5)
    int    terrainDiagMode;            // 0=off; 1=albedo_raw; 2=albedo_src; 3=normals; 4=ao; 5=roughness; 6=metalness; 7=vt_lod; 8-14=lighting modes
    float  vtLodBias;                  // virtual-texture sampling/feedback LOD bias (mips coarser; 0=off). Runtime slider.

    // --- Parallax Occlusion Mapping (detail layer) ---
    float  terrainParallaxScale;       // POM depth scale in material-UV-tile units (0 = disabled). Runtime slider.
    uint   terrainParallaxLayers;      // POM raymarch step count (e.g. 24); clamped in shader.

    // Cast-shadow lift: fraction of the BLOCKED directional sun added back into the sun's
    // cast shadow on the ground (0 = true-black cast shadow, 1 = cast shadow fully relit).
    // Compensates the missing VXGI/bounce fill on non-voxelized terrain so ground cast
    // shadows stay PALER than a building's self-shadowed wall. Runtime slider.
    float  terrainCastShadowLift;
    // PS feature-disable mask. Two producers, OR-ed together (a set bit only ever REMOVES work):
    //  1) persistent TERRAIN DEBUG toggles (SurfaceTerrain::PersistentFeatureFlags), and
    //  2) the terrain-PS cost breakdown sweep (SurfaceTerrain::ProfileSweepTick), which prices
    //     features that have no other runtime switch.
    // 0 = everything on.
    //   bit 0 (1) = force the plain single-resolve VT sample (skip SampleVT_Stochastic3)
    //   bit 1 (2) = skip geometric specular anti-aliasing (GSAA normal-variance filtering)
    //   bit 2 (4) = skip TiledLighting entirely (prices direct lighting + shadow cascades)
    //   bit 3 (8) = skip the VT atlas resolve/sample, use flat constants (prices the atlas read).
    //               VT feedback is deliberately still written, so residency does not decay
    //               mid-sweep and poison the following steps.
    //   bit 4 (16) = skip the detail layer's dual-frequency mix (anti-tiling C). That mix is
    //               near-field ONLY (the VT bake has no equivalent), so it makes the same ground
    //               read as a ~1/kDetailFreq2 = 2.4x LARGER tile up close than in the far field.
    //               Set = detail and VT share one mapping/scale at every distance.
    uint   terrainProfileFlags;

    // --- Triplanar material projection (VT bake) ---
    // Removes texture stretching on steep slopes: each material is projected along the 3 world
    // axes (X/Y/Z) and blended by the geometric normal, instead of a single top-down projection.
    // Baked into the VT tile, so a change schedules a full VT re-bake (not live like POM).
    int    vtTriplanarEnabled;         // 0 = planar top-down (legacy), 1 = triplanar world-axis
    float  vtTriplanarSharpness;       // axis-blend exponent (higher = tighter transition, ~6)

    // --- Wetmap specular submersion gate (terrainCDLOD_PS) ---
    // Wet sheen (low-roughness sun glint + the water reflection layer) is an air/water
    // SURFACE effect: once the ground lies below the ocean surface it must fade out, or
    // the seabed "sparkles" with direct sun as if the ocean weren't there. The wet
    // DIFFUSE darkening is kept; only the specular terms are gated by depth below this level.
    float  oceanWaterLevel;            // world Y of the ocean surface (-100000 when no ocean → never submerged)
    float  oceanSubmergeFade;          // metres of depth over which the wet sheen fades to 0

    // Debug hard override of the VT sampling/feedback LOD everywhere on the terrain — bypasses
    // both the derivative-driven auto LOD and vtLodBias. -1 = auto/off (default). Runtime slider
    // ("VT FORCED LOD", TERRAIN DEBUG) — lets you directly dial which physical VT tile mip is
    // requested/resident/sampled, to inspect atlas texel density independent of camera distance.
    float  vtForcedLod;

    // Precomputed macro-tint LUT (anti-tiling A). The two low-frequency FBM fields the macro
    // tint is built from (~600 m brightness, ~1400 m hue) used to be evaluated per pixel — 2 FBM
    // x 3 octaves = ~24 hashes, measured at ~0.43 ms of the terrain pass. They are functions of
    // world XZ only, so they are baked once into an R16G16 texture over the whole terrain
    // (R = brightness noise, G = hue noise) and sampled with one bilinear tap instead.
    // -1 = LUT unavailable → the shader falls back to evaluating the FBM inline (identical look).
    int    macroTintLUTIndex;

    // Detail-layer WORLD-DISTANCE leash (metres from the camera), combined with the
    // vtDetailBlendStart/End mip band by taking the MINIMUM of the two fades. The mip band alone
    // bounds detail by texel density, which still lets the layer cover most of the screen when the
    // camera looks along the ground; this is an absolute "only within N metres" cutoff.
    // vtDetailDistEnd <= 0 = disabled (mip band alone, legacy behaviour).
    float  vtDetailDistStart;          // detail fully visible closer than this (m)
    float  vtDetailDistEnd;            // detail fully faded to the VT past this (m); <=0 = off

    // --- COARSE VT STEP (world-distance) ------------------------------------------------------
    // Collapses the VT mip chain into TWO discrete levels instead of the continuous
    // derivative-driven ramp. The raw `lod` gains a full mip every time screen texel density
    // doubles, which on a city-scale camera is a coarser tile every few dozen metres of pull-back;
    // each of those steps re-blurs the VT normal/AO and visibly flattens the relief ("the hills
    // change height as you zoom"). With this on there is exactly ONE transition:
    //   camDist <= vtCoarseDistStart : untouched auto LOD (near field, same as before)
    //   camDist >= vtCoarseDistEnd   : one pinned coarse mip (vtCoarseLod) for the whole far field
    //   in between                   : a narrow crossfade, carried by the fractional part of the
    //                                  LOD (ResolveVT already lerps mip N <-> N+1 by frac), so the
    //                                  switch reads as a single event and leaves no seam.
    // The far field takes max(autoLod, vtCoarseLod): pinning a mip FINER than minification demands
    // would alias (the atlas is sampled with SampleLevel, it has no mip chain of its own), so the
    // pin only ever coarsens. vtCoarseDistEnd <= 0 = feature off (legacy continuous behaviour).
    float  vtCoarseDistStart;          // metres: auto LOD unchanged closer than this
    float  vtCoarseDistEnd;            // metres: coarse mip fully in past this; <=0 = off
    float  vtCoarseLod;                // the single coarse VT mip pinned in the far field

    // --- Anti-tiling C (dual-frequency) in the VT BAKE ---------------------------------------
    // The dual-frequency mix used to exist only in the PS detail layer, so it vanished the moment
    // the detail layer faded (or was switched off) and the far field showed the raw repeat again.
    // With this on, terrainVirtualTextureUpdateCS bakes the same mix into the tile: each material's
    // basecolor is sampled a 2nd time at kTerrainDualFreqRatio and lerped by TerrainDualFreqMix()
    // — the identical ratio + mask the PS uses, so near and far dissolve the repeat the same way.
    // BAKED, so a change schedules a full VT re-bake (like vtTriplanarEnabled, NOT live like POM).
    // Kept as its own field rather than reusing terrainProfileFlags bit 4: the profile sweep
    // rewrites those flags mid-run and would poison whatever tiles happen to bake during a step.
    int    vtDualFreqEnabled;          // 0 = single frequency (legacy bake)
};

#endif // WI_SHADERINTEROP_CDLOD_TERRAIN_H
