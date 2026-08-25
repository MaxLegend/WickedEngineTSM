// =============================================================================
// roadSDF_renderPS.hlsl
// Pixel Stage: Road SDF surface rendering — layered intersection blending
//
// CHANGES: Replaced manual PBR with engine's Surface + ForwardLighting pipeline
//          Roads now properly receive cascade shadows and all scene lights.
//          Removed hardcoded debugMode. Added fog support.
//          The road stays OUT of the Z-prepass (see CLAUDE_AO.md §3.2 — the raised-sliver
//          bug); it still receives screen-space AO at full strength (section 9 below) via
//          the depth the terrain writes at the same XZ. The gravel-shoulder blendmap paint
//          that used to visually ground the road edge was removed (VT tile resolution
//          didn't match the road curve → blocky stepped patches); it is replaced by the
//          GRAVEL BASE PAD below (SampleRoadGravel + section 8d): one continuous gravel
//          surface running under the whole road, with the paved deck composited on top of it.
//
// DRAW ORDER (hard requirement — the skirt is a real destination-read alpha blend):
//          road decks are NOT in the opaque batch. They are registered under FILTER_ROAD
//          (RoadSDFRenderer::Initialize) and drawn by their own DrawScene(DRAWSCENE_ROADS) issued
//          AFTER the custom CDLOD terrain callback (wiRenderPath3D.cpp), so rtMain already holds
//          the shaded ground here and a fading fragment composites into real terrain. If roads ever
//          fall back into DrawScene(OPAQUE) — which runs before the terrain, against a CLEARed
//          rtMain — the shoulder becomes an opaque black band again. (Making the TERRAIN draw
//          earlier instead was tried and crashes the device: D3D12 CopyTextureRegion corruption.)
//
// SDF DATA: two bindless textures via material.userdata:
//   userdata.x (int)          = primary SDF texture index
//   userdata.z (int)          = secondary SDF texture index
//   userdata.y (asfloat float)= textureScale
//
// MATERIAL SLOT LAYOUT:
//   BASECOLORMAP   (0) = Road albedo      (BC1/BC7)  — tiled with master-lane UV (full road width)
//   NORMALMAP      (1) = Road normal map  (BC5 RG tangent-space)
//   SURFACEMAP     (2) = PBR surface      (R=AO, G=roughness, B=metalness)
//   DISPLACEMENTMAP(3) = Displacement/height map — POM raymarch (section 7c), scale from
//                        material.GetParallaxOcclusionMapping() ← GraphicsConfig "road_parallax"
//   EMISSIVEMAP    (5) = World-space asphalt base texture (worldUV = worldPos.xz * 0.05)
//   OCCLUSIONMAP   (6) = Road marking texture (RGBA) — tiled with per-traffic-lane UV
//   TRANSMISSIONMAP(7) = (reserved)
// =============================================================================

// CONTACT SHADOWS (screen-space shadow mask) — the road deck is a RECEIVER, gated by depth.
// The road's custom-shader PSO only registers RENDERPASS_MAIN (RoadSDFRenderer::Initialize) — it
// never draws into the Z-prepass / primitiveID visibility buffer (same gap already worked around
// below for SSAO/SSGI: "rtLinearDepth lacks it"). Contact shadows ray-march that prepass depth, so
// the mask sampled at a road pixel really describes whatever the prepass holds there: the TERRAIN.
// For a ground deck that is the same surface ~5 cm below and the mask is exactly what we want (a
// car/lamp post/building standing on the road gets its contact shadow). For an ELEVATED deck
// (bridge, ramp) or right at a nearby silhouette it is a different surface entirely — that mismatch
// is what previously produced bright/dark halo rings and forced DISABLE_CONTACT_SHADOW here.
// SHADOW_MASK_DEPTH_GATE (shadingHF.hlsli::GetShadowMask) drops the mask back to 1 wherever the
// prepass depth disagrees with this fragment, which keeps the ground case and kills the artifact.
#define SHADOW_MASK_DEPTH_GATE
#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"
#include "ShaderInterop_RoadSDF.h"
#include "texelChecker.hlsli"   // shared texel-density checker (debug mode ROAD_DEBUG_CHECKER_BASE + cell)
#include "terrainFBM.hlsli"     // ANTI-TILING C: kTerrainDualFreqRatio + TerrainDualFreqMix, shared
                                // verbatim with the terrain so asphalt and ground dissolve their
                                // repeat with the SAME field at the SAME scale

// =============================================================================
// Noise helpers (procedural asphalt fallback)
// =============================================================================

float Hash(float2 p)
{
    float3 p3 = frac(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return frac((p3.x + p3.y) * p3.z);
}

float ValueNoise(float2 uv)
{
    float2 i = floor(uv);
    float2 f = frac(uv);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = Hash(i);
    float b = Hash(i + float2(1, 0));
    float c = Hash(i + float2(0, 1));
    float d = Hash(i + float2(1, 1));
    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

// =============================================================================
// Decode packed G channel: intH + roadType * 0.01 + fracH * 0.001
// =============================================================================

void DecodeHeightType(float packedG, out float outHeight, out uint outType, out bool outIsApron)
{
    float intG  = floor(packedG);
    float fracG = packedG - intG;
    // roadType is encoded as roadType*0.01; the fracH*0.001 term only adds <0.001, so the
    // "true" type lies in fracG*100 ∈ [type, type+0.1). On elevated/sloped meshes the float32
    // rounding of (intH + type*0.01) can push fracG*100 a hair BELOW an integer, and a bare
    // floor() then decodes type-1 — a road type with no per-type texture → BASECOLORMAP
    // (the random yellow squares on inclined SDF roads). Rounding to nearest tolerates ±0.5 of
    // noise and is still exact (the fracH contribution <0.1 never reaches the next type).
    // (socrep) Bit 3 of the type (+8) is the BUILDING APRON marker — see roadSDF_generateCS.
    // Types only ever reach 6, so the raw value 0..14 stays inside the same encoding budget and
    // costs no precision; mask it off before the value is used as a type.
    uint rawType = (uint)clamp(floor(fracG * 100.0f + 0.5f), 0.0f, 15.0f);
    outIsApron   = (rawType & 8u) != 0u;
    float fracH  = (fracG - (float)rawType * 0.01f) * 1000.0f;
    outHeight    = intG + fracH;
    outType      = min(rawType & 7u, ROAD_TYPE_COUNT - 1u);
}

// ============================================================================
// PARALLAX OCCLUSION MAPPING (road surface)
// Pipeline stage: Pixel Shader. Raymarches the road displacement map
// (DISPLACEMENTMAP slot, asphalt_disp) along the tangent-space view ray and
// returns a UV offset that shifts ALL road texture samples, faking geometric
// depth without tessellation — the same scheme as the terrain detail layer
// (TerrainPOM in terrainCDLOD_PS.hlsl).
// disp map convention: white = high surface (height in [0,1]); depth = 1 - height.
// ============================================================================
float2 RoadPOM(Texture2D<float4> dispTex, float2 baseUV, float2 dx, float2 dy,
               float3 viewTS, float heightScale, uint maxLayers)
{
    // Step count scales with grazing angle: head-on (|NdotV|→1) needs few steps,
    // grazing (→0) needs many to avoid stair-stepping. viewTS.z == NdotV.
    float nz         = max(abs(viewTS.z), 1e-3f);
    float layersMin  = max(4.0f, (float)maxLayers * 0.25f);
    float numLayers  = lerp((float)maxLayers, layersMin, saturate(nz));
    float layerDepth = 1.0f / numLayers;

    // Total UV travel from surface (depth 0) to depth 1 along the view ray.
    float2 P       = (viewTS.xy / nz) * heightScale;
    float2 deltaUV = P / numLayers;

    float  curDepth = 0.0f;
    float2 curUV    = baseUV;
    float  curH     = 1.0f - dispTex.SampleGrad(sampler_objectshader, curUV, dx, dy).r;

    // Steep-parallax march: walk the ray until it sinks below the heightfield.
    // Fixed upper bound (compiler-friendly); curDepth>=curH is the real exit.
    [loop]
    for (uint i = 0; i < 32u; ++i)
    {
        if (curDepth >= curH) break;
        curUV    -= deltaUV;
        curH      = 1.0f - dispTex.SampleGrad(sampler_objectshader, curUV, dx, dy).r;
        curDepth += layerDepth;
    }

    // Occlusion interpolation between the last two steps → smooth intersection.
    float2 prevUV  = curUV + deltaUV;
    float  afterD  = curH - curDepth;
    float  beforeD = (1.0f - dispTex.SampleGrad(sampler_objectshader, prevUV, dx, dy).r)
                     - curDepth + layerDepth;
    float  w       = afterD / max(afterD - beforeD, 1e-5f);
    float2 finalUV = lerp(curUV, prevUV, saturate(w));
    return finalUV - baseUV;
}

// =============================================================================
// GRAVEL BASE PAD — the material layer every road fragment starts from.
//
// This used to be a separate "shoulder skirt" shading function with its own lighting, taken
// through an early return for pixels beyond the paved edge. That made the road two adjacent
// SURFACES meeting at a seam, and the seam leaked: deck coverage (roadMask, from fwidth(d1))
// and skirt coverage (the alpha ramp) are different functions of distance, so once the edge
// went sub-pixel with distance neither side covered the pixel fully and the terrain showed
// through as a thin bright line along both sides of the road.
//
// Now gravel is a PAD that runs continuously UNDER the whole road — deck included — and the
// paved surface is composited on top of it with roadMask (see section 8d). One surface, one
// coverage value, no seam to leak through. Cost: this function only fetches material inputs;
// lighting still runs once, in section 9.
//
// Textures are reused from the GRAVEL road-type entry in the per-type buffer (no new assets);
// falls back to a flat dirt tint if GRAVEL has none configured. World-planar UV, not the
// lane-relative U1/V1 — those swirl badly off the road body.
// =============================================================================
// `lodScale` multiplies the sampling gradients (section 7c): the pad shares the road's
// distance texel-density LOD so the two never disagree about how sharp the ground is.
void SampleRoadGravel(int roadTypeBufferIdx, float3 worldPos, float lodScale,
                      out float3 gravelAlbedo, out float gravelRoughness, out float gravelAO)
{
    gravelAlbedo    = float3(0.30f, 0.24f, 0.17f); // flat dirt fallback
    gravelRoughness = 0.92f;
    gravelAO        = 0.85f;

    float2 worldUV = worldPos.xz * 0.15f;
    // World-planar and continuous → hardware derivatives are valid, they only need scaling.
    float2 dx = ddx_coarse(worldUV) * lodScale;
    float2 dy = ddy_coarse(worldUV) * lodScale;

    [branch]
    if (roadTypeBufferIdx >= 0)
    {
        ByteAddressBuffer roadTypeBuf = bindless_buffers[descriptor_index(roadTypeBufferIdx)];
        uint4 entry = roadTypeBuf.Load4(ROAD_TYPE_GRAVEL * 16u);
        int albedoIdx  = (int)entry.x;
        int surfaceIdx = (int)entry.z;
        [branch]
        if (albedoIdx >= 0)
            gravelAlbedo = bindless_textures[descriptor_index(albedoIdx)]
                            .SampleGrad(sampler_objectshader, worldUV, dx, dy).rgb;
        [branch]
        if (surfaceIdx >= 0)
        {
            float4 s        = bindless_textures[descriptor_index(surfaceIdx)]
                                .SampleGrad(sampler_objectshader, worldUV, dx, dy);
            gravelAO        = s.r;
            gravelRoughness = s.g;
        }
    }
}

// =============================================================================
// Main pixel shader
// =============================================================================

float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();
    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    int sdfTexIdx = (int)material.userdata.x;

    // =========================================================================
    // 1. SAMPLE PRIMARY SDF
    // =========================================================================

    float2 sdfUV     = uvsets.xy;
    float4 sdfSample = float4(1000.0f, 0.0f, 0.0f, 10.5f);
    // Packed channels (G = intH+type*0.01+fracH*0.001, A = V+laneCount*10) are NOT
    // linearly interpolable. Bilinear blending of two texels whose INTEGER height
    // differs by >=1m sweeps the fractional bits and decodes a garbage roadType
    // (e.g. 10.55 -> type 55 -> clamp to CONCRETE, which has no per-type texture ->
    // BASECOLORMAP fallback = the yellow seam band on vertical curves / segment joins).
    // Fetch packed data with a separate POINT sample so each pixel decodes its own texel.
    float4 sdfPacked = float4(1000.0f, 0.0f, 0.0f, 10.5f);

    // Array slice = height band, carried per-vertex in uvset_1.x (ground mesh = 0, bridge deck = band).
    // Each structural level samples its OWN slice → a bridge deck never reads the ground road beneath it,
    // and a ground texel under a bridge reads an empty slice 0 (discarded), so they no longer merge.
    int sliceIdx = clamp((int)(uvsets.z + 0.5f), 0, 63);

    [branch]
    if (sdfTexIdx >= 0)
    {
        Texture2DArray<float4> sdfTex = bindless_textures2DArray[descriptor_index(sdfTexIdx)];
        float2 uvC = saturate(sdfUV);
        sdfSample = sdfTex.SampleLevel(sampler_linear_clamp, float3(uvC, sliceIdx), 0); // smooth: R dist (AA), B U
        sdfPacked = sdfTex.SampleLevel(sampler_point_clamp,  float3(uvC, sliceIdx), 0); // exact: G height+type, A laneCount
    }

    float d1 = sdfSample.r;
    float U1 = sdfSample.b;

    // Lane count from the POINT-sampled alpha (the laneCount*10 term is non-interpolable).
    // V1 stays smooth: take it from the bilinear alpha minus the exact lane term
    // (laneCount is uniform across the visible road body, so the two agree there).
    // (socrep) Upper bound raised 12 -> 64. A building apron is ONE wide capsule, and it declares
    // a laneCount of (apron width / lane width) precisely so its perLaneWidth — and therefore its
    // asphalt tile size in METRES — comes out identical to a real road's. A 40 m yard needs ~13
    // of those, so the old cap of 12 would have silently re-stretched exactly what it fixes.
    uint  laneCount = (uint)clamp(floor(sdfPacked.a * 0.1f), 1.0f, 64.0f);
    float V1        = saturate(sdfSample.a - (float)laneCount * 10.0f);

    float roadHeight1;
    uint  roadType;
    bool  isApron;
    DecodeHeightType(sdfPacked.g, roadHeight1, roadType, isApron); // POINT sample: no cross-texel type bleed

    // Debug mode — stored as int cast to float in userdata.z.
    int debugMode = (int)material.userdata.z;

    // Junction-blend (outputSDF2) SRV index lives in road-type buffer entry[7].albedoIdx
    // (byte offset 7*16 = 112). Read here so it is available in EVERY shader mode
    // (including debug UV modes), without consuming a userdata slot.
    int junctionTexIdx = -1;
    {
        int rtbIdx = (int)material.userdata.w;
        [branch]
        if (rtbIdx >= 0)
        {
            ByteAddressBuffer rtb = bindless_buffers[descriptor_index(rtbIdx)];
            junctionTexIdx = (int)rtb.Load(7u * 16u);
        }
    }


    // =========================================================================
    // 2. EDGE MASK + DISCARD
    // =========================================================================

    // Clamp edgeAA: without the clamp, a sharp SDF step in the texture
    // (e.g. at the dirty-rect boundary where d1 jumps from ~16 to 9999 in one texel)
    // makes fwidth() enormous, which disables the discard and renders a visible rectangle.
    float edgeAA   = min(fwidth(d1) * 1.5f, 2.0f);
    float roadMask = 1.0f - smoothstep(-edgeAA, edgeAA, d1);

    float3 worldPos = input.GetPos3D();

    // GRAVEL PAD EXTENT. The pad is ONE continuous surface: solid from the road centre out to
    // kShoulderInner (so it also runs UNDERNEATH the asphalt), then fading to nothing over
    // kShoulderWidth metres. padCoverage is the only alpha this shader writes — the paved
    // surface is not a second surface, just a material blended on top of the pad by roadMask
    // (section 8d). Previously the beyond-the-edge band was shaded by a separate early-return
    // function, which made deck and shoulder two surfaces with two independent coverage ramps;
    // at distance the shared edge went sub-pixel and neither covered the pixel, so the terrain
    // showed through as a bright hairline along the road. A single surface cannot do that.
    // The hard mesh discard sits kShoulderHardMargin past the fade end, so geometry never
    // vanishes at the exact instant coverage reaches 0 (bad combo under TAA).
    const float kShoulderInner     = edgeAA * 2.0f;
    const float kShoulderWidth     = 2.5f; // metres of gravel fade beyond the paved edge
    const float kShoulderFade      = kShoulderInner + kShoulderWidth;
    const float kShoulderHardMargin = 1.0f;
    const float kShoulderOuter     = kShoulderFade + kShoulderHardMargin;

    float padCoverage = 1.0f - smoothstep(kShoulderInner, kShoulderFade, d1);

    [branch]
    if (d1 > kShoulderOuter || padCoverage < 0.004f)
        discard;

    // =========================================================================
    // 3. CURB HEIGHT OFFSET
    // =========================================================================

    const float curbHeightVal = 0.15f;
    // abs(V1-0.5)*2 > 0.76: in curb/sidewalk zone — lift by curbHeight (edgeDist defined below in section 7)
    // (socrep) A building apron has no kerb — section 7 zeroes its curb/sidewalk MASKS, and this is
    // the matching geometric half: without it the yard would keep a 15 cm lip around its rim, and
    // that lip would run right across the seam where the apron meets the carriageway.
    float displacedHeight = (!isApron && abs(V1 - 0.5f) * 2.0f > 0.76f)
                          ? roadHeight1 + curbHeightVal : roadHeight1;

    // =========================================================================
    // 4. GEOMETRIC NORMAL
    // =========================================================================

    float3 N_geom = normalize(input.nor);
    if (N_geom.y < 0.0f)
        N_geom = -N_geom;

    // =========================================================================
    // 5. TEXTURE UVs
    // =========================================================================

    float texScale = asfloat(material.userdata.y);
    if (texScale < 0.001f) texScale = 1.0f;

    // Slice separation handles TALL bridges (clearance >= ~half a band → own array slice).
    // But a LOW ramp (clearance < half a band) stays in slice 0, so the 2-D SDF texel is
    // sampled by BOTH the ground mesh (at terrain Y) and the elevated deck ribbon (at bezier
    // Y) → the road ghosts onto the terrain under the ramp. The encoded road surface height
    // (roadHeight1) is the bezier/ramp height: on the ground mesh it sits well above this
    // texel's worldPos.y → discard; on the deck ribbon roadHeight1 ≈ worldPos.y → kept.
    // (Ground road under a real over-road samples its own slice 0 with roadHeight1 ≈ terrain
    // → not discarded, so this doesn't regress over-road crossings.)
    [branch]
    if (roadHeight1 - worldPos.y > 1.5f)
        discard;

    // ASPHALT TILE SIZE (socrep) — expressed in METRES, not in lane widths.
    //
    // It used to be "how many lane widths one tile spans" (0.5 = one tile per two lane widths).
    // That reads fine for a road, where perLaneWidth is always the config lane width, but it is
    // a RELATIVE unit: anything whose perLaneWidth differs — a building apron is one wide
    // capsule — got its texture scaled by its own size. A small yard came out near the terrain's
    // density and a big one several times coarser, purely because it was bigger.
    //
    // Metric instead: one tile spans ROAD_ASPHALT_TILE_METERS of ground, full stop. U1 and
    // V1*laneCount are both in units of perLaneWidth, and perLaneWidth is ROAD_LANE_WIDTH_M for
    // roads AND (by construction, see RoadSDFSystem::AddBuildingApron) for aprons, so
    //   uv = (distance in perLaneWidth units) * (ROAD_LANE_WIDTH_M / tileMetres)
    // is metric for both. texScale is deliberately NOT part of this any more — it stays the lane
    // MARKING knob (section 7b), whose stripe length must not move with the asphalt.
    //
    // ROAD_LANE_WIDTH_M mirrors RoadSDFConfig::laneWidth. Keep the two in step; the SDF has no
    // channel left to carry it per-texel.
    // THE one knob for asphalt texel density. Reference points on the default world (1024^2
    // asphalt texture, 4096 m map, xzScale 4, VT tiling 128):
    //     6 m ≈ 171 texels/m — the original. Several times denser than anything around it: the
    //                          tile went sub-pixel at strategy camera heights and the road read
    //                          as featureless grey mush laid over a landscape that has visible
    //                          structure.
    //   256 m ≈   4 texels/m — the terrain's VIRTUAL TEXTURE density (16384 texels / 4096 m),
    //                          i.e. what the ground actually resolves. Tried, and it is the
    //                          opposite extreme: the terrain rescues its coarse VT base with a
    //                          live high-frequency DETAIL layer, the road has no equivalent, so
    //                          the asphalt simply lost all surface detail.
    //    32 m ≈  32 texels/m — HERE. Between the two: the tile is comfortably above pixel size
    //                          at gameplay distances (so the asphalt reads as asphalt at a
    //                          believable scale) without out-resolving the ground it lies on.
    //                          Also back under ROAD_ANTITILE_MAX_TILE_M, so the dual-frequency
    //                          anti-tiling below switches itself back on to break up the repeat.
    // ROAD_LANE_WIDTH_M mirrors RoadSDFConfig::laneWidth — the SDF has no channel left to carry
    // it per-texel, so the two must be kept in step by hand.
    const float ROAD_LANE_WIDTH_M        = 3.0f;
    const float ROAD_ASPHALT_TILE_METERS = 32.0f;
    const float asphaltScale = ROAD_LANE_WIDTH_M / ROAD_ASPHALT_TILE_METERS;

    // V1 spans [0..1] across full road width; U1 = arcLength / perLaneWidth.
    // For 1:1 texel density V must advance at the same world-space rate as U:
    //   V1 * laneCount = signedLat / perLaneWidth  (one tile per lane-width, like U).
    // asphaltScale applied to both axes keeps square tiles at any scale setting.
    // Keep the UNFRAC'd value: the anti-tiling second sample must be frac(raw * ratio), and
    // frac(frac(raw) * ratio) is a different (broken) function.
    const float2 roadUVraw = float2(V1 * (float)laneCount * asphaltScale, U1 * asphaltScale);
    float2 roadUV1 = frac(roadUVraw);
    float2 worldUV = worldPos.xz * 0.05f;

    // =========================================================================
    // 6. ROAD-ALIGNED TBN
    // =========================================================================

    float3 dPdx = ddx_coarse(worldPos);
    float3 dPdy = ddy_coarse(worldPos);

    float dUdx = ddx_coarse(U1);
    float dUdy = ddy_coarse(U1);
    float dVdx = ddx_coarse(V1);
    float dVdy = ddy_coarse(V1);

    float det    = dUdx * dVdy - dUdy * dVdx;
    float invDet = (abs(det) > 1e-5f) ? (1.0f / det) : 0.0f;

    float3 T_raw = (dPdx * dVdy - dPdy * dVdx) * invDet;
    float3 B_raw = (dPdy * dUdx - dPdx * dUdy) * invDet;

    float3 T_gs   = T_raw - dot(T_raw, N_geom) * N_geom;
    float  T_len  = dot(T_gs, T_gs);
    float3 T      = (T_len > 1e-8f) ? (T_gs * rsqrt(T_len)) : normalize(dPdx - dot(dPdx, N_geom) * N_geom);

    [flatten]
    if (any(isnan(T)))
        T = normalize(float3(1, 0, 0) - dot(float3(1, 0, 0), N_geom) * N_geom);

    if (dot(cross(N_geom, T), B_raw) < 0.0f)
        T = -T;
    float3 B = cross(N_geom, T);

    float3x3 TBN = float3x3(T, B, N_geom);

    // =========================================================================
    // 6b. JUNCTION PATCH — masks derived from the crossing road's SDF, no disk
    //
    // The per-segment UV (U1 = arc-length, V1 = lateral) is C0 only WITHIN one road, so at
    // real junctions the nearest-segment assignment flips between texels and the UV swirls.
    // The CS bakes the SDF of the nearest road with a DIFFERENT roadID (d2) plus that road's
    // type; d1 is already here (sdfSample.r), so all three masks fall out of the pair:
    //
    //   jbTex  : |d1 - d2| small → the SDF MEDIAL AXIS, i.e. exactly where UV ownership flips.
    //            Only here are the road textures re-tiled with the affine coordinate in G/B —
    //            a thin organic ribbon rather than a stamp over the whole crossing.
    //   jbZone : d2 < 0 → the texel is inside a second road too = the real intersection area.
    //            Suppresses curb / sidewalk / lane markings, which do not run through a
    //            crossing, so the darkened road edges now stop exactly at the junction outline.
    //   jbType : crossfade towards the CROSSING road's coverage when the two road types differ
    //            (asphalt meeting gravel/concrete/dirt). d1 and d2 are linearly interpolated,
    //            so the boundary is a smooth isoline instead of the point-sampled roadType
    //            staircase (which would be one texel ≈ 1 m of hard zig-zag).
    //            d1 <= d2 always (the PS renders the nearest road), hence the range is 0..0.5:
    //            50/50 on the medial line, and the other side of it mirrors this exactly.
    // (Slice-0 only; off-road pixels are discarded anyway, so all three act as stencils.)
    // =========================================================================
    float  jd2      = ROAD_JUNCTION_FAR; // crossing road's SDF (metres)
    uint   jType1   = 0;                 // nearest road's type   — POINT sampled (packed pair)
    uint   jType2   = 0;                 // crossing road's type  — POINT sampled (packed pair)
    bool   jValid   = false;             // junction field readable for this pixel
    float2 jUV      = float2(0.0f, 0.0f);// junction-patch coordinate (U tiles, V tiles)
    [branch]
    if (junctionTexIdx >= 0 && sliceIdx == 0)
    {
        Texture2D<float4> junctionTex = bindless_textures[descriptor_index(junctionTexIdx)];
        float2 juvC = saturate(sdfUV);
        float4 js   = junctionTex.SampleLevel(sampler_linear_clamp, juvC, 0);
        float4 jp   = junctionTex.SampleLevel(sampler_point_clamp,  juvC, 0);
        jd2    = js.r;
        jUV    = js.gb;
        // Packed pair is at most 6 + 6*8 = 54. Anything above that is not CS output (e.g. the
        // ClearUAV fill), so the pair is rejected and the main SDF's roadType is used instead.
        uint packedTypes = (uint)max(floor(jp.a + 0.5f), 0.0f);
        jValid = (packedTypes <= 54u);
        if (jValid)
        {
            jType1 = min(packedTypes % 8u, ROAD_TYPE_COUNT - 1u);
            jType2 = min(packedTypes / 8u, ROAD_TYPE_COUNT - 1u);
        }
    }

    // Coverage type: take the junction field's OWN type whenever it is available. It is chosen by
    // the RAW nearest distance — the same quantity the blend weight below uses — whereas roadType
    // from the main SDF is the bridge tie-break winner (kTieEps + "prefer lower"). Within ~0.5 m of
    // a medial line the two disagree per texel, which made jType2 == roadType in scattered texels,
    // cancelling the blend there: that was the one-texel mosaic at coverage changes.
    uint coverageType = jValid ? jType1 : roadType;

    const float kSeamHalf = ROAD_JUNCTION_SEAM_HALF;
    float dGap    = max(jd2 - d1, 0.0f);   // 0 on the medial line, grows away from it
    float jbTex   = 1.0f - smoothstep(kSeamHalf * 0.4f, kSeamHalf, dGap);
    float jbZone  = 1.0f - smoothstep(-1.0f, 0.0f, jd2);
    float jbType  = (jType2 != coverageType) ? 0.5f * (1.0f - smoothstep(0.0f, kSeamHalf, dGap))
                                             : 0.0f;

    // Patch UV, laid out exactly like roadUV1 (.x = across / V axis, .y = along / U axis).
    // jUV is already in TILE units (1 tile = one lane width of the dominant road), and roadUV1
    // tiles once per lane width too, so multiplying by the same asphaltScale gives the patch the
    // IDENTICAL texel density as the surrounding road — only its orientation is uniform.
    // (asphaltScale, not raw texScale: the junction must follow the asphalt tile size, otherwise
    // the crossing would keep the old per-lane density and stand out against the roads.)
    float2 patchUV = float2(jUV.y, jUV.x) * asphaltScale;

    // Patch TBN — same derivation as section 6 but driven by the affine patch coordinate, so a
    // normal map sampled on the ribbon is oriented with the patch, not with the swirl.
    // Derivatives must be taken unconditionally (no divergent ddx).
    float3x3 TBN_patch = TBN;
    {
        float dJUdx = ddx_coarse(jUV.x);
        float dJUdy = ddy_coarse(jUV.x);
        float dJVdx = ddx_coarse(jUV.y);
        float dJVdy = ddy_coarse(jUV.y);

        float detJ    = dJUdx * dJVdy - dJUdy * dJVdx;
        float invDetJ = (abs(detJ) > 1e-7f) ? (1.0f / detJ) : 0.0f;

        float3 Tj_raw = (dPdx * dJVdy - dPdy * dJVdx) * invDetJ;
        float3 Bj_raw = (dPdy * dJUdx - dPdx * dJUdy) * invDetJ;
        float3 Tj_gs  = Tj_raw - dot(Tj_raw, N_geom) * N_geom;
        float  Tj_len = dot(Tj_gs, Tj_gs);

        [flatten]
        if (Tj_len > 1e-8f && !any(isnan(Tj_gs)))
        {
            float3 Tj = Tj_gs * rsqrt(Tj_len);
            if (dot(cross(N_geom, Tj), Bj_raw) < 0.0f)
                Tj = -Tj;
            TBN_patch = float3x3(Tj, cross(N_geom, Tj), N_geom);
        }
    }

    // =========================================================================
    // 7. ZONE MASKS — symmetric around road centerline
    //
    // V1 ∈ [0..1]: 0 = left road edge, 0.5 = center, 1 = right road edge.
    // edgeDist: 0 = centerline, 1 = either road edge (left OR right).
    //
    // Layout (proportional, matches config defaults laneWidth=3m):
    //   asphalt  : edgeDist < 0.76  (76% of half-width, center bulk)
    //   curb     : edgeDist 0.76..0.88  (thin band on both edges)
    //   sidewalk : edgeDist > 0.88  (outermost strip to mesh edge, both sides)
    // =========================================================================

    float edgeDist = abs(V1 - 0.5f) * 2.0f;

    float curbMask     = smoothstep(0.76f, 0.84f, edgeDist) *
                         (1.0f - smoothstep(0.88f, 0.96f, edgeDist));
    float sidewalkMask = smoothstep(0.88f, 0.96f, edgeDist);

    // Intersection area only: V1 is the swirling per-segment value there → force flat asphalt
    // (no curb/sidewalk through a crossing — also matches real intersections). Bounded by the
    // crossing outline, so the darkened edges keep running right up to the junction.
    curbMask     *= (1.0f - jbZone);
    sidewalkMask *= (1.0f - jbZone);

    // (socrep) A BUILDING APRON is a paved yard, not a road: no kerb, no pavement strip. Beyond
    // looking wrong, the ring would run straight through the seam where the apron meets the
    // street — a kerb across the carriageway.
    [flatten]
    if (isApron)
    {
        curbMask     = 0.0f;
        sidewalkMask = 0.0f;
    }

    float asphaltMask  = saturate(1.0f - curbMask - sidewalkMask);

    // =========================================================================
    // 7b. PER-LANE UV — derived analytically from master lane UV.
    //
    //   V1 spans [0..1] across the full road width (master SDF, continuous).
    //   Multiplying by laneCount and taking frac() tiles that range once per lane
    //   without any SDF2 / Voronoi boundaries.
    //
    //   laneV = frac(V1 * laneCount)   — [0..1] per lane
    //   laneU = frac(U1 * texScale)    — same longitudinal tiling as asphalt
    // =========================================================================

    // ---- TWEAK THESE VALUES ----
    // How many texture tiles repeat across the full road width (1.0 = one tile per lane)
    float markVRepeat      = (float)laneCount * 1.0f;
    // Visual stripe width scale: 1.0 = tile fills exactly one repeat, 0.5 = twice wider, 2.0 = twice narrower
    float markVStripeScale = 1.0f;
    // Repeats along road on top of texScale (1.0 = same density as asphalt texture)
    float markURepeat      = 1.0f;
    // ----------------------------

    float2 laneUV  = float2(frac(V1 * markVRepeat * markVStripeScale), frac(U1 * texScale * markURepeat));
    // Lane markings visible only on asphalt zone; fade out at curb boundary (edgeDist > 0.76).
    // (socrep) Never on a building apron — a yard has no lanes to mark, and with the apron's
    // laneCount (chosen for metric tiling, so 10+ on a big plot) the stripe texture would tile
    // across it a dozen times.
    float laneMask = isApron ? 0.0f : (1.0f - smoothstep(0.76f, 0.84f, edgeDist));

    // =========================================================================
    // 7c. TEXEL-DENSITY LOD + ANALYTIC SAMPLING GRADIENTS  (socrep)
    //
    // TWO problems this fixes, both invisible up close and both loud at distance:
    //
    // 1. FRAC BREAKS THE HARDWARE MIP SELECTION. Every road UV above is frac()'d, so the
    //    2x2 quad that straddles a tile seam sees a ~1.0 jump in UV. Sample() derives its
    //    mip from that jump, so the seam pixels snap to the COARSEST mip — a one-pixel
    //    line of mush along every tile boundary, and unreliable mips in general. U1/V1
    //    themselves are continuous inside a road, so the correct gradients are analytic:
    //    differentiate U1/V1 (already done in section 6) and scale by the tiling factors.
    //
    // 2. THE ROAD HAD NO DISTANCE LOD OF ITS OWN. Its texel density is several times the
    //    terrain's (a road tile is ~2 lane widths of a 1k texture ≈ hundreds of texels/m,
    //    against the terrain's virtual texture at ~16 tx/m), and nothing lowered that with
    //    distance: far asphalt kept resolving full-density detail, which reads as a
    //    shimmering over-detailed ribbon laid over a smooth landscape (and costs bandwidth
    //    for detail below one pixel). Scaling the gradients pushes the sampled mip up
    //    smoothly with camera distance, so the road's EFFECTIVE density falls off to meet
    //    the terrain instead of staying pinned at its near-field value.
    //
    // Strength = MaterialComponent::displacementMapping (unused by this custom shader
    // otherwise), pushed live from Graphics Settings "road_texel_lod" by RoadSDFSystem.
    // It is the gradient multiplier reached at ROAD_TEXEL_LOD_FAR: 2 = one mip coarser,
    // 4 = two, 8 = three. <= 1 disables the distance LOD (analytic gradients stay).
    // =========================================================================

    const float ROAD_TEXEL_LOD_NEAR = 25.0f;    // m — full density closer than this
    const float ROAD_TEXEL_LOD_FAR  = 400.0f;   // m — maximum coarsening reached here

    float roadCamDist  = length(GetCamera().position - worldPos);
    float roadLodMax   = (float)material.GetDisplacement();
    float roadLodScale = 1.0f;
    [branch]
    if (roadLodMax > 1.0f)
    {
        float t = saturate((roadCamDist - ROAD_TEXEL_LOD_NEAR) /
                           max(ROAD_TEXEL_LOD_FAR - ROAD_TEXEL_LOD_NEAR, 1.0f));
        // Squared ramp: keep the near field untouched, spend the coarsening where the road is
        // already sub-pixel-detailed.
        roadLodScale = lerp(1.0f, roadLodMax, t * t);
    }

    // Analytic gradients (dUdx/dVdx from section 6) x tiling x distance LOD.
    const float2 asphaltUVRate = float2((float)laneCount * asphaltScale, asphaltScale);
    const float2 laneUVRate    = float2(markVRepeat * markVStripeScale, texScale * markURepeat);

    float2 roadUVdx = float2(dVdx * asphaltUVRate.x, dUdx * asphaltUVRate.y) * roadLodScale;
    float2 roadUVdy = float2(dVdy * asphaltUVRate.x, dUdy * asphaltUVRate.y) * roadLodScale;
    float2 laneUVdx = float2(dVdx * laneUVRate.x,    dUdx * laneUVRate.y)    * roadLodScale;
    float2 laneUVdy = float2(dVdy * laneUVRate.x,    dUdy * laneUVRate.y)    * roadLodScale;
    // patchUV is affine and continuous (no frac), so its hardware derivatives are already
    // correct — they only need the same distance scaling.
    float2 patchUVdx = ddx_coarse(patchUV) * roadLodScale;
    float2 patchUVdy = ddy_coarse(patchUV) * roadLodScale;

    // =========================================================================
    // 7d. ANTI-TILING C — dual-frequency mix (socrep), the terrain's mechanism reused verbatim.
    //
    // Asphalt now tiles at a fixed size in METRES, which is exactly what a building apron needed
    // — but it also means a big paved yard is a continuous surface showing that tile a hundred
    // times over. The terrain solved the identical problem for its material layers: sample a
    // second time at a NON-HARMONIC scale (0.41 — the two periods never re-align into a bigger
    // visible period) and cross-fade by a low-frequency FBM mask, so the obvious repeat
    // dissolves. Ratio and mask come from terrainFBM.hlsli, so asphalt and ground break up
    // with the same field at the same world scale instead of fighting each other.
    //
    // Bounded cost: ONE extra albedo tap (the repeat you notice is colour, not normal/roughness)
    // and only in the near field — past ROAD_ANTITILE_FAR the tile is already sub-pixel and the
    // distance LOD above has taken over, so the tap would buy nothing at full price.
    // =========================================================================
    // Auto-disabled once the tile is too big to repeat visibly (the mask + second tap exist to
    // dissolve a repeat, and a 256 m tile never shows twice on one road). Comparison of two
    // compile-time constants → the block folds away entirely when it is off, so retuning
    // ROAD_ASPHALT_TILE_METERS switches the anti-tiling on and off by itself at no idle cost.
    // At the current 32 m it is ON: a large paved yard shows that tile dozens of times.
    const float ROAD_ANTITILE_MAX_TILE_M = 48.0f;
    const float ROAD_ANTITILE_FAR        = 150.0f;   // m — fully faded out here
    float  antiTileFade = (ROAD_ASPHALT_TILE_METERS <= ROAD_ANTITILE_MAX_TILE_M)
                        ? saturate(1.0f - roadCamDist / ROAD_ANTITILE_FAR) : 0.0f;
    float  antiTileMix  = 0.0f;
    float2 roadUV2 = 0, roadUV2dx = 0, roadUV2dy = 0;
    [branch]
    if (antiTileFade > 0.01f)
    {
        antiTileMix = TerrainDualFreqMix(worldPos.xz) * antiTileFade; // [0.25,0.75] near, 0 far
        roadUV2     = frac(roadUVraw * kTerrainDualFreqRatio);
        roadUV2dx   = roadUVdx * kTerrainDualFreqRatio;
        roadUV2dy   = roadUVdy * kTerrainDualFreqRatio;
    }

    // =========================================================================
    // 8. PBR MATERIAL SAMPLING — per-type bindless textures
    //
    // userdata.w = SRV index of road-type texture buffer (ByteAddressBuffer).
    // Buffer layout: 7 entries × 16 bytes, each = {albedoIdx, normalIdx, surfaceIdx, dispIdx}.
    // Fallback: white (1,1,1) if no texture configured for the type.
    // =========================================================================

    float3 albedo    = float3(1.0f, 1.0f, 1.0f); // white fallback
    float3 N_surface = N_geom;
    float  ao        = 1.0f;
    float  roughness = 0.88f;
    float  metalness = 0.0f;

    // Read per-type texture indices from the type buffer (userdata.w)
    int roadTypeBufferIdx = (int)material.userdata.w;
    int perTypeAlbedoIdx  = -1;
    int perTypeNormalIdx  = -1;
    int perTypeSurfaceIdx = -1;
    int perTypeDispIdx    = -1;

    // Crossing road's coverage (only fetched when a DIFFERENT type actually meets here)
    int crossAlbedoIdx  = -1;
    int crossNormalIdx  = -1;
    int crossSurfaceIdx = -1;

    [branch]
    if (roadTypeBufferIdx >= 0)
    {
        ByteAddressBuffer roadTypeBuf = bindless_buffers[descriptor_index(roadTypeBufferIdx)];
        // 16 bytes per entry: int albedoIdx, int normalIdx, int surfaceIdx, int dispIdx
        uint4 entry = roadTypeBuf.Load4(coverageType * 16u);
        perTypeAlbedoIdx  = (int)entry.x;
        perTypeNormalIdx  = (int)entry.y;
        perTypeSurfaceIdx = (int)entry.z;
        perTypeDispIdx    = (int)entry.w;

        [branch]
        if (jbType > 0.01f)
        {
            uint4 entry2 = roadTypeBuf.Load4(jType2 * 16u);
            crossAlbedoIdx  = (int)entry2.x;
            crossNormalIdx  = (int)entry2.y;
            crossSurfaceIdx = (int)entry2.z;
        }
    }
    // No texture configured for the crossing type → nothing to blend towards, keep own coverage
    // (otherwise the crossing would fade into the white/grey fallback).
    if (crossAlbedoIdx < 0)
        jbType = 0.0f;

    // =========================================================================
    // 8a. PARALLAX OCCLUSION MAPPING — offset road UVs by the displacement map
    //
    // Mirrors the terrain detail-layer POM (terrainCDLOD_PS.hlsl): steep-parallax
    // march of the displacement map along the tangent-space view ray; the offset
    // shifts asphalt / lane-marking / junction-patch UVs together so all layers
    // stay registered. The marched map is the COVERAGE TYPE's own displacement
    // (per-type buffer entry.w) — gravel/cobblestone/etc. get their own depth —
    // with fallback to the material DISPLACEMENTMAP slot (global asphalt_disp) for
    // types without a configured map. Scale = MaterialComponent::parallaxOcclusionMapping,
    // fed live from Graphics Settings "road_parallax" (0 = off, default) by
    // RoadSDFSystem::Update. Fades out with distance (150→400 m) like the terrain
    // detail fade, so the far field never disagrees with the near field.
    // =========================================================================
    {
        const float pomScale = (float)material.GetParallaxOcclusionMapping();
        const bool  haveDisp = (perTypeDispIdx >= 0) || material.textures[DISPLACEMENTMAP].IsValid();
        [branch]
        if (pomScale > 0.0001f && haveDisp)
        {
            Texture2D<float4> dispTex = (perTypeDispIdx >= 0)
                ? bindless_textures[descriptor_index(perTypeDispIdx)]
                : bindless_textures[descriptor_index(material.textures[DISPLACEMENTMAP].texture_descriptor)];
            float  camDist = length(GetCamera().position - worldPos);
            float  pomFade = 1.0f - saturate((camDist - 150.0f) / 250.0f);
            float3 Vw      = normalize(GetCamera().position - worldPos);
            float3 Vts     = float3(dot(Vw, T), dot(Vw, B), dot(Vw, N_geom));
            // Analytic gradients (section 7c) — ddx_coarse(roadUV1) explodes on every frac seam.
            float2 pomOff  = RoadPOM(dispTex, roadUV1, roadUVdx, roadUVdy,
                                     Vts, pomScale * pomFade, 24u);
            roadUV1 += pomOff;
            laneUV  += pomOff;
            patchUV += pomOff;
        }
    }

    // --- Albedo ---
    [branch]
    if (perTypeAlbedoIdx >= 0)
    {
        // Per-type buffer path: separate texture per road type
        Texture2D<float4> albedoTex = bindless_textures[descriptor_index(perTypeAlbedoIdx)];
        float3 sampled = albedoTex.SampleGrad(sampler_objectshader, roadUV1, roadUVdx, roadUVdy).rgb;
        // Anti-tiling C (section 7d): dissolve the base repeat against a second, non-harmonic
        // scale. Before the junction crossfades below — the junction stamp is deliberately a
        // single clean tiling and must not be broken up.
        [branch]
        if (antiTileMix > 0.01f)
        {
            float3 s2 = albedoTex.SampleGrad(sampler_objectshader, roadUV2, roadUV2dx, roadUV2dy).rgb;
            sampled   = lerp(sampled, s2, antiTileMix);
        }
        // Junction circle: crossfade to the patch tiling (same texel size, uniform orientation).
        // patchUV is affine and continuous over the whole disk (no frac), so plain Sample mips
        // cleanly and the stamp cannot swirl.
        [branch]
        if (jbTex > 0.01f)
        {
            float3 ws = albedoTex.SampleGrad(sampler_objectshader, patchUV, patchUVdx, patchUVdy).rgb;
            sampled   = lerp(sampled, ws, jbTex);
        }
        // Different coverage on the crossing road → crossfade into it across the medial line.
        [branch]
        if (jbType > 0.01f)
        {
            float3 cs = bindless_textures[descriptor_index(crossAlbedoIdx)]
                        .SampleGrad(sampler_objectshader, patchUV, patchUVdx, patchUVdy).rgb;
            sampled   = lerp(sampled, cs, jbType);
        }
        albedo = sampled                                  * asphaltMask
               + sampled * float3(0.75f, 0.72f, 0.70f)   * curbMask
               + sampled * float3(1.12f, 1.10f, 1.06f)   * sidewalkMask;
    }
    else if (material.textures[BASECOLORMAP].IsValid())
    {
        // Fallback: BASECOLORMAP loaded by ApplyRoadTextures() — used when per-type buffer isn't ready yet
        float3 sampled = (float3)material.textures[BASECOLORMAP].SampleGrad(
            sampler_objectshader, float4(roadUV1, 0, 0),
            float4(roadUVdx, 0, 0), float4(roadUVdy, 0, 0)).rgb;
        // Anti-tiling C (section 7d) — same treatment as the per-type path above.
        [branch]
        if (antiTileMix > 0.01f)
        {
            float3 s2 = (float3)material.textures[BASECOLORMAP].SampleGrad(
                sampler_objectshader, float4(roadUV2, 0, 0),
                float4(roadUV2dx, 0, 0), float4(roadUV2dy, 0, 0)).rgb;
            sampled = lerp(sampled, s2, antiTileMix);
        }
        // Junction circle: crossfade to the patch tiling (same texel size, uniform orientation).
        [branch]
        if (jbTex > 0.01f)
        {
            float3 ws = (float3)material.textures[BASECOLORMAP].SampleGrad(
                sampler_objectshader, float4(patchUV, 0, 0),
                float4(patchUVdx, 0, 0), float4(patchUVdy, 0, 0)).rgb;
            sampled   = lerp(sampled, ws, jbTex);
        }
        albedo = sampled                                  * asphaltMask
               + sampled * float3(0.75f, 0.72f, 0.70f)   * curbMask
               + sampled * float3(1.12f, 1.10f, 1.06f)   * sidewalkMask;
    }
    else
    {
        // Last resort: neutral grey — OLD was float3(1,1,1) white which caused overexposed road
        albedo = float3(0.18f, 0.18f, 0.18f) * asphaltMask
               + float3(0.13f, 0.13f, 0.12f) * curbMask
               + float3(0.80f, 0.80f, 0.80f) * sidewalkMask;
    }

    // --- Normal map ---
    [branch]
    if (perTypeNormalIdx >= 0)
    {
        Texture2D<float4> normalTex = bindless_textures[descriptor_index(perTypeNormalIdx)];
        float4 ns  = normalTex.SampleGrad(sampler_objectshader, roadUV1, roadUVdx, roadUVdy);
        float3 Nts;
        Nts.xy = ns.rg * 2.0f - 1.0f;
        Nts.z  = sqrt(saturate(1.0f - dot(Nts.xy, Nts.xy)));
        Nts.xy *= (float)material.GetNormalMapStrength();
        N_surface = normalize(mul(normalize(Nts), TBN));

        // Junction circle: the road TBN is garbage where the UV swirls, but the patch frame is
        // affine → re-sample the same normal map with the patch UV/TBN instead of flattening.
        [branch]
        if (jbTex > 0.01f)
        {
            float4 nsP = normalTex.SampleGrad(sampler_objectshader, patchUV, patchUVdx, patchUVdy);
            float3 NtsP;
            NtsP.xy = nsP.rg * 2.0f - 1.0f;
            NtsP.z  = sqrt(saturate(1.0f - dot(NtsP.xy, NtsP.xy)));
            NtsP.xy *= (float)material.GetNormalMapStrength();
            float3 Np = normalize(mul(normalize(NtsP), TBN_patch));
            N_surface = normalize(lerp(N_surface, Np, jbTex));
        }

        // Crossing coverage: its own normal map, same patch frame.
        [branch]
        if (jbType > 0.01f && crossNormalIdx >= 0)
        {
            float4 nsC = bindless_textures[descriptor_index(crossNormalIdx)]
                         .SampleGrad(sampler_objectshader, patchUV, patchUVdx, patchUVdy);
            float3 NtsC;
            NtsC.xy = nsC.rg * 2.0f - 1.0f;
            NtsC.z  = sqrt(saturate(1.0f - dot(NtsC.xy, NtsC.xy)));
            NtsC.xy *= (float)material.GetNormalMapStrength();
            float3 Nc = normalize(mul(normalize(NtsC), TBN_patch));
            N_surface = normalize(lerp(N_surface, Nc, jbType));
        }
    }
    // else: N_surface stays as N_geom (flat)

    // --- Surface map (AO, roughness, metalness) ---
    [branch]
    if (perTypeSurfaceIdx >= 0)
    {
        // Per-type surface map
        Texture2D<float4> surfTex = bindless_textures[descriptor_index(perTypeSurfaceIdx)];
        float4 s  = surfTex.SampleGrad(sampler_objectshader, roadUV1, roadUVdx, roadUVdy);
        // Junction ribbon: same re-tiling as albedo/normal so AO+roughness match the patch.
        [branch]
        if (jbTex > 0.01f)
            s = lerp(s, surfTex.SampleGrad(sampler_objectshader, patchUV, patchUVdx, patchUVdy), jbTex);
        // Crossing coverage: its own surface map (gravel is far rougher than asphalt).
        [branch]
        if (jbType > 0.01f && crossSurfaceIdx >= 0)
            s = lerp(s, bindless_textures[descriptor_index(crossSurfaceIdx)]
                        .SampleGrad(sampler_objectshader, patchUV, patchUVdx, patchUVdy), jbType);
        ao        = s.r;
        roughness = s.g * (float)material.GetRoughness();
        metalness = s.b * (float)material.GetMetalness();
        roughness = lerp(roughness, min(roughness + 0.10f, 1.0f), curbMask);
        roughness = lerp(roughness, min(roughness + 0.05f, 1.0f), sidewalkMask);
    }
    else if (material.textures[SURFACEMAP].IsValid())
    {
        // Fallback: SURFACEMAP loaded by ApplyRoadTextures — ao from texture prevents road from being too bright vs terrain
        float4 s  = (float4)material.textures[SURFACEMAP].SampleGrad(
            sampler_objectshader, float4(roadUV1, 0, 0),
            float4(roadUVdx, 0, 0), float4(roadUVdy, 0, 0));
        // Junction circle: same re-tiling as albedo/normal so AO+roughness match the stamp.
        [branch]
        if (jbTex > 0.01f)
            s = lerp(s, (float4)material.textures[SURFACEMAP].SampleGrad(
                sampler_objectshader, float4(patchUV, 0, 0),
                float4(patchUVdx, 0, 0), float4(patchUVdy, 0, 0)), jbTex);
        ao        = s.r;
        roughness = s.g * (float)material.GetRoughness();
        metalness = s.b * (float)material.GetMetalness();
        roughness = lerp(roughness, min(roughness + 0.10f, 1.0f), curbMask);
        roughness = lerp(roughness, min(roughness + 0.05f, 1.0f), sidewalkMask);
    }
    else
    {
        // OLD: ao = 1.0f (default) — road had no AO reduction, 9x brighter than terrain at night
        roughness = lerp(0.88f, 0.60f, curbMask);
        roughness = lerp(roughness, 0.75f, sidewalkMask);
        ao = 0.85f; // approximate AO for flat asphalt without texture
    }

    // --- OCCLUSIONMAP (6) = Road marking texture (tiled per traffic lane) ---
    // Sampled with laneUV = float2(frac(markV), frac(markU*texScale)), same method as the asphalt
    // roadUV1 — but with the RAW texScale: markings stay one tile per lane, they must NOT follow
    // the asphalt's ROAD_ASPHALT_TILE_SCALE (that would stretch every stripe to double length).
    // Alpha channel controls where the marking is visible; RGB is the marking colour.
    [branch]
    if (material.textures[OCCLUSIONMAP].IsValid() && laneMask > 0.01f)
    {
        float4 markSample  = material.textures[OCCLUSIONMAP].SampleGrad(
            sampler_objectshader, float4(laneUV, 0, 0),
            float4(laneUVdx, 0, 0), float4(laneUVdy, 0, 0));
        float  blendWeight = markSample.a * laneMask * (1.0f - jbZone); // no lane stripes across the crossing
        albedo    = lerp(albedo,    markSample.rgb, blendWeight);
        roughness = lerp(roughness, 0.45f,          blendWeight);
    }

    // =========================================================================
    // 8d. GRAVEL BASE PAD — composite the paved surface ON TOP of the gravel pad
    //
    // Everything sampled above (asphalt/per-type coverage, curb+sidewalk tinting, lane
    // markings, POM) describes the PAVED surface. It only exists where roadMask > 0; outside
    // that the same fragment is bare pad. Blending here — before lighting — means one Surface,
    // one TiledLighting call and, crucially, ONE coverage value for the whole road (padCoverage),
    // so there is no deck/shoulder seam for the terrain to leak through at distance.
    // Off the deck roadMask is 0, so the swirling off-road V1 (which would read as "sidewalk"
    // there) contributes nothing.
    // =========================================================================
    {
        float3 gravelAlbedo;
        float  gravelRoughness;
        float  gravelAO;
        SampleRoadGravel(roadTypeBufferIdx, worldPos, roadLodScale,
                         gravelAlbedo, gravelRoughness, gravelAO);

        albedo    = lerp(gravelAlbedo,    albedo,    roadMask);
        roughness = lerp(gravelRoughness, roughness, roadMask);
        ao        = lerp(gravelAO,        ao,        roadMask);
        metalness *= roadMask;                                  // gravel is never metallic
        N_surface  = normalize(lerp(N_geom, N_surface, roadMask)); // pad is flat-shaded
    }

    // =========================================================================
    // 8b. DEBUG: INPUT OVERRIDES — modify albedo/normal/surface before lighting
    // =========================================================================

    // Mode 8: white albedo to isolate lighting contribution
    [branch]
    if (debugMode == ROAD_DEBUG_LIGHTING_ALL)
        albedo = float3(1.0f, 1.0f, 1.0f);

    // Mode 11: neutral grey albedo (removes texture contribution, keeps PBR)
    [branch]
    if (debugMode == ROAD_DEBUG_NO_ALBEDO)
        albedo = float3(0.18f, 0.18f, 0.18f) * asphaltMask
               + float3(0.13f, 0.13f, 0.12f) * curbMask
               + float3(0.80f, 0.80f, 0.80f) * sidewalkMask;

    // Mode 12: geometric normal only (removes normal map contribution)
    [branch]
    if (debugMode == ROAD_DEBUG_NO_NORMAL)
        N_surface = N_geom;

    // Modes 1000+N: TEXEL-DENSITY CHECKER, cell = N texels of the road's own albedo texture
    // (see texelChecker.hlsli for why the cell size rides in the mode id). The UV used is the
    // UNWRAPPED asphalt mapping — roadUV1 above is frac()'d per tile, and a checker built on it
    // would break at every tile seam. Texture dimensions are queried from the actual per-type
    // albedo so a 1024² road and a 512² road do NOT show the same cell size: that difference is
    // exactly what is being measured.
    [branch]
    if (debugMode >= ROAD_DEBUG_CHECKER_BASE)
    {
        float cellTexels = max((float)(debugMode - ROAD_DEBUG_CHECKER_BASE), 1.0f);
        float2 texDim = float2(512.0f, 512.0f);   // fallback: nominal road texture size
        [branch]
        if (perTypeAlbedoIdx >= 0)
        {
            uint tw, th;
            bindless_textures[descriptor_index(perTypeAlbedoIdx)].GetDimensions(tw, th);
            texDim = float2((float)tw, (float)th);
        }
        // Same UNFRAC'd asphalt UV the surface uses (roadUVraw), so the checker always measures
        // exactly the density the road is actually shaded at — no second copy of the expression
        // to drift out of sync when the tile size changes.
        albedo    = CheckerAlbedo(roadUVraw * texDim / cellTexels);
        N_surface = N_geom;
        ao        = 1.0f;
        roughness = 0.9f;
        metalness = 0.0f;
    }

    // Mode 13: disable surface map (AO=1, default roughness) — if AO map off = road brighter
    [branch]
    if (debugMode == ROAD_DEBUG_NO_SURFACE)
    {
        ao        = 1.0f;
        roughness = asphaltMask  * 0.88f
                  + curbMask     * 0.95f
                  + sidewalkMask * 0.90f;
        metalness = 0.0f;
    }

    // =========================================================================
    // 8c. DEBUG: PRE-LIGHTING VISUALIZATIONS — early returns before Surface/lighting
    // =========================================================================

    // Mode 1: raw sampled albedo, no lighting
    [branch]
    if (debugMode == ROAD_DEBUG_ALBEDO_RAW)
        return saturateMediump(float4(albedo, roadMask));

    // Mode 2: albedo source indicator (which code path provided the albedo)
    [branch]
    if (debugMode == ROAD_DEBUG_ALBEDO_SOURCE)
    {
        float3 srcTint;
        if (perTypeAlbedoIdx >= 0)
            srcTint = float3(0.0f, 1.0f, 1.0f);             // CYAN  = per-type texture buffer (correct path)
        else if (material.textures[BASECOLORMAP].IsValid())
            srcTint = float3(1.0f, 1.0f, 0.0f);             // YELLOW = BASECOLORMAP fallback
        else
            srcTint = float3(1.0f, 0.4f, 0.0f);             // ORANGE = procedural grey (no texture)
        return saturateMediump(float4(srcTint * 0.6f + albedo * 0.4f, roadMask));
    }

    // Mode 3: normal map visualized as color (N*0.5+0.5)
    // Flat surface facing up = (0.5, 0.5, 1.0) = medium blue
    // Tilted from normal map = colored deviation
    [branch]
    if (debugMode == ROAD_DEBUG_NORMALS)
        return saturateMediump(float4(N_surface * 0.5f + 0.5f, roadMask));

    // Mode 4: AO heatmap — GREEN=ao=1.0 (correct/dark), RED=ao=0.0 (missing AO → road too bright!)
    [branch]
    if (debugMode == ROAD_DEBUG_AO)
    {
        float3 aoViz = lerp(float3(1.0f, 0.0f, 0.0f), float3(0.0f, 1.0f, 0.2f), ao);
        // Add a white band at ao ≈ 1 for easy read
        aoViz = lerp(aoViz, float3(1.0f, 1.0f, 1.0f), saturate((ao - 0.95f) * 20.0f));
        return saturateMediump(float4(aoViz, roadMask));
    }

    // Mode 5: roughness heatmap — BLUE=smooth(0), RED=rough(1)
    [branch]
    if (debugMode == ROAD_DEBUG_ROUGHNESS)
    {
        float3 roughViz = lerp(float3(0.0f, 0.4f, 1.0f), float3(1.0f, 0.2f, 0.0f), roughness);
        return saturateMediump(float4(roughViz, roadMask));
    }

    // Mode 6: zone masks — RED=asphalt, GREEN=curb, BLUE=sidewalk
    // If you see only red the whole road, curb/sidewalk masks are broken
    [branch]
    if (debugMode == ROAD_DEBUG_ZONES)
    {
        float3 zoneViz = asphaltMask  * float3(0.9f, 0.1f, 0.1f)
                       + curbMask     * float3(0.1f, 0.9f, 0.1f)
                       + sidewalkMask * float3(0.1f, 0.2f, 0.9f);
        // Overlapping regions show as mixed color — helps detect mask overlap bugs
        return saturateMediump(float4(zoneViz, roadMask));
    }

    // Mode 7: SDF distance field — GREEN=road edge (d1≈0), BLUE=road center (d1<0), RED=outside (d1>0, should discard)
    [branch]
    if (debugMode == ROAD_DEBUG_SDF)
    {
        float3 sdfViz;
        float normD = d1 * 0.1f; // scale: ±10 world units maps to ±1
        if (d1 < -3.0f)
            sdfViz = lerp(float3(0.0f, 0.0f, 1.0f), float3(0.0f, 0.5f, 0.5f), saturate(-d1 * 0.05f));
        else if (d1 < 0.0f)
            sdfViz = lerp(float3(0.0f, 1.0f, 0.0f), float3(0.0f, 0.0f, 1.0f), -d1 * 0.33f);
        else
            sdfViz = float3(1.0f, 0.0f, 0.0f); // should not render (discard above), but visible as red border artifact
        return saturateMediump(float4(sdfViz, roadMask));
    }

    // =========================================================================
    // 8c-UV. UV DEBUG MODES — early returns for UV coordinate inspection
    // =========================================================================

    // Mode 15: V1 raw grayscale — 0(black)=left edge, 0.5(grey)=center, 1(white)=right edge
    // If symmetric, road center should be 50% grey; left and right edges equal brightness
    [branch]
    if (debugMode == ROAD_DEBUG_UV_V1)
        return saturateMediump(float4(V1, V1, V1, roadMask));

    // Mode 16: U1 longitudinal tiling — slow stripes along the road (0.25 = 1 stripe per 4 lane-widths)
    // Uniform spacing = arc-length parameterisation correct; bent/pinched = curvature error
    [branch]
    if (debugMode == ROAD_DEBUG_UV_U1)
    {
        float utile = frac(U1 * 0.25f);
        return saturateMediump(float4(utile, utile, utile, roadMask));
    }

    // Mode 17: asphalt UV tile — R=frac(V1*laneCount*asphaltScale), G=frac(U1*asphaltScale)
    // Should show exactly laneCount*ROAD_ASPHALT_TILE_SCALE tiles laterally (i.e. ONE tile across
    // a 2-lane road at the default 0.5) and the same density per lane-width longitudinally.
    [branch]
    if (debugMode == ROAD_DEBUG_UV_LANE_TILE)
    {
        // Show the EFFECTIVE per-lane UV: on the seam ribbon (jbTex) the swirling per-segment
        // tile is replaced by the affine patch tile actually used for asphalt. B channel shows
        // the intersection-area mask, so the crossing outline and the ribbon are both visible.
        float2 tile = (jbTex > 0.5f)
                    ? frac(patchUV)
                    : float2(frac(V1 * (float)laneCount * asphaltScale), frac(U1 * asphaltScale));
        return saturateMediump(float4(tile.x, tile.y, jbZone, roadMask)); // B = intersection area
    }

    // Mode 18: edge distance heatmap — BLUE=road center(0), RED=road edge(1), symmetric both sides
    // Both left and right edges should be equally red; perfect symmetry = UV computed correctly
    [branch]
    if (debugMode == ROAD_DEBUG_UV_EDGE_DIST)
    {
        float3 edgeViz = lerp(float3(0.0f, 0.2f, 0.9f), float3(0.95f, 0.1f, 0.0f), edgeDist);
        return saturateMediump(float4(edgeViz, roadMask));
    }

    // Mode 19: lane count heatmap — BLUE=1 lane, CYAN=2, GREEN=3, YELLOW=4, RED=5+
    [branch]
    if (debugMode == ROAD_DEBUG_UV_LANE_COUNT)
    {
        float t = saturate((float)(laneCount - 1) / 4.0f);
        float3 lcViz;
        if (t < 0.25f)      lcViz = lerp(float3(0.0f, 0.4f, 1.0f), float3(0.0f, 1.0f, 0.8f), t * 4.0f);
        else if (t < 0.50f) lcViz = lerp(float3(0.0f, 1.0f, 0.8f), float3(0.0f, 1.0f, 0.0f), (t - 0.25f) * 4.0f);
        else if (t < 0.75f) lcViz = lerp(float3(0.0f, 1.0f, 0.0f), float3(1.0f, 1.0f, 0.0f), (t - 0.50f) * 4.0f);
        else                lcViz = lerp(float3(1.0f, 1.0f, 0.0f), float3(1.0f, 0.0f, 0.0f), (t - 0.75f) * 4.0f);
        return saturateMediump(float4(lcViz, roadMask));
    }

    // =========================================================================
    // 8c. RAIN WETNESS (socrep) — asphalt darkens and glosses over in a downpour.
    //
    // Reads the SAME global level (ShaderScene::rain_wetness) as objectHF and as the terrain
    // wetmap CS, so the ground, the road deck and the buildings on it wet and dry together
    // instead of the road staying dry while the terrain around it darkens.
    // Applied after the gravel/pad blend and after the debug overrides (those return early),
    // i.e. on exactly the albedo/roughness/normal that go into lighting.
    // =========================================================================
    [branch]
    if (GetScene().rain_wetness.amount > 0)
    {
        ApplyRainWetness(GetRainWetness(N_geom), N_geom, albedo, roughness, N_surface);
    }

    // =========================================================================
    // 9. ENGINE LIGHTING — TiledLighting (shadows, all lights)
    //    Same path as standard opaque objects: iterates directional lights
    //    unconditionally (cascade shadows from buildings), tiled culling for
    //    point/spot lights. ForwardLighting was wrong here — it requires
    //    ForwardEntityMaskCB which is only bound for envmap/voxelize passes.
    // =========================================================================

    ShaderCamera camera = GetCamera();

    Surface surface;
    surface.init();
    surface.P           = worldPos;
    surface.N           = N_surface;
    surface.V           = normalize(camera.position - worldPos);
    surface.pixel       = (min16uint2)input.pos.xy;
    surface.screenUV    = input.pos.xy * camera.internal_resolution_rcp;
    surface.baseColor   = half4((half3)albedo, (half)padCoverage);
    surface.albedo      = (half3)albedo;
    surface.f0          = lerp((half3)0.04f, (half3)albedo, (half)metalness);
    surface.roughness   = (half)roughness;
    surface.occlusion   = (half)ao;
    surface.opacity     = (half)padCoverage;
    surface.facenormal  = (half3)N_geom;
    surface.update(); // computes NdotV, R, F

    float2 ScreenCoord = surface.screenUV;

    // SSAO — multiply texture AO by screen-space AO, same as the standard objectHF pipeline, at
    // FULL strength. The road sits flush on the terrain, whose depth is injected into all mips of
    // rtLinearDepth by the terrain Z-prepass + TerrainDepth_Patch BEFORE RenderAO, so the AO sampled
    // at road pixels is genuine ground occlusion — the old kRoadAOFloor clamp (from when the terrain
    // was absent from rtLinearDepth) is no longer needed. Texture/baked AO (surface map .r) stacks.
    [branch]
    if (camera.texture_ao_index >= 0)
    {
        half screenAO = bindless_textures_half4[descriptor_index(camera.texture_ao_index)]
                        .SampleLevel(sampler_linear_clamp, ScreenCoord, 0).r;
        surface.occlusion *= screenAO;
    }

    // Sky ambient (skylight fill) — captured BEFORE TiledLighting so it can be restored as a floor
    // afterwards (mirrors terrainCDLOD_PS). With VXGI enabled, TiledLighting REPLACES indirect.diffuse
    // with the screen-space VXGI buffer, which is ~0 for shadowed/under-building ground → black road.
    half3 skyAmbient = GetAmbient(N_surface);

    Lighting lighting;
    lighting.create(0, 0, skyAmbient, 0);

    TiledLighting(surface, lighting, GetFlatTileIndex(surface.pixel));

    // Sky-ambient floor: VXGI/GI may only ADD bounce, never darken below the open-sky skylight.
    // No-op when VXGI is off (indirect.diffuse already == skyAmbient); rescues the occluded case.
    lighting.indirect.diffuse = max(lighting.indirect.diffuse, skyAmbient);

    // Roads sit on top of terrain and catch too much direct light — attenuate slightly
    static const half kRoadDirectScale = 0.6h;
    lighting.direct.diffuse  *= kRoadDirectScale;
    lighting.direct.specular *= kRoadDirectScale;

    // CAST-SHADOW LIFT — make the terrain's cast shadow (and the terrain self-shadow the road sits
    // ~0.08 m on top of) PALER, matching terrainCDLOD_PS. TiledLighting already multiplied the sun by
    // the cascade shadow, so a shadowed road keeps only skyAmbient → near-black next to the soft-grey
    // terrain beside it. Re-sample the directional cascade and add back a fraction of the BLOCKED sun
    // only where in shadow (shadowTerm<1) and facing the sun. Added AFTER kRoadDirectScale so the fill
    // is not attenuated. (Constant for now; could be driven by a GraphicsConfig value if needed.)
    const float kRoadCastShadowLift = 0.35f; // fraction of the BLOCKED sun added back as fill
    {
        half NdotL = (half)saturate(dot(surface.N, (float3)GetSunDirection()));
        [branch]
        if (NdotL > 0.0h)
        {
            // Manual directional cascade shadow: 1 = fully lit, 0 = fully shadowed.
            float shadowTerm = 1.0f;
            [loop]
            for (uint li = directional_lights().first_item(); li < directional_lights().end_item(); ++li)
            {
                ShaderEntity light = load_entity(li);
                if (!light.IsCastingShadow()) continue;
                [loop]
                for (min16uint c = 0; c < light.GetShadowCascadeCount(); ++c)
                {
                    float3 spos = mul(load_entitymatrix(light.GetMatrixIndex() + c), float4(surface.P, 1.0)).xyz;
                    float3 suv  = clipspace_to_uv(spos);
                    if (is_saturated(suv))
                    {
                        shadowTerm = (float)shadow_2D(light, spos.z, suv.xy, c, surface.pixel).x;
                        break;
                    }
                }
                break;
            }
            // Add back a fraction of the BLOCKED sun as fill. Scaled by kRoadDirectScale so the fill
            // is a fraction of the SAME (attenuated) sun the LIT road receives — otherwise the raw
            // GetSunColor() fill (full strength, and possibly > TiledLighting's sun) overshoots the
            // 0.6×-attenuated lit road and a cast shadow renders BRIGHTER than its surroundings
            // (the "spotlight under the car"). With this, a shadowed pixel is always darker than lit.
            lighting.direct.diffuse += GetSunColor() * NdotL
                                     * (half)((1.0f - shadowTerm) * kRoadCastShadowLift) * kRoadDirectScale;
        }
    }

    // SSR — screen-space reflections into indirect specular
    [branch]
    if (camera.texture_ssr_index >= 0)
    {
        half4 ssr = bindless_textures_half4[descriptor_index(camera.texture_ssr_index)].SampleLevel(sampler_linear_clamp, ScreenCoord, 0);
        lighting.indirect.specular = lerp(lighting.indirect.specular, ssr.rgb * surface.F, ssr.a);
    }

    // SSGI — screen-space global illumination (contributes via surface.ssgi in ApplyLighting)
    [branch]
    if (camera.texture_ssgi_index >= 0)
    {
        surface.ssgi = bindless_textures_half4[descriptor_index(camera.texture_ssgi_index)].SampleLevel(sampler_linear_clamp, ScreenCoord, 0).rgb;
    }

    // =========================================================================
    // 9b. DEBUG: LIGHTING COMPONENT MANIPULATION — zero out what we don't want
    // Mode 9 (AMBIENT_ONLY):  show only indirect/env lighting, zero direct lights
    // Mode 10 (DIRECT_ONLY):  show only direct lights with white albedo, zero indirect
    // Mode 14 (NO_AMBIENT):   show only direct lights with real textures, zero indirect
    // =========================================================================
    [branch]
    if (debugMode == ROAD_DEBUG_AMBIENT_ONLY)
    {
        lighting.direct.diffuse  = (half3)0;
        lighting.direct.specular = (half3)0;
    }
    [branch]
    if (debugMode == ROAD_DEBUG_DIRECT_ONLY || debugMode == ROAD_DEBUG_NO_AMBIENT)
    {
        lighting.indirect.diffuse  = (half3)0;
        lighting.indirect.specular = (half3)0;
    }

    half4 color = half4((half3)albedo, (half)padCoverage);
    ApplyLighting(surface, lighting, color);

    // =========================================================================
    // 10. EDGE DARKENING + CURB FACE SHADOW
    // =========================================================================

    // Paved-edge darkening only — the gravel pad extends past the deck now, and darkening it
    // would redraw the very seam line this layout removes. Weighted by roadMask so it fades out
    // with the asphalt itself.
    color.rgb *= (half)lerp(1.0f, 0.92f + smoothstep(0.0f, 0.5f, -d1) * 0.08f, roadMask);

    if (curbMask > 0.01f)
        color.rgb *= (half)lerp(1.0f, 0.65f, (1.0f - abs(N_surface.y)) * curbMask);

    // =========================================================================
    // 11. FOG
    // =========================================================================

    float dist = length(worldPos - GetCamera().position);
    ApplyFog(dist, surface.V, color);

    // =========================================================================
    // 12. OUTPUT
    // =========================================================================

    // Pad coverage, NOT roadMask: the fragment is opaque wherever the gravel pad is solid
    // (which includes the whole paved deck) and only fades at the pad's outer edge.
    color.a = (half)padCoverage;

    return saturateMediump(color);
}
