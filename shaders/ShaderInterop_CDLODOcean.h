#ifndef WI_SHADERINTEROP_CDLOD_OCEAN_H
#define WI_SHADERINTEROP_CDLOD_OCEAN_H
#include "ShaderInterop.h"
#include "ShaderInterop_CDLODTerrain.h" // CDLODNodeData, CDLOD_GRID_DIM, CDLOD_LOD_COUNT

// Dedicated CB slot for ocean CDLOD — reuses slot 8 (was CBSLOT_RENDERER_OCEAN_SURFACE)
CBUFFER(CDLODOceanCB, CBSLOT_RENDERER_OCEAN_SURFACE)
{
    // --- CDLOD selection ---
    float4 oceanLodRanges0;         // LOD ranges 0-3
    float4 oceanLodRanges1;         // LOD ranges 4-7

    float2 oceanWorldMin;           // XZ min corner of ocean coverage
    float  oceanWorldSizeX;
    float  oceanWorldSizeZ;

    float  oceanLevelY;             // Y position of ocean surface (e.g. 0.0)
    int    oceanNodeCount;          // number of selected CDLOD nodes
    int    oceanWaveTexIndex;       // bindless SRV: wave height+normal texture
    int    oceanTerrainHeightmapIndex; // bindless SRV: terrain heightmap for depth

    // --- Terrain depth params (for water depth calculation) ---
    float  terrainOriginX;
    float  terrainOriginZ;
    float  terrainInvSizeX;
    float  terrainInvSizeZ;
    float  terrainYMin;
    float  terrainYRange;
    // MID wave tier (WaterWaveTiers, waterWavesHF.hlsli): octave count of the coarse chain that
    // runs between oceanWaveFadeFootprint and oceanWaveMidFootprint. Takes a former pad slot.
    int    oceanWaveMidIterations;
    // NEAR-FIELD ANTI-TILING (socrep 2026-10-04, former _terrainPad1): how much of the DISTORTING
    // anti-tiling (domain warp + dual chain) the near wave tier keeps. 0 = none — the detailed
    // close-up waves keep their real shape; the warp ramps in only as the near tier fades out.
    // 1 = legacy (warp + dual chain everywhere).
    float  oceanNearAntiTiling;

    // --- Visual params ---
    float4 oceanWaterColor;
    float4 oceanDeepWaterColor;
    float3 oceanExtinctionColor;
    float  oceanMaxVisibleDepth;

    float  oceanTime;
    float  oceanWaveAmplitude;      // global multiplier on ALL geometry displacement (wind.geometryScale)
    float  oceanFresnelPower;
    float  oceanReflectionStrength;

    float  oceanRefractionStrength;
    float  oceanFoamThreshold;
    float  oceanFoamIntensity;
    float  oceanSpecularPower;

    int    oceanFlowTexIndex;
    float  oceanWaveSpeed;          // clock rate of the wind-INDEPENDENT base sway only
    float  oceanWaveFrequency;
    // Footprint (world m/px) at which the MID wave tier gives way to the flat MIRROR tier
    // (fully flat at 2x). <= 0 = no mid tier: mirror right after oceanWaveFadeFootprint.
    float  oceanWaveMidFootprint;

    // --- Freeze (ice). Temperature field (°C) bound at t1; same one the dynamic water uses ---
    float  oceanFreezeOriginX;     // temperature-field world origin (XZ)
    float  oceanFreezeOriginZ;
    float  oceanFreezeSizeX;       // temperature-field world size (XZ)
    float  oceanFreezeSizeZ;

    int    oceanTempFieldValid;    // 1 if a temperature field is bound at t1
    int    oceanFreezeFieldDim;    // temperature-field resolution (square)
    float  oceanFreezePoint;       // °C at/below which the sea is fully frozen (e.g. -20)
    float  oceanFreezeBand;        // °C transition band

    // --- Shore band + reflections (see oceanCDLOD_PS / waterReflectionHF.hlsli) ---
    float4 oceanShoreColor;        // rgb = waterline tint, a = shore band DEPTH in metres

    float  oceanSpecularStrength;  // sun/moon glint scale. Split off from oceanReflectionStrength
                                   // so the Fresnel blend can go to a physical 1.0 without also
                                   // making the sun glitter 40 % brighter.
    float  oceanSSRMaxDistance;    // world metres the screen-space reflection ray may travel
    float  oceanSSRThickness;      // world metres behind the depth buffer that count as a hit
    int    oceanSSRSteps;          // march steps; 0 disables screen-space reflections

    // --- Wave anti-tiling / anti-aliasing (see waterWavesHF.hlsli) ---
    float  oceanWaveWarpAmount;    // world metres of low-frequency domain warp (0 = off)
    float  oceanWaveWarpFrequency; // 1/metres of that warp field
    float  oceanWaveDualRatio;     // second (non-harmonic) wave scale; 1.0 = off
    float  oceanWaveDualAmount;    // blend weight toward the second scale [0..1]

    // --- Planar reflection (rtReflection, rendered from the mirrored camera) ---
    float  oceanPlanarStrength;    // 0 = off, 1 = fully replace the SSR/sky reflection
    float  oceanPlanarDistortion;  // world-normal driven UV distortion, in reflection-UV units
    float  oceanWaveLodScale;      // per-octave LOD cutoff multiplier; >1 softer, <1 crisper
    float  oceanSSRFadeDistance;   // PERF: metres past which the SSR march is skipped (0 = no gate)

    float  oceanFoamFadeDistance;  // PERF: metres past which shore foam is skipped (0 = no gate)

    // --- Planar reflection LOD (see waterReflectionHF.hlsli / GameState::UpdateWaterPlanar...) ---
    // The planar mirror has a fixed screen resolution, so its detail per water pixel COLLAPSES
    // with distance: far water reads a reflection it cannot resolve (shimmer that crawls with the
    // camera) while still paying for the sample. These two ramp the mip level up with view
    // distance. FAR CASCADE ALWAYS ON (socrep 2026-09-12): the sample is no longer dropped past
    // the fade distance — the top mip is kept at full weight to the horizon, so this is a BLUR
    // distance, not a fade.
    float  oceanPlanarFadeDistance; // metres at which the mip read reaches oceanPlanarMaxLod (0 = always mip 0)
    float  oceanPlanarMaxLod;       // mip level reached at fadeDistance and held beyond it
    // --- Wave detail LOD (see WaterWaveDetailLOD in waterWavesHF.hlsli) ---
    float  oceanWaveFadeFootprint;  // world m/px at which the whole wave chain is skipped (0 = off)

    // Primary octave count of the wave chain. The single hardest lever on the cost of NEAR water:
    // every octave is 2 WaterWaveOctave calls and the finite-difference normal evaluates the whole
    // chain THREE times, so one octave is 6 noise+pow evaluations per pixel. Was a static const in
    // the shader; live now so the debug panel can trade wave detail for frame time.
    int    oceanWaveIterations;
    // --- BIOME TINT (socrepBiomeTintHF.hlsli) — same model as WaterSurfaceParams ------------
    // Bindless SRV of SurfaceTerrain's RGBA8 biome-weight map (terrain uv, i.e. the same
    // terrainOriginX/Z + terrainInvSizeX/Z mapping the shore depth already uses). -1 = off.
    int    oceanBiomeMapIndex;
    float  oceanBiomeTintStrength;  // 0 = palette ignored, 1 = full palette
    // --- SHORE ALPHA FADE: final alpha ramp width as a multiple of the per-pixel foam band,
    // applied AFTER the foam alpha floor (which used to re-open the waterline to opaque).
    // <= 0 = legacy fixed SHORE_FADE_WIDTH ramp only.
    float  oceanShoreFadeScale;

    // Per-biome colour multipliers (rgb), desert variants resolved on the CPU.
    // Order == BIOME_TYPE: 0 equatorial, 1 tropical, 2 temperate, 3 polar.
    float4 oceanBiomeTint0;
    float4 oceanBiomeTint1;
    float4 oceanBiomeTint2;
    float4 oceanBiomeTint3;

    // --- PLANNING SKETCH — same contract as WaterSurfaceParams::waterSketch* ---------------
    int    oceanSketchMode;
    float  oceanSketchExposure;
    uint   oceanSketchTonemap;
    // FAR SHORE SOFTENING (socrep 2026-10-04, former oceanSketchPad — not a sketch field): the
    // final waterline alpha ramp widens to this many SCREEN PIXELS once the wave detail is no
    // longer resolved (footprint-driven), so a coast seen from afar is a soft shelf gradient
    // instead of a 2-3 px cut line. 0 = off (legacy fixed ~2.5 px band).
    float  oceanShoreFarSoftPx;

    // --- SHORE-AWARE GEOMETRY LOD (socrep 2026-09-19, SurfaceTerrain::RebuildOceanShoreField) --
    // The sea plane only has geometric CONTRAST where it meets land: the shore wave train, the
    // shallow-water displacement fade and the waterline itself. Everywhere else it is a flat
    // sheet displaced by a 512^2 texture. So the CDLOD selection metric is no longer the camera
    // distance alone but max(cameraDist, shoreDist * oceanShoreLodScale): a vertex far from any
    // coast is treated as if it were far from the camera and collapses to a coarse level, while
    // the coast keeps the terrain's own tessellation. The CPU (CDLODQuadTree refinement field)
    // and this VS morph MUST evaluate the same metric or the CDLOD crack-free guarantee breaks —
    // both read the same R16_UNORM distance map in the terrain uv frame (terrainOriginX/Z,
    // terrainInvSizeX/Z), metres = texel * oceanShoreDistNormM.
    int    oceanShoreDistTexIndex;  // bindless SRV of the shore distance map; -1 = off
    float  oceanShoreLodScale;      // camera-metres per shore-metre (k); <= 0 = off
    float  oceanShoreDistNormM;     // metres represented by a UNORM value of 1.0
    // DEBUG WIREFRAME: != 0 -> oceanCDLOD_PS returns a flat colour keyed by the node's LOD level
    // before any shading (the C++ side pairs it with a WIREFRAME-fill PSO), so the CDLOD node
    // grid itself is what is on screen. Palette: LOD0 red, 1 orange, 2 yellow, 3 green, 4 cyan,
    // 5 blue, 6 violet, 7 white.
    int    oceanWireframe;

    // --- WIND-DRIVEN WAVES (socrep 2026-10-05, SurfaceTerrain::UpdateOceanTime) -------------------
    // Every PHASE below is integrated on the CPU (double, game time) from a smoothed wind and only
    // published here. Never write time * f(wind) in a shader: the moment the wind changed, the
    // phase of every wave on the sea would jump (a whole-sea "teleport" of the pattern).
    float2 oceanWindDir;            // unit XZ, downwind (smoothed)
    float  oceanWind01;             // smoothed wind strength after the response curve [0,1]
    float  oceanNormalTime;         // phase of the Seascape normal chain (was 1 + oceanTime*SEA_SPEED)

    float2 oceanWindDrift;          // downwind travel of normal octave 0, world metres (finer octaves
                                    // travel slower: deep-water dispersion, see waterWavesHF note 7)
    float  oceanNormalHeight;       // Seascape amplitude of octave 0, m (was the const SEA_HEIGHT 0.6)
    float  oceanNormalChoppy;       // Seascape crest sharpness (was the const SEA_CHOPPY 4.0)

    float  oceanGeomTime;           // phase clock of the wind swell + shore trains (oceanCDLOD_WaveCS)
    float  oceanSwellAmplitude;     // wind swell amplitude, m (0 in a calm)
    float  oceanBaseSwayAmplitude;  // wind-INDEPENDENT base breathing of the sea, m
    float  oceanShoreWaveAmplitude; // shore wave-train amplitude, m

    // --- SHORELINE (socrep 2026-10-05) ---------------------------------------------------------
    // Full-resolution terrain heightmap (SurfaceTerrain::m_cdlodHeightmapTex, the texture the
    // terrain VS itself displaces with; same uv frame and the same terrainYMin/terrainYRange
    // encode as the 512^2 mirror above). The mirror is 32 m/texel on a 16 km map (128 m on a
    // 65 km one) and was the ONLY shoreline the PS knew — the "gap between water and rock".
    // The PS refines with this near coasts, the VS fades the displacement with it. -1 = off.
    int    oceanTerrainFullHeightmapIndex;
    float  oceanSwellSpread;        // cos^n directional spreading exponent of the swell trains
    float  oceanDisplaceShoreBand;  // m: |total displacement| ceiling; the VS shore fade uses it
    float  _oceanWindPad;

    // --- NEAR-FIELD REFRACTION (waterNearRefractionHF.hlsli) ----------------------------------
    // Bindless SRV of RenderPath3D::rtWaterRefraction (full-res opaque scene copy taken right
    // before the ocean pass). -1 = off this frame.
    int    oceanNearRefrIndex;
    float  oceanNearRefrDistance;   // m: full effect below 0.5x, gone at 1x
    float  oceanNearRefrStrength;   // multiplier on the physical bottom shift
    float  _oceanNearRefrPad;
};

#ifdef __cplusplus
struct CDLODOceanCB_Data
{
    XMFLOAT4 oceanLodRanges0;
    XMFLOAT4 oceanLodRanges1;

    XMFLOAT2 oceanWorldMin;
    float     oceanWorldSizeX;
    float     oceanWorldSizeZ;

    float     oceanLevelY;
    int32_t   oceanNodeCount;
    int32_t   oceanWaveTexIndex;
    int32_t   oceanTerrainHeightmapIndex;

    float     terrainOriginX;
    float     terrainOriginZ;
    float     terrainInvSizeX;
    float     terrainInvSizeZ;
    float     terrainYMin;
    float     terrainYRange;
    int32_t   oceanWaveMidIterations;
    float     oceanNearAntiTiling;

    XMFLOAT4 oceanWaterColor;
    XMFLOAT4 oceanDeepWaterColor;
    XMFLOAT3 oceanExtinctionColor;
    float     oceanMaxVisibleDepth;

    float     oceanTime;
    float     oceanWaveAmplitude;
    float     oceanFresnelPower;
    float     oceanReflectionStrength;

    float     oceanRefractionStrength;
    float     oceanFoamThreshold;
    float     oceanFoamIntensity;
    float     oceanSpecularPower;

    int32_t   oceanFlowTexIndex;
    float     oceanWaveSpeed;
    float     oceanWaveFrequency;
    float     oceanWaveMidFootprint;

    float     oceanFreezeOriginX;
    float     oceanFreezeOriginZ;
    float     oceanFreezeSizeX;
    float     oceanFreezeSizeZ;

    int32_t   oceanTempFieldValid;
    int32_t   oceanFreezeFieldDim;
    float     oceanFreezePoint;
    float     oceanFreezeBand;

    XMFLOAT4 oceanShoreColor;

    float     oceanSpecularStrength;
    float     oceanSSRMaxDistance;
    float     oceanSSRThickness;
    int32_t   oceanSSRSteps;

    float     oceanWaveWarpAmount;
    float     oceanWaveWarpFrequency;
    float     oceanWaveDualRatio;
    float     oceanWaveDualAmount;

    float     oceanPlanarStrength;
    float     oceanPlanarDistortion;
    float     oceanWaveLodScale;
    float     oceanSSRFadeDistance;

    float     oceanFoamFadeDistance;
    float     oceanPlanarFadeDistance;
    float     oceanPlanarMaxLod;
    float     oceanWaveFadeFootprint;

    int32_t   oceanWaveIterations;
    int32_t   oceanBiomeMapIndex;
    float     oceanBiomeTintStrength;
    float     oceanShoreFadeScale;

    XMFLOAT4  oceanBiomeTint0;
    XMFLOAT4  oceanBiomeTint1;
    XMFLOAT4  oceanBiomeTint2;
    XMFLOAT4  oceanBiomeTint3;

    int32_t   oceanSketchMode;
    float     oceanSketchExposure;
    uint32_t  oceanSketchTonemap;
    float     oceanShoreFarSoftPx;

    int32_t   oceanShoreDistTexIndex;
    float     oceanShoreLodScale;
    float     oceanShoreDistNormM;
    int32_t   oceanWireframe;

    XMFLOAT2  oceanWindDir;
    float     oceanWind01;
    float     oceanNormalTime;

    XMFLOAT2  oceanWindDrift;
    float     oceanNormalHeight;
    float     oceanNormalChoppy;

    float     oceanGeomTime;
    float     oceanSwellAmplitude;
    float     oceanBaseSwayAmplitude;
    float     oceanShoreWaveAmplitude;

    int32_t   oceanTerrainFullHeightmapIndex;
    float     oceanSwellSpread;
    float     oceanDisplaceShoreBand;
    float     _oceanWindPad;

    int32_t   oceanNearRefrIndex;
    float     oceanNearRefrDistance;
    float     oceanNearRefrStrength;
    float     _oceanNearRefrPad;
};
static_assert(sizeof(CDLODOceanCB_Data) == 496, "CDLODOceanCB_Data size mismatch with HLSL");
#endif

#endif // WI_SHADERINTEROP_CDLOD_OCEAN_H