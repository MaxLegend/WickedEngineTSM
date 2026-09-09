// =============================================================================
// roadSDF_renderPS.hlsl
// Pixel Stage: Road SDF surface rendering — SOLID COLOUR PER ROAD TYPE
//
// ############################################################################
// # STRIPPED TO THE BONE ON 2026-09-08, ON PURPOSE.                          #
// #                                                                          #
// # The full version — per-type textures, kerb/pavement bands, lane markings, #
// # the junction patch, the coverage joint, anti-tiling, POM, the texel LOD,  #
// # rain wetness and 22 debug modes — is archived VERBATIM at                 #
// #     SocialistRepublic/acrhive/road_shader_full_2026-09-08/                #
// #         roadSDF_renderPS_FULL.hlsl                                        #
// #         ShaderInterop_RoadSDF_FULL.h                                      #
// #         README.md      <- why, what, and how to restore                    #
// #                                                                          #
// # Six rounds of fixes to the junction blend never made a crossing look like #
// # two roads meeting, so the surface layer is being rebuilt from a known-good #
// # baseline instead of patched further. THIS FILE IS THAT BASELINE: it       #
// # answers exactly one question per pixel — "which road type covers me" —    #
// # and paints one flat colour for it. Nothing here samples a texture.        #
// #                                                                          #
// # REBUILD, STEPS 1 AND 2 (2026-09-08) — sections 1b and 3a..3d:             #
// #  * THE TYPE JOINT (step 1). Which coverage a pixel shows is no longer the #
// #    POINT-sampled type (whose boundary follows texel CELL EDGES = a 1 m    #
// #    staircase); it is the CANONICAL type pair weighted by the BILINEAR     #
// #    signed gap from the coverage-joint field. One smooth isoline decides   #
// #    both which two coverages and how much of each, so identity and weight  #
// #    can never disagree — that disagreement was round 1's dither.           #
// #  * THE ROAD RIBBONS (step 4). The surface (u,v) is a VERTEX ATTRIBUTE     #
// #    now: the chunk mesh is built as road-shaped strips carrying (lateral   #
// #    m, arc m) per vertex. A rasteriser interpolates an attribute only      #
// #    inside the triangles of the road that owns it, so two roads' frames    #
// #    cannot be mixed — the root cause of every wavy/whirlpool junction,     #
// #    which was never wrong VALUES but a shared raster with no owner per     #
// #    texel. The SDF keeps coverage, the alpha edge, the type joint and the  #
// #    SHAPE of every junction (still the plain min() union), so the          #
// #    flexibility it was chosen for is untouched.                            #
// #  * THE SDF-DERIVED LATERAL (step 2) survives as the FALLBACK for the      #
// #    legacy grid mesh and bridge decks: latM = halfWidth +                  #
// #    side*(d1+halfWidth), exactly the baked V*width but assembled from a    #
// #    continuous field plus two per-road constants.                          #
// #  * THE MATERIAL SET (step 2). albedo / normal / surface / displacement    #
// #    per coverage type, bindless out of the road-type buffer, metric tiling #
// #    from roads.json, SampleGrad with gradients from the unwrapped metres.  #
// #    The displacement drives a height-weighted joint, not parallax.         #
// # TRIED AND REJECTED (step 3, reverted): giving the crossing its own chart #
// # made of the second road's SDF, (-d1, -(d1 + roadGap)). Continuous and     #
// # node-free on paper; in the game it turned every crossing into mush, so    #
// # the arc length is back and its handover is left to the mip chain.         #
// #  * LANE MARKINGS are back (section 3d-bis, 2026-09-09): the OCCLUSIONMAP #
// #    slot composited over the coverage material, one tile per lane, faded   #
// #    before the kerb and suppressed inside a crossing.                      #
// # Still NOT read here, and still baked: the clustered junction patch and    #
// # its affine frame, the joint field's second FRAME,                         #
// # kerb/pavement bands, anti-tiling, POM, the texel LOD ramp. The            #
// # LONGITUDINAL axis still hands over at a junction — the mip blurs it       #
// # rather than tearing it.                                                   #
// #                                                                          #
// # WHAT IS DELIBERATELY KEPT, and why removing it would break something:     #
// #  * a coverage edge + discard — without them the road draws as its full    #
// #    rectangular mesh instead of a carriageway. Since 2026-09-09 a ribbon   #
// #    takes that edge from its OWN analytic lateral (dOwn), not from the SDF #
// #    union: the union has flat end caps and denies the ground a mitred      #
// #    ribbon legitimately covers on a bend, which is what tore curves open.  #
// #    The union survives as the fallback for the grid mesh and bridge decks. #
// #  * the array-slice select and the height discard — without them a bridge  #
// #    deck and the ground road under it merge into one surface;              #
// #  * ONE coverage value (roadCoverage) as the only alpha — the road must    #
// #    stay ONE surface with ONE ramp, or the terrain leaks through as a      #
// #    bright hairline at distance (see the gravel-pad archive for that);     #
// #  * the engine lighting path — a road that ignores the sun and the cascade #
// #    shadows cannot be judged against the terrain it lies on.               #
// #                                                                          #
// # WHAT IS NOT TOUCHED: roadSDF_generateCS.hlsl still bakes every field it   #
// # baked before (junction blend, coverage joint, UV, lane counts). Nothing   #
// # reads them right now. That is intentional — the bake is data, and leaving #
// # it intact means the surface layer can be rebuilt without re-deriving it,  #
// # and restoring the archived shader needs no CPU change at all.             #
// # resources/config/*.json are untouched by design.                          #
// ############################################################################
//
// DRAW ORDER (hard requirement — the road edge is a real destination-read alpha blend):
//          road decks are NOT in the opaque batch. They are registered under FILTER_ROAD
//          (RoadSDFRenderer::Initialize) and drawn by their own DrawScene(DRAWSCENE_ROADS) issued
//          AFTER the custom CDLOD terrain callback (wiRenderPath3D.cpp), so rtMain already holds
//          the shaded ground here and a fading fragment composites into real terrain. If roads ever
//          fall back into DrawScene(OPAQUE) — which runs before the terrain, against a CLEARed
//          rtMain — the shoulder becomes an opaque black band again.
//
// SDF DATA: bindless textures via material.userdata:
//   userdata.x (int)          = primary SDF texture index
//   userdata.z (int)          = shader debug mode (0..11, or ROAD_DEBUG_CHECKER_BASE + cell)
//   userdata.y (asfloat float)= textureScale — the lane markings' longitudinal repeat
//   userdata.w (int)          = road-type buffer index. Per-TYPE entries carry the four map SRVs,
//                               the metric tiling and (+24/+28) normal strength / POM depth scale.
//                               entry[7] is NOT a type: .x = junction-blend (outputSDF2) SRV,
//                               .y = coverage-joint (outputJoint) SRV — both read by the type joint
//                               in section 1b — and +24/+28 = the display EXPOSURE and TONEMAP id,
//                               which only the debug views use, to undo the display chain.
// Other material fields this shader reads:
//   GetParallaxOcclusionMapping() = POM depth (Graphics Settings "road_parallax"), section 3d-pre
//   textures[OCCLUSIONMAP]        = the lane-marking texture, section 3d-bis
//   textures[DISPLACEMENTMAP]     = global height map, POM fallback for a type with none of its own
// =============================================================================

// CONTACT SHADOWS (screen-space shadow mask) — the road deck is a RECEIVER, gated by depth.
// The road's custom-shader PSO only registers RENDERPASS_MAIN (RoadSDFRenderer::Initialize) — it
// never draws into the Z-prepass / primitiveID visibility buffer. Contact shadows ray-march that
// prepass depth, so the mask sampled at a road pixel really describes whatever the prepass holds
// there: the TERRAIN. For a ground deck that is the same surface ~5 cm below and the mask is
// exactly what we want; for an ELEVATED deck it is a different surface entirely, and that mismatch
// is what produced bright/dark halo rings. SHADOW_MASK_DEPTH_GATE (shadingHF.hlsli::GetShadowMask)
// drops the mask back to 1 wherever the prepass depth disagrees with this fragment.
#define SHADOW_MASK_DEPTH_GATE
#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"
#include "ShaderInterop_RoadSDF.h"
#include "texelChecker.hlsli"

// =============================================================================
// Decode packed G channel: intH + roadType * 0.01 + fracH * 0.001
// The apron marker rides in bit 3 of the type (types only ever use 0..6).
// =============================================================================
void DecodeHeightType(float packedG, out float outHeight, out uint outType, out bool outIsApron)
{
    float intG  = floor(packedG);
    float fracG = packedG - intG;
    // roadType is encoded as roadType*0.01; the fracH*0.001 term only adds <0.001, so the
    // "true" type lies in fracG*100 ∈ [type, type+0.1). On elevated/sloped meshes the float32
    // rounding of (intH + type*0.01) can push fracG*100 a hair BELOW an integer, and a bare
    // floor() then decodes type-1 — that was the random yellow squares on inclined SDF roads.
    // Rounding to nearest tolerates ±0.5 of noise and is still exact (the fracH contribution
    // <0.1 never reaches the next type).
    // Bit 3 of the type (+8) is the BUILDING APRON marker — see roadSDF_generateCS. Types only
    // ever reach 6, so the raw value 0..14 stays inside the same encoding budget.
    uint rawType  = (uint)clamp(floor(fracG * 100.0f + 0.5f), 0.0f, 15.0f);
    outIsApron    = (rawType & 8u) != 0u;
    float fracH   = (fracG - (float)rawType * 0.01f) * 1000.0f;
    outHeight     = intG + fracH;
    // NOT clamped to ROAD_TYPE_COUNT-1 on purpose. The full shader did `min(..., COUNT-1)`, which
    // silently rendered a corrupt type 7 as CONCRETE — a decode failure disguised as a road. Here
    // 7 falls through to MAGENTA, so it is impossible to miss.
    outType       = rawType & 7u;
}

// =============================================================================
// Decode the junction field's A channel into the CANONICAL COVERAGE PAIR.
//
// ONE decoder, used by both the shading path and the diagnostics (socrep 2026-09-09). It used to
// be written out inline in section 1b only; a diagnostic that re-implements a decode can disagree
// with the thing it is supposed to be measuring, and then the measurement is worthless. Returns
// false for every value the CS never writes — the ClearUAV fill, the "no segments" write and the
// elevated slice all land outside the [1024, 2048) validity window.
// =============================================================================
bool DecodeTypePair(float codeF, out uint slotLo, out uint slotHi, out uint gateQ)
{
    slotLo = 0u; slotHi = 0u; gateQ = 0u;
    uint code = (uint)max(floor(codeF + 0.5f), 0.0f);
    if (code < 1024u || code >= 2048u)
        return false;
    uint rest     = code - 1024u;
    uint typePack = rest % 64u;   // tLo + tHi*8
    gateQ  = rest / 64u;          // clustered-junction gate, 16 steps (UV repair only)
    slotLo = typePack % 8u;
    slotHi = typePack / 8u;
    return true;
}

// =============================================================================
// SOLID COLOUR PER ROAD TYPE — the whole "material system" of this baseline.
//
// Values are LINEAR (the render target is linear; the engine tonemaps later), and they are
// deliberately flat mid-tones rather than art-derived: the point is to read the SHAPE of the
// coverage and of the type boundaries without any texture detail to hide it. Apron gets its own
// colour so a building yard can be told apart from the street it touches.
//
// Ordered exactly as socrep::roads::RoadType / the ROAD_TYPE_* constants.
// =============================================================================
float3 RoadTypeSolidColour(uint roadType, bool isApron)
{
    [branch]
    if (isApron)
        return float3(0.30f, 0.28f, 0.24f);                     // apron — warm dark grey

    // An if-chain rather than a switch: HLSL case labels must be literal constants, and these are
    // `static const uint` from the interop header shared with C++. Seven compares cost nothing.
    if (roadType == ROAD_TYPE_DIRT)        return float3(0.24f,  0.15f,  0.08f); // brown
    if (roadType == ROAD_TYPE_GRAVEL)      return float3(0.34f,  0.30f,  0.24f); // pale warm grey
    if (roadType == ROAD_TYPE_CRUSHED)     return float3(0.28f,  0.26f,  0.23f); // grey-brown
    if (roadType == ROAD_TYPE_PANEL)       return float3(0.45f,  0.45f,  0.46f); // light concrete
    if (roadType == ROAD_TYPE_COBBLESTONE) return float3(0.20f,  0.22f,  0.26f); // blue-grey stone
    if (roadType == ROAD_TYPE_ASPHALT)     return float3(0.055f, 0.055f, 0.06f); // near-black
    if (roadType == ROAD_TYPE_CONCRETE)    return float3(0.55f,  0.55f,  0.54f); // pale concrete
    return float3(1.0f, 0.0f, 1.0f);                                             // MAGENTA = decode failure
}

// Same table addressed by the COVERAGE SLOT the bake sorts distances into: slots 0..6 are the road
// types, slot 7 is the building apron (its type rides +8 in the packed channel and the CS clamps it
// into this slot — see roadSDF_generateCS, dType[8]). The type joint works in slot space, so the
// apron takes part in it like any other surface instead of falling back to the point sample.
float3 RoadSlotColour(uint slot)
{
    return RoadTypeSolidColour(slot & 7u, slot == 7u);
}

// =============================================================================
// One coverage's full material, sampled in that coverage's own metric tiling.
//
// All four maps of the set are read here: albedo, normal (RG, Z reconstructed), surface
// (R = AO, G = roughness, B = metalness — the project-wide convention) and displacement
// (R = height, used by the joint blend in section 3d, NOT for parallax).
//
// SampleGrad, never Sample: the UV is wrapped with frac() so a plain Sample would see a full
// tile of jump at every wrap line and drop to the coarsest mip there — a grey grid over the whole
// network. The gradients are taken from the UNWRAPPED coordinate by the caller, so they are the
// true footprint everywhere, including across a wrap.
//
// A missing map is not an error: a type with no albedo keeps the flat type colour, one with no
// normal stays geometrically flat, one with no surface map gets the fixed PBR defaults. That is
// what keeps a half-configured roads.json rendering something recognisable instead of white.
// =============================================================================
void SampleRoadCoverage(int albedoIdx, int normalIdx, int surfaceIdx, int dispIdx,
                        float2 uv, float2 uvdx, float2 uvdy, float3 fallbackColour,
                        float normalStrength,
                        out float3 outAlbedo, out float3 outNormalTS, out float4 outSurface,
                        out float outHeight)
{
    outAlbedo   = fallbackColour;
    outNormalTS = float3(0.0f, 0.0f, 1.0f);
    outSurface  = float4(1.0f, 0.88f, 0.0f, 1.0f);  // AO=1, roughness=0.88, metal=0
    outHeight   = 0.5f;                             // flat: the joint blend degrades to a lerp

    float2 uvw = frac(uv);

    [branch]
    if (albedoIdx >= 0)
        outAlbedo = bindless_textures[descriptor_index(albedoIdx)]
                    .SampleGrad(sampler_objectshader, uvw, uvdx, uvdy).rgb;

    [branch]
    if (normalIdx >= 0)
    {
        float2 rg = bindless_textures[descriptor_index(normalIdx)]
                    .SampleGrad(sampler_objectshader, uvw, uvdx, uvdy).rg;
        // PER-TYPE NORMAL STRENGTH (roads.json "normal_strength", type buffer +24).
        //
        // WHY IT IS NEEDED AND NOT A COSMETIC KNOB. Measured on the shipped art: asphalt_normal
        // has sigma(R) = 16.4 / 255 and sigma(G) = 13.8 / 255, i.e. the tangent XY only swings
        // about +-0.13 (a 7 degree tilt); concrete_road_normal is sigma ~ 6 / 255, i.e. +-0.05
        // (under 3 degrees) — those maps really are almost flat. On top of that every road normal
        // ships as DXT5/BC3, whose RGB block gives X five bits and Y six, so a +-0.13 signal
        // survives in about four quantisation steps. Scaling XY here is the only lever that does
        // not require re-authoring the art, and Z is REBUILT from the scaled XY (not scaled), so
        // the result stays a unit vector instead of an un-normalised stretch.
        outNormalTS.xy = (rg * 2.0f - 1.0f) * normalStrength;
        outNormalTS.z  = sqrt(saturate(1.0f - dot(outNormalTS.xy, outNormalTS.xy)));
    }

    [branch]
    if (surfaceIdx >= 0)
        outSurface = bindless_textures[descriptor_index(surfaceIdx)]
                     .SampleGrad(sampler_objectshader, uvw, uvdx, uvdy);

    [branch]
    if (dispIdx >= 0)
        outHeight = bindless_textures[descriptor_index(dispIdx)]
                    .SampleGrad(sampler_objectshader, uvw, uvdx, uvdy).r;
}

// =============================================================================
// PARALLAX OCCLUSION MAPPING — restored 2026-09-09 (the displacement map did NOTHING before).
//
// Pipeline stage: Pixel Shader. Steep-parallax march of the coverage type's own displacement map
// along the tangent-space view ray; the returned UV offset shifts the whole material set together
// so albedo, normal, surface and the lane markings stay registered.
//
// WHY THE MAP WAS DEAD. After the 2026-09-08 rebuild the only consumer of the displacement map was
// the HEIGHT-WEIGHTED JOINT in section 3d — and on a ribbon `wJoint` is forced to 0, so `wSecond`
// is 0, so `wBlend` is identically 0 and the height never reached a single visible quantity. The
// map was sampled every frame and thrown away. Nothing else read it: `road_parallax` was pushed
// into MaterialComponent::parallaxOcclusionMapping by RoadSDFSystem::Update and no line of this
// shader looked at it.
//
// Convention: white = high surface, height in [0,1]; depth = 1 - height. Same scheme as the
// terrain detail layer (TerrainPOM in terrainCDLOD_PS.hlsl), so the two agree at a kerb.
// =============================================================================
float2 RoadPOM(Texture2D<float4> dispTex, float2 baseUV, float2 dx, float2 dy,
               float3 viewTS, float heightScale, uint maxLayers)
{
    // Step count scales with the grazing angle: head-on (|NdotV| -> 1) needs few steps, grazing
    // (-> 0) needs many or the silhouette stair-steps. viewTS.z IS NdotV in tangent space.
    float nz         = max(abs(viewTS.z), 1e-3f);
    float layersMin  = max(4.0f, (float)maxLayers * 0.25f);
    float numLayers  = lerp((float)maxLayers, layersMin, saturate(nz));
    float layerDepth = 1.0f / numLayers;

    float2 P       = (viewTS.xy / nz) * heightScale;   // total UV travel from depth 0 to depth 1
    float2 deltaUV = P / numLayers;

    float  curDepth = 0.0f;
    float2 curUV    = baseUV;
    float  curH     = 1.0f - dispTex.SampleGrad(sampler_objectshader, curUV, dx, dy).r;

    // Fixed upper bound keeps the compiler happy; curDepth >= curH is the real exit.
    [loop]
    for (uint i = 0; i < 32u; ++i)
    {
        if (curDepth >= curH) break;
        curUV    -= deltaUV;
        curH      = 1.0f - dispTex.SampleGrad(sampler_objectshader, curUV, dx, dy).r;
        curDepth += layerDepth;
    }

    // Occlusion interpolation between the last two steps -> a smooth intersection instead of a step.
    float2 prevUV  = curUV + deltaUV;
    float  afterD  = curH - curDepth;
    float  beforeD = (1.0f - dispTex.SampleGrad(sampler_objectshader, prevUV, dx, dy).r)
                     - curDepth + layerDepth;
    float  w       = afterD / max(afterD - beforeD, 1e-5f);
    float2 finalUV = lerp(curUV, prevUV, saturate(w));
    return finalUV - baseUV;
}

// =============================================================================
// DEBUG DISPLAY CALIBRATION — make a debug view show the NUMBER it is painting.
//
// THE PROBLEM IT SOLVES, stated as a measurement. This shader writes into the HDR scene target.
// tonemapCS then does, per pixel: `c * exposure` -> tone curve -> sRGB encode. With the shipped
// settings (exposure 3.2, tonemap = ACES) a roughness of 0.72 written here arrives on screen as a
// display value near 0.94 — so every surface/AO/roughness view looked "bright and washed out, and
// probably reduced relative to the source map". The texture was innocent; the VIEW was.
//
// THE INVERSION. We want the finished pixel to read back as `v`, so we solve the chain backwards:
//     want:  sRGBencode( Tone( c * E ) ) == v
//     =>     c = ToneInverse( sRGBdecode(v) ) / E
// sRGB decode and the exposure divide are trivial. Both tone curves the game can be set to are
// analytically invertible:
//   * REINHARD  x/(x+1) = L            ->  x = L / (1 - L)
//   * ACES (the BakingLab fit) is INmat -> RRTAndODTFit -> OUTmat -> saturate. The matrices are
//     inverted by their literal inverses below and RRTAndODTFit is a ratio of two quadratics, so
//     inverting it is one quadratic solve (see RRTAndODTFitInverse).
// Anything else (Filmic / Luma / Architect) falls back to the exposure divide alone — still far
// closer than nothing, and the log says which branch is live.
//
// The values are clamped just under 1: every tone curve is asymptotic, so v = 1 has no finite
// pre-image and would return +inf (which bloom would then smear over the screen).
// =============================================================================
// Numerically inverted from the two matrices in tonemapCS.hlsl (det 0.430026 / 1.853591). Sanity
// check if they are ever re-derived: every row of both originals sums to 1, so every row of both
// inverses must sum to 1 as well — which these do to five decimals.
static const float3x3 ACESInputMatInv =
{
    { 1.76474f, -0.67578f, -0.08896f},
    {-0.14703f,  1.16025f, -0.01322f},
    {-0.03634f, -0.16244f,  1.19877f}
};
static const float3x3 ACESOutputMatInv =
{
    {0.64304f, 0.31119f, 0.04578f},
    {0.05927f, 0.93144f, 0.00929f},
    {0.00596f, 0.06393f, 0.93012f}
};

float3 RRTAndODTFitInverse(float3 y)
{
    // y = (v^2 + 0.0245786 v - 0.000090537) / (0.983729 v^2 + 0.432951 v + 0.238081)
    // => (1 - 0.983729 y) v^2 + (0.0245786 - 0.432951 y) v - (0.000090537 + 0.238081 y) = 0
    float3 a = 1.0f      - 0.983729f * y;
    float3 b = 0.0245786f - 0.432951f * y;
    float3 c = -(0.000090537f + 0.238081f * y);
    float3 disc = max(b * b - 4.0f * a * c, 0.0f);
    // The physical root is the positive one; `a` stays positive for every y a display can hold.
    return (-b + sqrt(disc)) / (2.0f * max(a, 1e-4f));
}

float3 RoadDebugDisplay(float3 v, float exposure, uint tonemapMode)
{
    v = saturate(v);
    float invE = 1.0f / max(exposure, 1e-3f);

    [branch]
    if (tonemapMode == ROAD_TONEMAP_ACES || tonemapMode == ROAD_TONEMAP_REINHARD)
    {
        // Undo the display encode. ApplySRGBCurve_Fast in tonemapCS is the 1/2.2 power form, so
        // its inverse is pow(v, 2.2) — matched deliberately, not the piecewise sRGB standard.
        float3 lin = pow(min(v, 0.985f), 2.2f);
        float3 pre;
        [branch]
        if (tonemapMode == ROAD_TONEMAP_ACES)
        {
            float3 ap1 = mul(ACESOutputMatInv, lin);
            pre = mul(ACESInputMatInv, RRTAndODTFitInverse(ap1));
        }
        else
        {
            pre = lin / max(1.0f - lin, 1e-3f);      // inverse Reinhard
        }
        return max(pre, 0.0f) * invE;
    }
    return v * invE;   // unknown curve: exposure only
}

// =============================================================================
// Main pixel shader
// =============================================================================

float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();

    int sdfTexIdx = (int)material.userdata.x;
    int debugMode = (int)material.userdata.z;

    // =========================================================================
    // 1. SAMPLE PRIMARY SDF
    //
    // Two fetches of the same texture on purpose. R (distance) must be BILINEAR or the road edge
    // is a staircase; G (intH + type*0.01 + fracH*0.001) must be POINT, because interpolating a
    // packed value sweeps the fractional bits and decodes a garbage road type wherever two texels
    // differ by a whole metre of height.
    //
    // Array slice = height band, carried per-vertex in uvset_1.x (ground mesh = 0, bridge deck =
    // band). Each structural level samples its OWN slice, so a bridge deck never reads the ground
    // road beneath it and a ground texel under a bridge reads an empty slice 0 (discarded).
    // =========================================================================
    float2 sdfUV     = uvsets.xy;
    float4 sdfSample = float4(1000.0f, 0.0f, 0.0f, 10.5f);
    float4 sdfPacked = float4(1000.0f, 0.0f, 0.0f, 10.5f);

    // ROAD RIBBON MARKER — decoded first, because it decides how uvset_1 is read.
    // The atlas stream is R16G16_UNORM in [0,1]: .x = (roadType + 1)/16, which is non-zero only on
    // ribbon vertices (the chunk grid and the bridge deck leave the stream absent, so it reads back
    // as 0) and carries the road's OWN type; .y = the road's half-width normalised by
    // ROAD_RIBBON_WIDTH_SCALE. See ShaderInterop_RoadSDF.h for why the frame itself cannot live
    // here and the width cannot live in a uvset.
    //
    // Carrying the type per VERTEX is what makes seniority possible at all: the coverage pair in
    // the SDF is a POINT sample that flips between texels wherever the runner-up changes, so a
    // material chosen from it dithers. A vertex attribute is exact and stable.
    float2 ribbonAtl   = input.atl;
    uint   ribbonCode  = (uint)max(round(ribbonAtl.x * 16.0f), 0.0f);   // 0 = not a ribbon
    bool   onRibbon    = (ribbonCode > 0u);
    bool   ribbonApron = (ribbonCode >= 9u);                            // cosmetic yard asphalt
    uint   ribbonType  = onRibbon
                       ? min(ribbonCode - (ribbonApron ? 9u : 1u), ROAD_TYPE_COUNT - 1u) : 0u;
    float  ribbonHalfW = ribbonAtl.y * ROAD_RIBBON_WIDTH_SCALE;
    float2 ribbonFrame = uvsets.zw;   // (lateral metres from the kerb, arc metres) — ribbons only

    // uvset_1.x is the SDF array slice on the grid mesh and on bridge decks; on a ribbon that slot
    // holds the lateral instead, and ribbons are ground-only by construction (elevated segments are
    // skipped in BuildRibbonMeshes and drawn by BridgeSystem), so the slice is 0 there.
    int sliceIdx = onRibbon ? 0 : clamp((int)(uvsets.z + 0.5f), 0, 63);

    [branch]
    if (sdfTexIdx >= 0)
    {
        Texture2DArray<float4> sdfTex = bindless_textures2DArray[descriptor_index(sdfTexIdx)];
        float2 uvC = saturate(sdfUV);
        sdfSample = sdfTex.SampleLevel(sampler_linear_clamp, float3(uvC, sliceIdx), 0); // smooth: R
        sdfPacked = sdfTex.SampleLevel(sampler_point_clamp,  float3(uvC, sliceIdx), 0); // exact: G
    }

    float d1 = sdfSample.r;

    float roadHeight1;
    uint  roadType;
    bool  isApron;
    DecodeHeightType(sdfPacked.g, roadHeight1, roadType, isApron);

    // Surface parameterisation of the NEAREST road, as the bake wrote it:
    //   B = U1  = arc length / perLaneWidth   — BILINEAR (a plain length, safe to interpolate)
    //   A = V1 + laneCount*10                 — the lane term is packed, so POINT only
    // V1 is taken from the POINT sample and used for exactly ONE bit — which side of the centreline
    // this pixel is on. Its MAGNITUDE is never used: a per-SEGMENT value is discontinuous at every
    // junction, and a bilinear read of a discontinuous field crams the whole road width into one
    // texel (the wavy junction). Section 3b rebuilds the lateral coordinate from the continuous SDF
    // instead, and uses this bit only to un-mirror it. laneCount comes from the same point sample so
    // the two halves of the packed value cannot disagree.
    uint  laneCount = (uint)clamp(floor(sdfPacked.a * 0.1f), 1.0f, 64.0f);
    float V1p       = saturate(sdfPacked.a - (float)laneCount * 10.0f);
    float U1        = sdfSample.b;

    // =========================================================================
    // 1b. TYPE JOINT — the canonical type PAIR and the signed gap between them.
    //
    // THE DEFECT THIS REPLACES. `roadType` above is a POINT sample: it changes at texel CELL
    // EDGES, so wherever two coverage types meet, the colour boundary is the texel grid itself —
    // the 1 m staircase. Nothing about the geometry is stepped; only the way it was read.
    //
    // WHAT THE BAKE ALREADY PUBLISHES (roadSDF_generateCS, unchanged):
    //   junction field .A = 1024 + typePack + gateQ*64, typePack = tLo + tHi*8 — the two nearest
    //     coverage SLOTS, SORTED. Sorted is the whole point: the pair is the SAME number on both
    //     sides of the boundary, so a point sample of it cannot flip per texel (round 1's dither
    //     was a point-sampled identity fighting a bilinear weight).
    //   joint field .R = the SIGNED gap between those two slots' distance fields, in canonical
    //     order: > 0 means the LOW slot is the nearer surface. Both distances are minima over a
    //     FIXED set of types, so both — and their difference — are continuous; the sign flips
    //     exactly on gap == 0, and that isoline is the medial line between the two surfaces.
    //
    // WHY THE MEDIAL LINE AND NOT "the higher type is laid through" (which is what round 6 built).
    // The surface pattern in section 3b is built from the SDF, and the corners of its level sets
    // sit exactly where the two roads are equidistant — the medial line. Deciding the colour on
    // any other curve would put the colour boundary and the geometry's own corner in two different
    // places: two parallel seams where the reference asks for one. Same line for both, by
    // construction, and neither is repaired on top of the other.
    //
    // Both fields are 2-D, baked for the ground slice only, so an elevated deck keeps the point
    // sample (a bridge has no material joint to draw).
    // =========================================================================
    int junctionTexIdx = -1;   // outputSDF2 (junction field) — entry[7].x
    int jointTexIdx    = -1;   // outputJoint (coverage joint) — entry[7].y
    // Display chain, for the debug views only — entry[7] +24 / +28. Defaults are the shipped
    // graphics.json values, so a stale/unbound buffer still gives a roughly calibrated view.
    float dbgExposure  = 3.2f;
    uint  dbgTonemap   = ROAD_TONEMAP_ACES;
    {
        int rtbIdx = (int)material.userdata.w;
        [branch]
        if (rtbIdx >= 0)
        {
            ByteAddressBuffer rtb = bindless_buffers[descriptor_index(rtbIdx)];
            uint2 e7 = rtb.Load2(7u * ROAD_TYPE_ENTRY_STRIDE);
            junctionTexIdx = (int)e7.x;
            jointTexIdx    = (int)e7.y;
            // +24 / +28 of the SAME entry — the display chain. On a real TYPE entry those two
            // slots hold normalStrength / displacementScale; entry[7] is not a type, so
            // UploadRoadTypeTextureBuffer::fillDisplayFields parks the exposure and the tonemap id
            // there instead. Offsets must stay in step with RoadTypeTexEntry's last two members.
            uint2 e7d = rtb.Load2(7u * ROAD_TYPE_ENTRY_STRIDE + 24u);
            float ex  = asfloat(e7d.x);
            if (ex > 0.001f) { dbgExposure = ex; dbgTonemap = e7d.y; }
        }
    }

    // Declared OUTSIDE the branch: fwidth(gapSigned) below must run in uniform control flow.
    float gapSigned = ROAD_JUNCTION_FAR;  // >0 = the LOW slot is nearer          [BILINEAR]
    float roadGap   = ROAD_JUNCTION_FAR;  // d2 - d1 to the second nearest ROAD   [BILINEAR]
    uint  jSlotLo   = 0;
    uint  jSlotHi   = 0;
    bool  jValid    = false;

    [branch]
    if (junctionTexIdx >= 0 && jointTexIdx >= 0 && sliceIdx == 0)
    {
        float2 juvC = saturate(sdfUV);
        // A is a PACKED integer code — point sample only. Interpolating it would sweep through
        // type pairs that exist nowhere on the map. R is a plain distance: BILINEAR, because the
        // ribbon ownership test below splits two overlapping strips on it and a point sample would
        // put that split back on the texel grid.
        float jA = bindless_textures[descriptor_index(junctionTexIdx)]
                   .SampleLevel(sampler_point_clamp, juvC, 0).a;
        roadGap   = bindless_textures[descriptor_index(junctionTexIdx)]
                    .SampleLevel(sampler_linear_clamp, juvC, 0).r;
        gapSigned = bindless_textures[descriptor_index(jointTexIdx)]
                    .SampleLevel(sampler_linear_clamp, juvC, 0).r;

        // Valid CS output lives in [1024, 2048) — every integer there is still exact in fp16. The
        // ClearUAV fill and the "no segments" write both land outside it, so an untouched texel
        // reads as "no pair" and the point-sampled type is used instead.
        uint jGate = 0u;
        jValid = DecodeTypePair(jA, jSlotLo, jSlotHi, jGate);   // slot 7 = apron, a surface like any other
    }

    // =========================================================================
    // 2. COVERAGE — A RIBBON PAINTS ITS OWN CARRIAGEWAY AND NOTHING ELSE.
    //    (socrep 2026-09-09, second pass — the arbitration by DISCARD is gone.)
    //
    // WHAT WAS HERE AND WHY IT KEPT FAILING. Overlapping ribbons used to be arbitrated by two
    // `discard` rules, and both were fed — directly or through their rank gate — by a POINT
    // SAMPLE of the packed coverage pair. A hard kill driven by a point sample can only have a
    // TEXEL-QUANTISED boundary, which is exactly the reported "staircase of holes with visible
    // borders": debug mode 26 shows that pair boundary as a 1-texel diagonal staircase, and with
    // three surface types on the map (asphalt roads, concrete pavements, dirt paths) it runs
    // straight through every junction. Switching the seniority rule off (mode 23) made the
    // staircase disappear, which is what pinned it down.
    //
    // A second failure had the same shape: the coverage alpha came from d1, the UNION of every
    // segment's field. Straight segments are baked with FLAT end caps, so where two of them meet
    // at an angle the union leaves an uncovered wedge on the OUTSIDE of the bend — the mitred
    // ribbon covers that ground with geometry, but the union said "no road here" and the fragment
    // was thrown away. That is the tearing on curves.
    //
    // THE RULE NOW, and there is only one: a ribbon fragment shows its own road's surface exactly
    // where THAT road covers the ground, anti-aliased on its OWN analytic edge. dOwn is built
    // from the vertex lateral, so it is linear inside every triangle, exact at the kerb, and has
    // no texture, no filter and no point sample anywhere in it — a quantised boundary is now
    // impossible by construction.
    //
    // WHO WINS WHERE TWO ROADS OVERLAP: THE DRAW ORDER. BuildRibbonMeshes emits the strips sorted
    // by seniority rank (junior first, senior last) and the road PSO no longer writes depth, so
    // the senior surface is simply painted over the junior one, in primitive order, which the API
    // guarantees. That is the whole seniority mechanism now — no kill, nothing to disagree about,
    // and nothing left to Z-FIGHT, which is what the millimetric height offset was standing in
    // for (it is removed: it made two same-type roads meeting end to end sit at different heights
    // and opened a slit between them).
    // =========================================================================
    float3 worldPos = input.GetPos3D();

    // MY OWN carriageway. |lat - halfW| - halfW is the signed distance to this road's two kerbs.
    float dOwn  = abs(ribbonFrame.x - ribbonHalfW) - ribbonHalfW;

    // CORNER FILLET — the rounded junction corner, restored 2026-09-09. The full derivation is in
    // ShaderInterop_RoadSDF.h (ROAD_CORNER_FILLET_M); the short version:
    //   max(d1, dOwn - k) = "use the union where it is more generous, but at most k metres past my
    //                        own kerb", so the FULLY OPAQUE part of my surface stays bounded;
    //   min(dOwn, ...)    = "never less than my own edge", which is what preserves the mitre on a
    //                        bend (there the union has a flat-cap wedge with d1 > 0 < dOwn).
    // Away from other roads d1 tracks dOwn and this is an identity — the fillet exists only where
    // another road's body is actually within k, i.e. at junctions.
    // dCov is ALSO what the apron below fades on, and that is deliberate: two ramps measured on two
    // different quantities would meet at a STEP in alpha (opaque up to k, then whatever the other
    // ramp happens to be at k). Measured on the same value they are one continuous profile.
    //
    // THE UNION IS NOW A *SMOOTH* UNION (socrep 2026-09-09, third pass) — the sminK rounding, for
    // real this time. `d1` is a hard min of exact rectangles, so the outer corner of a crossing is a
    // hard 90 degrees and no per-ribbon clamp can round it: the shape belongs to the two fields
    // together, not to either road. The quadratic polynomial smooth-min needs exactly two numbers,
    //     smin(a,b,k) = min(a,b) - h*h*k/4,  h = saturate((k - |a-b|)/k),
    // and the bake already publishes both as CONTINUOUS order statistics: min(a,b) IS d1, and
    // |a-b| IS roadGap (d2 - d1, the gap to the second nearest ROAD). Nothing has to decide which
    // road is which — which is the whole reason this is safe, because every previous attempt to name
    // "the other road" went through the canonical type pair, and that pair is an ARGMIN and
    // therefore discontinuous inside every junction. Away from junctions roadGap is
    // ROAD_JUNCTION_FAR, h is 0, and dSmooth is bit-for-bit d1.
    float hSmooth = saturate((ROAD_JUNCTION_FILLET_M - roadGap) / ROAD_JUNCTION_FILLET_M);
    float dSmooth = d1 - hSmooth * hSmooth * ROAD_JUNCTION_FILLET_M * 0.25f;

    float kFillet = min(ROAD_CORNER_FILLET_M, ROAD_RIBBON_MARGIN_M);   // cannot paint past the mesh
    float dCov    = min(dOwn, max(dSmooth, dOwn - kFillet));

    // THE ROAD'S EDGE INTO THE GROUND (socrep 2026-09-09) — one ramp, not two.
    //
    // `ownAA` is the anti-aliasing floor: about one pixel of field, so the edge can never shimmer
    // however far away it is. ROAD_EDGE_FADE_M is the artistic fade that grounds the road in the
    // terrain. They are the SAME smoothstep, whose far end is whichever is wider, because two
    // separate ramps over the same ground composite as 1-(1-a)^2 and leave a bright terrain
    // hairline along every road once the edge goes sub-pixel — the defect the archived gravel pad
    // existed to prevent. Near the camera the fade wins (a soft metre-wide shoulder); far away the
    // AA floor wins (a crisp one-pixel edge). Nothing in between is ever a hard line.
    float ownAA   = clamp(fwidth(dCov) * 1.5f, 0.01f, 2.0f);
    float fadeEnd = max(ROAD_EDGE_FADE_M, ownAA);
    float aOwn    = 1.0f - smoothstep(-ownAA, fadeEnd, dCov);

    // UNION coverage — the fallback for everything that carries no road frame: the legacy grid
    // mesh and the bridge decks. Clamp edgeAA or a sharp SDF step (the dirty-rect boundary, where
    // d1 jumps from ~16 to 9999 in one texel) makes fwidth() enormous and the whole quad renders.
    float edgeAA = min(fwidth(d1) * 1.5f, 2.0f);
    float aUnion = 1.0f - smoothstep(-edgeAA, edgeAA, d1);

    // THE APRON (socrep 2026-09-09, second pass) — this road's OWN material lapping over the road
    // it meets, and the replacement for the entire junior-side material joint.
    //
    // The rule is: past the opaque part I keep painting MY surface, fading out over
    // ROAD_SENIOR_BLEED_M, but ONLY where another road's body actually lies under me (aUnion). Both
    // factors are continuous — the analytic lateral and the bilinear union — so there is nothing
    // here that can change identity between two texels. Compare with what it replaces: the junior
    // used to ASK the point-sampled type pair who its senior neighbour was, and that pair is an
    // argmin, discontinuous wherever two candidates are equidistant, i.e. exactly at a junction.
    // See ROAD_SENIOR_BLEED_M for the measurement that condemned it.
    //
    // TWO REASONS FOR THE aUnion FACTOR, and both are load-bearing:
    //   * without it, every road would wear a metre-and-a-half halo of its own material over open
    //     terrain — the apron must only exist where there is another road to lap onto;
    //   * it is also what fills the CONCAVE CORNER, because the union's own isoline is the rounded
    //     one (see the fillet above).
    //
    // Seniority is not consulted and does not need to be: strips are emitted junior-first, so the
    // senior's apron is painted last and lands ON TOP, while the junior's apron under the senior is
    // repainted by the senior's own full-alpha carriageway. Two roads of the same type apron each
    // other in the same material, which is invisible — as it should be.
    float aApron = (1.0f - smoothstep(0.0f, ROAD_SENIOR_BLEED_M, dCov)) * aUnion;

    // COVERAGE = the ONLY alpha this shader writes. Never add a second ramp for the area beyond
    // the edge: two independent coverage ramps put a bright terrain hairline along every road at
    // distance (that is what the archived gravel pad existed to prevent). The apron is not such a
    // second ramp — it is the SAME surface continuing, gated to ground another road already covers.
    float roadCoverage = onRibbon ? max(aOwn, aApron) : aUnion;

    bool killEdge = (roadCoverage < 0.004f);

    // Slice separation handles TALL bridges. A LOW ramp (clearance < half a band) stays in slice 0,
    // so the 2-D SDF texel is sampled by BOTH the ground mesh (at terrain Y) and the elevated deck
    // ribbon (at bezier Y) → the road ghosts onto the terrain under the ramp. The encoded road
    // surface height is the bezier/ramp height: on the ground mesh it sits well above this texel's
    // worldPos.y → discard; on the deck ribbon it matches → kept.
    bool killHeight = (roadHeight1 - worldPos.y > 1.5f);

    // WIREFRAME keeps every triangle. The coverage discard would throw away exactly the geometry
    // this mode exists to show — the overhang outside the carriageway that carries the fade, the
    // apron and the corner fillet — and the mesh would look narrower than it is.
    [branch]
    if ((killEdge || killHeight) && debugMode != ROAD_DEBUG_WIREFRAME)
        discard;

    // =========================================================================
    // 3. SURFACE — one flat colour per coverage, geometric normal, fixed PBR constants.
    // =========================================================================
    float3 N_geom = normalize(input.nor);
    if (N_geom.y < 0.0f)
        N_geom = -N_geom;

    // -------------------------------------------------------------------------
    // 3a. THE TYPE JOINT (rebuild step 1).
    //
    // ONE bilinear number decides everything: which side of the medial line this pixel is on AND
    // how much of each colour it gets. That is the invariant the earlier rounds kept breaking —
    // an identity read one way and a weight read another cannot agree on where the boundary is,
    // and half a texel of disagreement is a full material flip on the wrong side of the line.
    //
    // WIDTH. Since 2026-09-09 the ribbon path measures the joint on a plain DISTANCE to the
    // neighbouring surface (see the dMate note below), so ROAD_TYPE_JOINT_HALF now reads as metres
    // of GROUND there — 0.7 gives a 1.4 m transition across a 6 m carriageway, which is what a
    // real material joint looks like. The legacy grid/bridge path below still weights on the
    // medial gap, where the same number means ~half as much ground; that path has no seniority to
    // follow, so its joint stays on the medial line by construction.
    // jointAA is the anti-aliasing floor: half a pixel's worth of field, so the line is one pixel
    // wide at every distance and cannot shimmer. It is taken from the gap rather than from dMate
    // because a gap moves ~2 m per metre of ground — a conservative (too wide) AA floor can never
    // alias, while too narrow a one can. The cap keeps a texel where the field jumps (dirty-rect /
    // chunk seam, where the gap goes to ±500) from smearing the whole road.
    float gapSlope = fwidth(gapSigned);
    float jointAA  = min(gapSlope * 0.5f, 4.0f);
    float jointW   = max(jointAA, ROAD_TYPE_JOINT_HALF);
    // gapSigned > 0 = the LOW slot is nearer, so the HIGH slot's share falls as the gap rises.
    float wHi      = 1.0f - smoothstep(-jointW, jointW, gapSigned);

    // TRUST GATE — the one place this encoding can lie, and the cheapest possible test for it.
    //
    // The published gap is a difference of the two nearest SLOTS' distances, and WHICH slot is the
    // runner-up changes from texel to texel (crossing an asphalt street, the second surface is the
    // dirt road north of you on one side and the concrete pavement south of you on the other). The
    // canonical order flips with it, so the stored value can jump from -400 to +50 across ONE texel
    // — and bilinear interpolation of that jump passes through ZERO, which the weight above would
    // read as a material boundary and paint a hairline of a surface that is 400 m away. It is
    // sub-pixel, so it shows up as speckle along a road rather than as a line, which makes it
    // exactly the kind of artifact that costs a day to attribute.
    //
    // THE TEST. Every per-type distance field is 1-Lipschitz, so their difference cannot change
    // faster than 2 m per metre of ground: at a REAL joint fwidth(gap) is bounded by ~2 pixel
    // footprints. A jump across a runner-up change exceeds that by two orders of magnitude. Where
    // it does, the interpolated gap is fiction — and there the two surfaces are far apart anyway,
    // so the correct answer is simply the nearest one: the POINT-sampled type, which is exactly
    // what the pair would have saturated to. The two paths therefore agree everywhere except in
    // the fictional hairline, and the switch between them is invisible.
    float pxWorld    = fwidth(worldPos.x) + fwidth(worldPos.z);   // world metres per pixel (upper bound)
    bool  gapTrusted = gapSlope < 6.0f * pxWorld + 0.02f;         // 3x headroom over the Lipschitz bound

    // The two coverage SLOTS this pixel is between, and the weight of the HIGH one. Where the
    // joint field says nothing (elevated slice, untouched texel, trust gate) both collapse to the
    // point-sampled type and the blend becomes a no-op — the same fallback the flat colour used.
    bool  jointOn = jValid && gapTrusted;
    uint  slotLo  = jointOn ? jSlotLo : (isApron ? 7u : roadType);
    uint  slotHi  = jointOn ? jSlotHi : slotLo;
    float wJoint  = jointOn ? wHi     : 0.0f;

    // A RIBBON PAINTS ONE MATERIAL: ITS OWN (socrep 2026-09-09).
    //
    // The type comes from the VERTEX — exact and stable — and nothing here asks the point-sampled
    // canonical pair who the neighbour is. That question was the whole defect: the pair is an
    // ARGMIN over types, discontinuous wherever two candidates are equidistant, which is exactly
    // what a junction is. The neighbour's surface still reaches this ground, but as the
    // NEIGHBOUR'S OWN APRON painted over the top in draw order (see the coverage in section 2).
    //
    // The legacy grid mesh and bridge decks keep the medial blend below: they carry no vertex type,
    // so they have nothing to paint an apron WITH.
    uint slotSelf = onRibbon ? (ribbonApron ? 7u : ribbonType) : slotLo;
    slotLo = slotSelf;
    slotHi = onRibbon ? slotSelf : slotHi;
    wJoint = onRibbon ? 0.0f     : wJoint;

    // -------------------------------------------------------------------------
    // 3b. THE ROAD FRAME — the surface parameterisation, in METRES.
    //
    // LATERAL: rebuilt from the CONTINUOUS SDF, not read from the baked V. This is the whole
    // lesson of the earlier rounds and it decides two separate defects at once.
    //
    //   For the NEAREST segment the SDF is exactly  d1 = |signedLat| - halfWidth,
    //   so                                          d1 + halfWidth = |signedLat|,
    //   and therefore     latM = halfWidth + side * (d1 + halfWidth)
    //   is EXACTLY the baked V1 * roadWidth — metres from the left kerb — but assembled from a
    //   field that is continuous by construction plus two PER-ROAD CONSTANTS.
    //
    //   * WHY IT KILLS THE WAVY JUNCTION. V is per-SEGMENT, so it is discontinuous wherever the
    //     nearest segment changes, and a bilinear read of a discontinuous field is not a line but
    //     a ONE-TEXEL RAMP sweeping the whole range — metres of lateral crammed into a metre of
    //     ground. Here the only thing that jumps at a junction is `halfWidth`/`side`, which are
    //     constants: the result is a clean STEP at the medial line, never a smear.
    //   * WHY IT KILLS THE CENTRELINE SEAM. `side` is a POINT sample, so it flips on the texel
    //     grid — but it flips exactly on the centreline, where its coefficient (d1 + halfWidth) is
    //     ZERO. Both sides evaluate to `halfWidth` there. The one ingredient that is quantised is
    //     multiplied by something that vanishes precisely where it changes, so a mirror seam
    //     cannot exist. This is exact, not approximate, ONLY because segment width is always
    //     laneCount * laneWidth in RoadSDFSystem (Config::laneWidth = 3 m, never overridden). If
    //     that ever becomes per-road data, the width has to be baked or this seam comes back —
    //     the ROAD FRAME log checks the two against each other and warns.
    //
    // LONGITUDINAL: the baked arc length, bilinear. There is no continuous alternative — arc
    // length belongs to a road and two roads disagree about it — so at a junction it still hands
    // over. It does that gracefully rather than tearing: the gradients handed to SampleGrad come
    // from this same unwrapped value, so in the handover texel the footprint explodes, the sampler
    // drops to a coarse mip, and the seam reads as a narrow soft joint instead of torn tiling.
    //
    // TRIED AND REJECTED for the crossing body: a chart made of the second road's SDF
    // (-d1, -(d1 + roadGap)), i.e. "metres into the crossing" instead of the arc. It is continuous
    // and needs no junction node, but in practice it turned every crossing into mush — the phase
    // cut around the outline plus the axes exchanging roles on the diagonals read as noise, not as
    // an intersection. The arc's soft mip-blurred handover is the better of the two.
    // -------------------------------------------------------------------------
    // ON A RIBBON both axes are plain vertex attributes: exact, linear inside every triangle, and
    // impossible for the rasteriser to mix between roads. Their derivatives are therefore clean
    // too, which quietly removes two more things — the centreline ridge (there is no |lateral| kink
    // to flatten, so the TBN fallback below never fires) and the mip explosion at a junction (the
    // arc no longer jumps, so the seam is a hard cut instead of a blurred band).
    // OFF a ribbon (legacy grid mesh, bridge decks) the SDF-derived pair below is used instead.
    float roadHalfW = onRibbon ? ribbonHalfW
                               : max((float)laneCount * ROAD_LANE_WIDTH_M * 0.5f, 0.25f);
    float latSide   = (V1p >= 0.5f) ? 1.0f : -1.0f;
    float latM      = onRibbon ? ribbonFrame.x : (roadHalfW + latSide * (d1 + roadHalfW));
    float arcM      = onRibbon ? ribbonFrame.y : (U1 * ROAD_LANE_WIDTH_M);

    // Screen-space derivatives of the two axes, taken ONCE on the unwrapped metric values.
    float dLatX = ddx_coarse(latM), dLatY = ddy_coarse(latM);
    float dArcX = ddx_coarse(arcM), dArcY = ddy_coarse(arcM);

    // -------------------------------------------------------------------------
    // 3c. ROAD-ALIGNED TBN — from the LATERAL axis, with the road's own ridge handled.
    //
    // The classic cotangent frame fed with a single scalar: T is the world direction of increasing
    // latM, and the longitudinal axis is cross(N, T). Taking the tangent from the lateral rather
    // than from both axes is deliberate — the arc length is the discontinuous one, and feeding it
    // into the frame would lay a band of garbage tangents across every junction, exactly where a
    // normal map is most visible.
    //
    // |grad latM| = 1 everywhere except on the road's own centreline ridge, where the bilinear
    // filter flattens the kink and the gradient can collapse to near zero inside one texel,
    // leaving a strip of unstable tangents down the middle of every road. The arc gradient is well
    // defined exactly there, so it supplies the fallback — but ONLY where it is itself believable:
    // at a junction the arc hands over and its gradient explodes, so a naive "prefer whichever is
    // longer" would swap the two failures for each other. Both fields are 1-Lipschitz, so both
    // tests are the same scale-invariant comparison against the world pixel footprint that the
    // coverage trust gate already uses.
    // -------------------------------------------------------------------------
    float3 dPdx    = ddx_coarse(worldPos);
    float3 dPdy    = ddy_coarse(worldPos);
    float3 dp1perp = cross(N_geom, dPdx);
    float3 dp2perp = cross(dPdy, N_geom);
    float3 T_raw   = dp2perp * dLatX + dp1perp * dLatY;   // dir of increasing lateral
    float3 A_raw   = dp2perp * dArcX + dp1perp * dArcY;   // dir of increasing arc

    float latSlope = abs(dLatX) + abs(dLatY);             // = fwidth(latM), metres per pixel
    float arcSlope = abs(dArcX) + abs(dArcY);             // = fwidth(arcM), metres per pixel
    // A unit-gradient field yields ~0.5..1 pxWorld here; 0.15 leaves 3x headroom under the worst
    // legitimate case (gradient perpendicular to one screen axis) before the ridge is declared.
    bool  latOK    = latSlope > 0.15f * pxWorld;
    bool  arcOK    = arcSlope < 6.0f * pxWorld + 0.02f;   // same bound as the coverage trust gate

    float3 T_pick  = latOK ? T_raw
                   : (arcOK ? cross(A_raw, N_geom)
                            : (dPdx - dot(dPdx, N_geom) * N_geom));
    float  P_len2  = dot(T_pick, T_pick);
    float3 T       = (P_len2 > 1e-12f) ? (T_pick * rsqrt(P_len2)) : float3(1.0f, 0.0f, 0.0f);
    float3 B       = cross(N_geom, T);
    float3x3 TBN   = float3x3(T, B, N_geom);   // x = across the road, y = along it

    // -------------------------------------------------------------------------
    // 3d. MATERIAL SET — albedo / normal / surface / displacement, per coverage type.
    //
    // Per-type indices and metric tiling both live in the road-type buffer (userdata.w), one
    // 32-byte entry per type: +0 albedo, +4 normal, +8 surface, +12 displacement, +16 tile along,
    // +20 tile across. Paths and tiles come from resources/config/roads.json, so a type's look is
    // data, not code.
    //
    // SLOT 7 IS NOT A TYPE. The bake parks the building apron in coverage slot 7, and entry[7] of
    // this buffer is where the junction/joint SRV indices ride — reading it as textures would
    // sample the SDF fields as if they were asphalt. An apron is cosmetic asphalt copied from a
    // road, and the packed type still carries that underlying type, so slot 7 borrows it.
    // -------------------------------------------------------------------------
    // DOMINANT first, the other one only inside the joint. Sampling "lo then hi" would fetch both
    // material sets on every road whose nearest coverage happens to be the HIGH one — four extra
    // texture reads per pixel over the whole network, for a blend weight of 1. Relabelling by
    // dominance keeps the second set inside the joint band, and costs nothing in correctness: the
    // weight pair {wJoint, 1-wJoint} is the same set either way and the blend below is symmetric,
    // so the relabelling at wJoint = 0.5 cannot show.
    bool  hiDominant = (wJoint >= 0.5f);
    uint  slotMain   = hiDominant ? slotHi : slotLo;
    uint  slotOther  = hiDominant ? slotLo : slotHi;
    float wOther     = min(wJoint, 1.0f - wJoint);   // 0 away from the joint, 0.5 on its line

    uint   slotSecond = slotOther;
    float  wSecond    = wOther;

    // min(..., COUNT-1): a corrupt decode can hand back type 7, and entry[7] of this buffer is
    // NOT a road type — it carries the junction/joint SRV indices. Sampling an SDF field as an
    // albedo map would paint garbage; clamping paints CONCRETE instead, and debug mode 6 still
    // shows the bad decode as MAGENTA.
    uint texMain   = min((slotMain   == 7u) ? roadType : slotMain,   ROAD_TYPE_COUNT - 1u);
    uint texSecond = min((slotSecond == 7u) ? roadType : slotSecond, ROAD_TYPE_COUNT - 1u);

    int4   mapsMain   = int4(-1, -1, -1, -1);
    int4   mapsSecond = int4(-1, -1, -1, -1);
    // 0 = "derive it" (see the resolve below), which is also the right answer when the type
    // buffer is not bound yet: fit the carriageway rather than invent a metre count.
    float2 tileMain   = float2(0.0f, 0.0f);
    float2 tileSecond = float2(0.0f, 0.0f);
    // Per-type material parameters (entry +24 / +28). 1 = "the map exactly as authored".
    float  nrmStrMain   = 1.0f;
    float  nrmStrSecond = 1.0f;
    float  dispScaleMain = 1.0f;
    {
        int rtbIdx = (int)material.userdata.w;
        [branch]
        if (rtbIdx >= 0)
        {
            ByteAddressBuffer rtb = bindless_buffers[descriptor_index(rtbIdx)];
            mapsMain = (int4)rtb.Load4(texMain * ROAD_TYPE_ENTRY_STRIDE);
            uint4 tm = rtb.Load4(texMain * ROAD_TYPE_ENTRY_STRIDE + 16u);
            tileMain = float2(asfloat(tm.x), asfloat(tm.y));
            // 0 means "the CPU has not filled this in" (an old buffer layout, or the type buffer
            // not built yet) — fall back to 1 rather than to a black normal / no parallax.
            nrmStrMain     = (asfloat(tm.z) > 0.0001f) ? asfloat(tm.z) : 1.0f;
            dispScaleMain  = (asfloat(tm.w) > 0.0001f) ? asfloat(tm.w) : 1.0f;
            mapsSecond = (int4)rtb.Load4(texSecond * ROAD_TYPE_ENTRY_STRIDE);
            uint4 ts = rtb.Load4(texSecond * ROAD_TYPE_ENTRY_STRIDE + 16u);
            tileSecond = float2(asfloat(ts.x), asfloat(ts.y));
            nrmStrSecond = (asfloat(ts.z) > 0.0001f) ? asfloat(ts.z) : 1.0f;
        }
    }

    // Resolve the two "0 = derive it" tiles from roads.json, V first (U may be square to V):
    //   tile across = 0 -> fit the carriageway (one repeat kerb to kerb, any lane count)
    //   tile along  = 0 -> square tiles at whatever the across axis resolved to
    //
    // Both surfaces fit THIS road's width: the joint is a line a fraction of a metre wide, so the
    // crossing type is sampled in the own road's frame there and its own width would only add a
    // mismatch to something nobody can see.
    float roadWidthM = roadHalfW * 2.0f;
    if (tileMain.y   <= 0.01f) tileMain.y   = roadWidthM;
    if (tileMain.x   <= 0.01f) tileMain.x   = tileMain.y;
    if (tileSecond.y <= 0.01f) tileSecond.y = roadWidthM;
    if (tileSecond.x <= 0.01f) tileSecond.x = tileSecond.y;

    // uv.x = across the road (the SDF lateral), uv.y = along it (the baked arc length).
    float2 uvLo   = float2(latM  / tileMain.y, arcM  / tileMain.x);
    float2 uvLoDx = float2(dLatX / tileMain.y, dArcX / tileMain.x);
    float2 uvLoDy = float2(dLatY / tileMain.y, dArcY / tileMain.x);

    // -------------------------------------------------------------------------
    // 3d-pre. PARALLAX OCCLUSION MAPPING — the displacement map's ONLY real consumer.
    //
    // Runs BEFORE any material fetch so one UV offset shifts albedo, normal, surface and the lane
    // markings together; a per-map offset would slide the paint off the asphalt it sits in.
    // Requires the TBN, which is why it lives after section 3c and not with the rest of the UV
    // setup. Depth = GetParallaxOcclusionMapping() (Graphics Settings "road_parallax", pushed live
    // by RoadSDFSystem::Update) times the coverage type's own scale from roads.json.
    //
    // Two guards carried over from the archived implementation, both load-bearing:
    //   * the gradients handed to the march are the ANALYTIC ones (metres / tile), never
    //     ddx(frac(uv)) — a frac seam inside one 2x2 quad picks the coarsest mip and paints a line
    //     of mush along every tile boundary;
    //   * it fades out with distance (150 -> 400 m) so the far field and the near field never
    //     disagree about where the surface is, and so the 32-step loop is not paid for at the
    //     horizon where it cannot be seen.
    // -------------------------------------------------------------------------
    {
        float pomScale = (float)material.GetParallaxOcclusionMapping() * dispScaleMain;
        int   pomDisp  = (mapsMain.w >= 0)
                       ? mapsMain.w
                       : (material.textures[DISPLACEMENTMAP].IsValid()
                            ? (int)material.textures[DISPLACEMENTMAP].texture_descriptor : -1);
        [branch]
        if (pomScale > 0.0001f && pomDisp >= 0 && debugMode != ROAD_DEBUG_WIREFRAME)
        {
            float camDist = length(GetCamera().position - worldPos);
            float pomFade = 1.0f - saturate((camDist - 150.0f) / 250.0f);
            [branch]
            if (pomFade > 0.001f)
            {
                float3 Vw  = normalize(GetCamera().position - worldPos);
                float3 Vts = float3(dot(Vw, T), dot(Vw, B), dot(Vw, N_geom));
                float2 off = RoadPOM(bindless_textures[descriptor_index(pomDisp)],
                                     uvLo, uvLoDx, uvLoDy, Vts, pomScale * pomFade, 24u);
                uvLo += off;
                // The lane markings ride the same metric frame, so shift the METRES too and every
                // downstream user (markings, checker, debug UV views) inherits the offset.
                latM += off.x * tileMain.y;
                arcM += off.y * tileMain.x;
            }
        }
    }

    float3 albMain, ntsMain; float4 srfMain; float hMain;
    SampleRoadCoverage(mapsMain.x, mapsMain.y, mapsMain.z, mapsMain.w,
                       uvLo, uvLoDx, uvLoDy, RoadSlotColour(slotMain), nrmStrMain,
                       albMain, ntsMain, srfMain, hMain);

    float3 albSecond = albMain, ntsSecond = ntsMain; float4 srfSecond = srfMain; float hSecond = hMain;
    [branch]
    if (wSecond > 0.002f && texSecond != texMain)
    {
        float2 uvHi   = float2(latM  / tileSecond.y, arcM  / tileSecond.x);
        float2 uvHiDx = float2(dLatX / tileSecond.y, dArcX / tileSecond.x);
        float2 uvHiDy = float2(dLatY / tileSecond.y, dArcY / tileSecond.x);
        SampleRoadCoverage(mapsSecond.x, mapsSecond.y, mapsSecond.z, mapsSecond.w,
                           uvHi, uvHiDx, uvHiDy, RoadSlotColour(slotSecond), nrmStrSecond,
                           albSecond, ntsSecond, srfSecond, hSecond);
    }

    // HEIGHT-WEIGHTED JOINT — this is what the displacement map is for here (not parallax).
    // A plain lerp dissolves one surface into the other and both go soft in the middle; weighting
    // by the two materials' own relief makes the gravel sit in the low spots of the asphalt and
    // the joint interlock the way real surfaces meet. The formula is SYMMETRIC in its two
    // arguments, which matters more than the look: the canonical pair swaps roles at wJoint = 0.5
    // and a symmetric blend evaluates identically on both sides of that swap, so it stays
    // invisible — the property four earlier rounds of this joint were built around.
    const float kJointDepth = 0.20f;   // 0 = hard interlock, 1 = plain crossfade
    float wMainRaw = 1.0f - wSecond;
    float maxHW    = max(hMain + wMainRaw, hSecond + wSecond) - kJointDepth;
    float bMain    = max(hMain   + wMainRaw - maxHW, 0.0f);
    float bSecond  = max(hSecond + wSecond  - maxHW, 0.0f);
    float wBlend   = bSecond / max(bMain + bSecond, 1e-5f);

    float3 albedo   = lerp(albMain, albSecond, wBlend);
    float3 normalTS = normalize(lerp(ntsMain, ntsSecond, wBlend));
    float4 surfaceS = lerp(srfMain, srfSecond, wBlend);

    // -------------------------------------------------------------------------
    // 3d-bis. LANE MARKINGS — the OCCLUSIONMAP slot, composited on top of the coverage material.
    //
    // The texture is loaded into OCCLUSIONMAP by RoadSDFChunk::ApplyRoadTextures from
    // roads.json ("global.roadmark_albedo"); its ALPHA is where a stripe exists and its RGB is the
    // paint colour. Restored 2026-09-09 after the surface rebuild, with the same three rules the
    // pre-rebuild shader used — only re-expressed in the ribbon's metric frame:
    //
    //   ACROSS: one tile per LANE (laneCount tiles over the carriageway), so a stripe stays put
    //           when a road gains lanes instead of stretching with the width.
    //   ALONG:  the road's textureScale (userdata.y), normalised by the per-lane width exactly as
    //           the bake's U1 was — so the dash length is unchanged from before the rebuild.
    //   WHERE:  never on a building apron (a yard has no lanes to mark, and its lane count is
    //           chosen for tiling, so the stripes would repeat across it a dozen times), faded out
    //           before the kerb, and suppressed inside a crossing — a junction is bare asphalt,
    //           and painting lane dashes through it is the one thing that instantly reads as wrong.
    //
    // Gradients come from the SAME unwrapped metric axes as the coverage material (never from the
    // frac'd UV): a frac() seam otherwise jumps by a whole tile inside one 2x2 quad and the
    // hardware picks the coarsest mip for that pixel — a line of mush along every tile boundary.
    // -------------------------------------------------------------------------
    [branch]
    if (material.textures[OCCLUSIONMAP].IsValid() && !isApron)
    {
        float texScale = asfloat(material.userdata.y);
        if (texScale < 0.001f) texScale = 1.0f;

        float lanes    = max((float)laneCount, 1.0f);
        float invWidth = 1.0f / max(roadWidthM, 0.001f);

        // 0 on the centreline, 1 at the kerb — markings stop before the edge of the carriageway.
        float edgeDistN = abs(latM - roadHalfW) * (1.0f / max(roadHalfW, 0.001f));
        // The crossing body: d2 = d1 + roadGap is the second nearest ROAD, so < 0 means this
        // ground is inside two roads at once, which is the intersection itself.
        float jbZone    = 1.0f - smoothstep(-1.0f, 0.0f, d1 + roadGap);
        float laneMask  = (1.0f - smoothstep(0.76f, 0.84f, edgeDistN)) * (1.0f - jbZone);

        [branch]
        if (laneMask > 0.01f)
        {
            float2 markUV = float2(frac(latM * invWidth * lanes),
                                   frac(arcM * texScale * lanes * invWidth));
            float2 markDx = float2(dLatX * invWidth * lanes, dArcX * texScale * lanes * invWidth);
            float2 markDy = float2(dLatY * invWidth * lanes, dArcY * texScale * lanes * invWidth);

            float4 markSample = (float4)material.textures[OCCLUSIONMAP].SampleGrad(
                sampler_objectshader, float4(markUV, 0, 0),
                float4(markDx, 0, 0), float4(markDy, 0, 0));

            float markW = saturate(markSample.a * laneMask);
            albedo      = lerp(albedo, markSample.rgb, markW);
            // Fresh paint is smoother than the surface under it; surfaceS.g is the roughness
            // channel and the material multiplier on it is 1, so this lands as-is.
            surfaceS.g  = lerp(surfaceS.g, 0.45f, markW);
        }
    }

    // -------------------------------------------------------------------------
    // 3e. TEXEL-DENSITY CHECKER (Texel Density debug panel).
    //
    // The cell size in TEXELS rides in the debug-mode id itself (ROAD_DEBUG_CHECKER_BASE + cells)
    // because all four userdata slots are taken. One cell therefore always stands for the same
    // amount of texture, so its on-screen size IS the texel density and roads can be compared
    // against terrain, buildings and snow directly — which only works because all four surfaces
    // agree on the cell size, the two albedo values and the shading inputs (AO 1, roughness 0.9,
    // metalness 0, geometric normal). See texelChecker.hlsli.
    //
    // The position is taken from the UNWRAPPED road UV times the albedo's real resolution, so the
    // grid follows the road's own tiling — including "fit the carriageway" types, whose density
    // genuinely changes with the road's width.
    [branch]
    if (debugMode >= ROAD_DEBUG_CHECKER_BASE)
    {
        float cellTexels = max((float)(debugMode - ROAD_DEBUG_CHECKER_BASE), 1.0f);
        float2 texDim    = float2(1024.0f, 1024.0f);   // only used if the type has no albedo
        [branch]
        if (mapsMain.x >= 0)
        {
            uint tw, th;
            bindless_textures[descriptor_index(mapsMain.x)].GetDimensions(tw, th);
            texDim = float2(max((float)tw, 1.0f), max((float)th, 1.0f));
        }
        albedo   = CheckerAlbedo(uvLo * texDim / cellTexels);
        normalTS = float3(0.0f, 0.0f, 1.0f);
        surfaceS = float4(1.0f, 0.9f, 0.0f, 1.0f);
    }

    float3 N_surface = normalize(mul(normalTS * float3((float)material.GetNormalMapStrength(),
                                                       (float)material.GetNormalMapStrength(),
                                                       1.0f), TBN));
    float  ao        = surfaceS.r;
    float  roughness = saturate(surfaceS.g * (float)material.GetRoughness());
    float  metalness = saturate(surfaceS.b * (float)material.GetMetalness());

    // =========================================================================
    // 4. DEBUG MODES — one per INPUT of the material, plus the coverage field, the frame and the
    //    mesh. Ids are contiguous, 0..11 (see ShaderInterop_RoadSDF.h).
    //
    //    EVERY VIEW BELOW GOES THROUGH RoadDebugDisplay(), which inverts exposure + the active tone
    //    curve + the sRGB encode. Without it a value of 0.72 landed on screen as ~0.94 and every
    //    map read "bright and washed out" — a property of the display chain, not of the texture.
    //    With it, a colour picker on the screen reads the sampled number itself.
    // =========================================================================

    // Mode 11: WIREFRAME. The rasteriser is already in wireframe fill (a second PSO — see
    // RoadSDFRenderer::SetWireframe), so this only has to paint the edges a flat, readable colour
    // and force alpha to 1; the coverage discard was skipped above so the overhang triangles that
    // carry the fade / apron / fillet are in the picture too. Cyan on the carriageway, amber on
    // the overhang, so the polygon budget spent OUTSIDE the road is immediately obvious.
    [branch]
    if (debugMode == ROAD_DEBUG_WIREFRAME)
    {
        float3 wc = (dOwn <= 0.0f) ? float3(0.15f, 1.0f, 1.0f) : float3(1.0f, 0.62f, 0.10f);
        return saturateMediump(float4(RoadDebugDisplay(wc, dbgExposure, dbgTonemap), 1.0f));
    }

    // Mode 1: raw albedo, no lighting — the texture as it is sampled, lane markings included,
    // with nothing shading it. Flat colour = this coverage type has no albedo map.
    [branch]
    if (debugMode == ROAD_DEBUG_ALBEDO)
        return saturateMediump(float4(RoadDebugDisplay(albedo, dbgExposure, dbgTonemap), roadCoverage));

    // Mode 2: the DISPLACEMENT (height) map alone, greyscale. Since 2026-09-09 this map really
    // does something (it drives the POM march in section 3d-pre), so a flat mid-grey road here now
    // means either "this type has no displacement map" or "road_parallax is 0" — the first is
    // visible here, the second in the BuildRoadTypeTextureBuffer / Update log.
    [branch]
    if (debugMode == ROAD_DEBUG_DISPLACEMENT)
    {
        float h = saturate(lerp(hMain, hSecond, wBlend));
        return saturateMediump(float4(RoadDebugDisplay(h.xxx, dbgExposure, dbgTonemap), roadCoverage));
    }

    // Mode 3: the TANGENT-SPACE normal — i.e. the normal map itself, in the same encoding the DDS
    // is stored in, so it can be compared side by side with the file. It used to return the WORLD
    // space shading normal, which on a flat road is ~(0,1,0) for every pixel and therefore showed
    // a uniform pale green whatever the map contained — while the legend promised "flat lilac =
    // no normal map", a statement that is only true of tangent space. Flat lilac (0.5,0.5,1) now
    // genuinely means no map (or normal_strength = 0); the visible contrast IS the map's amplitude.
    [branch]
    if (debugMode == ROAD_DEBUG_NORMAL)
        return saturateMediump(float4(RoadDebugDisplay(normalTS * 0.5f + 0.5f, dbgExposure, dbgTonemap),
                                      roadCoverage));

    // Mode 4: the SURFACE map raw, before the material's own multipliers: R = AO, G = roughness,
    // B = metalness. A type with no surface map reads as the fallback constant, and a road that
    // looks wrongly shiny or wrongly matte is diagnosed here rather than in the lit image.
    [branch]
    if (debugMode == ROAD_DEBUG_SURFACE)
        return saturateMediump(float4(RoadDebugDisplay(surfaceS.rgb, dbgExposure, dbgTonemap),
                                      roadCoverage));

    // Modes 8/9/10: the same surface map, ONE CHANNEL AT A TIME, greyscale. Mode 4 answers "is a
    // channel empty"; a mixture of three numbers cannot answer "is this value right". A grey ramp
    // can — and with the display calibration above, the grey a picker reports IS the number.
    //   8  AO         — R. 1 = unoccluded. Dark patches are baked crevices.
    //   9  ROUGHNESS  — G, AFTER material.GetRoughness() (1 for roads, so this is the map itself).
    //   10 METALNESS  — B. A road surface must be BLACK here; any grey is bad art or a wrong slot.
    [branch]
    if (debugMode == ROAD_DEBUG_AO)
        return saturateMediump(float4(RoadDebugDisplay(ao.xxx, dbgExposure, dbgTonemap), roadCoverage));
    [branch]
    if (debugMode == ROAD_DEBUG_ROUGHNESS)
        return saturateMediump(float4(RoadDebugDisplay(roughness.xxx, dbgExposure, dbgTonemap), roadCoverage));
    [branch]
    if (debugMode == ROAD_DEBUG_METALNESS)
        return saturateMediump(float4(RoadDebugDisplay(metalness.xxx, dbgExposure, dbgTonemap), roadCoverage));

    // Mode 6: the LATERAL axis as a band pattern — the fastest way to see a coordinate defect,
    // because a hard-edged band shows it long before a noise texture does. What it must show:
    // bands marching across the whole carriageway in ONE direction, with NO mirror line and no
    // doubled band down the middle (that is the centreline check), and a clean STEP at a junction
    // rather than a smear.
    [branch]
    if (debugMode == ROAD_DEBUG_UV_LATERAL)
    {
        float xs   = latM / ROAD_TYPE_STRIPE_METERS;
        float wx   = fwidth(xs);
        float tri  = abs(frac(xs) - 0.5f) * 2.0f;
        float aa   = clamp(wx, 0.02f, 0.5f);
        float band = smoothstep(0.5f - aa, 0.5f + aa, tri);
        float fade = 1.0f - smoothstep(0.30f, 0.80f, wx);
        float g    = lerp(0.5f, band, fade);
        return saturateMediump(float4(RoadDebugDisplay(g.xxx, dbgExposure, dbgTonemap), roadCoverage));
    }

    // Mode 7: the texture UV itself — R = frac(across), G = frac(along), B = 0. Both must be
    // clean ramps; a black/white hash in G at a junction is the arc-length handover (expected,
    // and the reason the mip blurs there), a hash in R anywhere is a lateral regression.
    [branch]
    if (debugMode == ROAD_DEBUG_UV_TILE)
        return saturateMediump(float4(RoadDebugDisplay(float3(frac(uvLo.x), frac(uvLo.y), 0.0f),
                                                       dbgExposure, dbgTonemap), roadCoverage));

    // Mode 5: SDF distance — GREEN at the edge, BLUE deep inside, RED outside. It shows the
    // coverage field the whole surface layer is built on. NOTE it paints the SMOOTHED union
    // (dSmooth), i.e. the field the coverage actually uses since the junction fillet went in, so
    // the rounded corner of a crossing is visible here as well as on the lit road.
    [branch]
    if (debugMode == ROAD_DEBUG_SDF)
    {
        float3 sv = (dSmooth < 0.0f)
                  ? lerp(float3(0, 1, 0), float3(0, 0, 1), saturate(-dSmooth / 8.0f))
                  : lerp(float3(0, 1, 0), float3(1, 0, 0), saturate( dSmooth / 8.0f));
        return saturateMediump(float4(RoadDebugDisplay(sv, dbgExposure, dbgTonemap), roadCoverage));
    }

    // =========================================================================
    // 5. ENGINE LIGHTING — TiledLighting (cascade shadows, all scene lights).
    //    Same path as standard opaque objects. ForwardLighting is wrong here: it requires
    //    ForwardEntityMaskCB, which is only bound for envmap/voxelize passes.
    // =========================================================================
    ShaderCamera camera = GetCamera();

    Surface surface;
    surface.init();
    surface.P           = worldPos;
    surface.N           = N_surface;
    surface.V           = normalize(camera.position - worldPos);
    surface.pixel       = (min16uint2)input.pos.xy;
    surface.screenUV    = input.pos.xy * camera.internal_resolution_rcp;
    surface.baseColor   = half4((half3)albedo, (half)roadCoverage);
    surface.albedo      = (half3)albedo;
    surface.f0          = lerp((half3)0.04f, (half3)albedo, (half)metalness);
    surface.roughness   = (half)roughness;
    surface.occlusion   = (half)ao;
    surface.opacity     = (half)roadCoverage;
    surface.facenormal  = (half3)N_geom;
    surface.update(); // computes NdotV, R, F

    float2 ScreenCoord = surface.screenUV;

    // SSAO at FULL strength. The road sits flush on the terrain, whose depth is injected into all
    // mips of rtLinearDepth by the terrain Z-prepass + TerrainDepth_Patch BEFORE RenderAO, so the
    // AO sampled at road pixels is genuine ground occlusion.
    [branch]
    if (camera.texture_ao_index >= 0)
    {
        half screenAO = bindless_textures_half4[descriptor_index(camera.texture_ao_index)]
                        .SampleLevel(sampler_linear_clamp, ScreenCoord, 0).r;
        surface.occlusion *= screenAO;
    }

    // Sky ambient captured BEFORE TiledLighting so it can be restored as a floor afterwards
    // (mirrors terrainCDLOD_PS). With VXGI enabled TiledLighting REPLACES indirect.diffuse with the
    // screen-space VXGI buffer, which is ~0 for shadowed/under-building ground → black road.
    half3 skyAmbient = GetAmbient(N_surface);

    Lighting lighting;
    lighting.create(0, 0, skyAmbient, 0);

    TiledLighting(surface, lighting, GetFlatTileIndex(surface.pixel));

    // Sky-ambient floor: GI may only ADD bounce, never darken below the open-sky skylight.
    lighting.indirect.diffuse = max(lighting.indirect.diffuse, skyAmbient);

    // Roads sit on top of terrain and catch too much direct light — attenuate slightly.
    static const half kRoadDirectScale = 0.6h;
    lighting.direct.diffuse  *= kRoadDirectScale;
    lighting.direct.specular *= kRoadDirectScale;

    // CAST-SHADOW LIFT — make the terrain's cast shadow PALER, matching terrainCDLOD_PS.
    // TiledLighting already multiplied the sun by the cascade shadow, so a shadowed road keeps only
    // skyAmbient → near-black next to the soft-grey terrain beside it. Re-sample the directional
    // cascade and add back a fraction of the BLOCKED sun only where in shadow and facing the sun.
    // Added AFTER kRoadDirectScale and scaled by it, so a shadowed pixel is always darker than lit.
    const float kRoadCastShadowLift = 0.35f;
    {
        half NdotL = (half)saturate(dot(surface.N, (float3)GetSunDirection()));
        [branch]
        if (NdotL > 0.0h)
        {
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
            lighting.direct.diffuse += GetSunColor() * NdotL
                                     * (half)((1.0f - shadowTerm) * kRoadCastShadowLift) * kRoadDirectScale;
        }
    }

    // SSR — screen-space reflections into indirect specular
    [branch]
    if (camera.texture_ssr_index >= 0)
    {
        half4 ssr = bindless_textures_half4[descriptor_index(camera.texture_ssr_index)]
                    .SampleLevel(sampler_linear_clamp, ScreenCoord, 0);
        lighting.indirect.specular = lerp(lighting.indirect.specular, ssr.rgb * surface.F, ssr.a);
    }

    // SSGI — contributes via surface.ssgi in ApplyLighting
    [branch]
    if (camera.texture_ssgi_index >= 0)
    {
        surface.ssgi = bindless_textures_half4[descriptor_index(camera.texture_ssgi_index)]
                       .SampleLevel(sampler_linear_clamp, ScreenCoord, 0).rgb;
    }

    half4 color = half4((half3)albedo, (half)roadCoverage);
    ApplyLighting(surface, lighting, color);

    // =========================================================================
    // 6. FOG + OUTPUT
    // =========================================================================
    float dist = length(worldPos - GetCamera().position);
    ApplyFog(dist, surface.V, color);

    color.a = (half)roadCoverage;

    return saturateMediump(color);
}
