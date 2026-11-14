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
    // .x = ocean VRS rate tag (SurfaceTerrain ocean draw list; unused by the terrain).
    // .y = 1 -> FALLBACK QUADRANT: a quarter of a level-L parent drawn at the parent's resolution
    //      with the parent's morph range (two-stage morph, see cdlodMorphHF.hlsli). 0 = normal node.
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

    // --- MACRO SKY OCCLUSION (baked terrain-scale AO) -----------------------------------------
    // Fraction of the sky hemisphere visible from each point of the heightfield, baked on the CPU
    // by a horizon sweep over the relief (SurfaceTerrain::BakeSkyOcclusionRegion) into an R8 map
    // laid out over terrainUV. This is the ONLY occlusion term on the terrain with a radius of
    // hundreds of metres: the screen-space passes (SSAO/HBAO/MSAO) march a few metres of depth and
    // RTAO never shades terrain pixels at all, while surfaceSamp.r is the centimetre-scale AO baked
    // into the material texture. Without it a valley floor receives exactly as much skylight as the
    // ridge above it and the relief reads flat.
    // -1 = no map baked → the shader leaves ambient untouched (identical to the old look).
    int    terrainSkyOccIndex;
    // Weight of the occlusion on the SKY AMBIENT term (GetAmbient). Physically this is where sky
    // occlusion belongs — it scales how much of the sky dome actually reaches the point.
    float  terrainSkyOccAmbient;
    // Weight folded into surface.occlusion instead. That term also scales GI / indirect specular
    // (which the sky-ambient floor cannot reach once VXGI/RC replaces indirect.diffuse) AND half of
    // the DIRECT diffuse (APPLYLIGHTING_AO_DIRECT_AFFECT), so it must stay well below the ambient
    // weight or sunlit valleys go muddy.
    float  terrainSkyOccDirect;
    // Contrast exponent on the baked value (1 = linear). The raw horizon integral is a gentle
    // signal — most open ground sits at 0.9..1.0 — so a >1 power is what makes the shape read.
    float  terrainSkyOccPower;

    // --- TEXEL-DENSITY CHECKER --------------------------------------------------------------
    // Cell size, in VIRTUAL-TEXTURE texels (mip 0), of a black/white checker drawn in place of
    // the terrain albedo. 0 = off. Scene meshes are covered by the CPU-side equivalent
    // (socrep::debug::TexelDebug swaps every BASECOLORMAP for a generated checker with the same
    // cell size in texels), so one cell always stands for the same amount of texture and the
    // on-screen cell size becomes a direct readout of texel density.
    // Drawn with an analytic box filter (checkersGradBox), which dissolves the pattern into flat
    // grey exactly where the texel footprint falls below a pixel — the same thing a real mip
    // chain does to the mesh-side checker, so the two remain comparable at any distance.
    float  terrainCheckerTexels;

    // --- CHEAP DETAIL --------------------------------------------------------------------------
    // The detail layer is the ONLY terrain path that can beat the virtual texture's hard
    // resolution ceiling, but the full version pays for that density several times over:
    // per contributing material it issues up to 9 SampleGrad (3 triplanar axes x colour, x2 for
    // the dual-frequency mix, +3 for the normal), and a typical pixel has 4-6 contributors, so
    // ~45 SampleGrad land on every covered pixel. The DENSITY costs one of those samples; the
    // rest buy slope-projection, repeat-dissolving and detail normals.
    // Cheap mode keeps the density and drops the extras:
    //   * planar projection only (no triplanar)        3x -> 1x per material
    //   * no dual-frequency second tap                 2x -> 1x
    //   * no detail normal map (the VT normal stays)   -3 samples per material
    //   * no detail POM
    //   * weight cutoff raised to 8% (typically 2 contributors instead of 5)
    // Net: ~45 SampleGrad -> ~2-3, for the same texels/m. Costs: slight texel stretching on steep
    // near slopes, a more visible material repeat up close, and no sub-material normal relief.
    // 0 = full quality path (legacy). PS-side, live — no VT re-bake.
    int    vtDetailCheap;

    // Nominal terrain material DDS side, in texels. Was a hard-coded kDetailTexDim = 512 in
    // terrainCDLOD_PS.hlsl; it is now published because the terrain has its own texture-quality
    // folder ("Maximum" loads 1024 — see terrainResString / TerrainMaterialTexDim in debug.h).
    // It sets the SHAPE of the detail fade (detailLod is measured in material-DDS mips), so a
    // stale 512 here would put the crossfade one whole mip off on a 1024 pack.
    float  vtDetailTexDim;

    // --- OCEAN OCCLUSION — seabed shading under the sea (PER PIXEL since 2026-10-06) ----------
    // Multiplies the whole lit colour (ambient AND direct: the water column attenuates sunlight
    // too) by a per-channel Beer-Lambert curve of the pixel's own depth below terrainOceanLevelY:
    //   att.c = floor + (1 - floor) * exp(-depth * terrainOceanOccInvDepth * absorb.c)
    // 0 = off, 1 = in full. Was a baked G channel of the 16 m/texel sky-occlusion map, which
    // box-averaged the shallow shelf away (see SurfaceTerrain::OceanOcclusionParams). The CPU
    // writes 0 when the map has no ocean. Not applied to the DYNAMIC water's beds.
    float  terrainOceanOccStrength;

    // DEBUG WIREFRAME (SurfaceTerrain::SetTerrainWireframe, 2026-09-19). The terrain writes no
    // depth in its main pass (the Z-prepass does), so a wireframe-only draw would leave the
    // pixels between the lines holding whatever the render target had before. The main pass is
    // therefore drawn TWICE: once solid with this = 1 (dim per-LOD fill, the "paper"), once with
    // the WIREFRAME PSO and a second CB where this = 2 (bright per-LOD lines). 0 = normal shading.
    // Palette = the DIAG 20 one (LOD0 red .. LOD7 white), see LodLevelColor in terrainCDLOD_PS.
    int    terrainWireframe;

    // --- OVERLAYS BAKED INTO THE VT (socrep perf 2026-09-24) ----------------------------------
    // 1 = terrainVirtualTextureUpdateCS bakes the macro tint (anti-tiling A), the decal layers
    // (anti-tiling B, TerrainDecalCB) and the ore overlay (OreSystemCB) into the tiles, and
    // terrainCDLOD_PS applies them ONLY to the near-field detail layer (which bypasses the VT).
    // Every overlay op is affine in the colour it modifies, so lerp(VT_baked, overlay(detail), f)
    // equals the old overlay(lerp(VT, detail, f)). What the bake cannot carry: per-layer camera
    // distance fades (distFadeEnd) and the ore parallax — both view-dependent — so those survive
    // only in the near field. 0 = legacy per-pixel overlays everywhere.
    int    vtOverlaysBaked;

    // --- SEABED SHADING parameters (see terrainOceanOccStrength). Scalars only: appended to the
    // end of the buffer, they can never be padded differently by HLSL and C++.
    float  terrainOceanLevelY;       // world Y of the sea surface
    float  terrainOceanOccInvDepth;  // 1 / e-folding depth of the reference channel, 1/m
    float  terrainOceanOccFloor;     // attenuation the deepest floor converges to
    float  terrainOceanAbsorbR;      // per-channel absorption multipliers (red is absorbed first)
    float  terrainOceanAbsorbG;
    float  terrainOceanAbsorbB;

    // --- GROUND ZONES (socrep 2026-11-03, terrainGroundZones.hlsli) ---------------------------
    // Mid-scale structure of open ground, read by BOTH the VT bake and the near detail layer:
    // sharp-edged dry-grass zones (tint of the grass slot), worn bare patches (grass -> soil slot)
    // and litter under tree canopies (grass -> floor slot, from the canopy coverage map).
    // Sizes/edges in metres. Values come from resources/data/nature/ground_zones.json.
    // Scalars first, then float4s — SurfaceTerrain.cpp static_asserts their 16-byte alignment.
    int    groundZonesEnabled;
    float  groundZoneOffsetX;        // per-map random offset of the zone noise (world metres)
    float  groundZoneOffsetZ;
    float  groundWarp;               // domain-warp amplitude, in zone-scale units
    float  groundDryScale;
    float  groundDryCoverage;        // 0..1 share of open ground inside a dry zone
    float  groundDryEdge;
    float  groundDryStrength;
    float  groundBareScale;
    float  groundBareCoverage;
    float  groundBareEdge;
    float  groundBareStrength;
    int    groundCanopyDesc;         // bindless R8 canopy coverage over terrain UV, -1 = none
    float  groundCanopyStrength;
    float  groundOpenVariantScale;   // share of the noise-driven base_var kept on open ground
    int    groundForestDesc;         // bindless R8 forest-zone mask over terrain UV (blurred crown density), -1 = none
    float4 groundDryTint[4];         // per biome (equatorial, tropical, temperate, polar), linear rgb
    float4 groundFloorSlot;          // per biome surface slot used for the canopy floor (0..7)
    float4 groundBareSlot;           // per biome surface slot used for bare patches (0 = none)
    float4 groundFloorDarken;        // per biome albedo multiplier of the floor slot under canopy
    // Relief bias of the dry zones (GZ_ReliefDryBias): coverage += convexGain*convex/R + sunGain*facing.
    float  groundReliefRadius;       // m, 0 = no relief bias
    float  groundConvexGain;
    float  groundSunGain;
    float  groundSunnyDirX;          // world XZ unit vector toward the noon sun
    float  groundSunnyDirZ;
    // FOREST FLOOR (2026-11-04): share of the grass inside a forest zone drawn with the special
    // DIRT (podzol) material, broken up by a world-space FBM (scale m, amount 0..1).
    float  groundForestStrength;
    float  groundForestNoiseScale;
    float  groundForestNoiseAmount;
    // Real zone materials (material buffer slots 35..37: dry grass, trampled earth, litter).
    // Per biome share of each zone drawn with that texture (0 = legacy slot-reuse / tint path;
    // the CPU writes 0 when the texture did not load or the biome is a desert).
    float4 groundDryMat;
    float4 groundBareMat;
    float4 groundFloorMat;
    float4 groundZoneMatUVScale;     // xyz = UV multiplier vs the shared ground repeat (1 = same repeat), w = forest-floor dirt
};

#endif // WI_SHADERINTEROP_CDLOD_TERRAIN_H
