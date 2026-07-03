// =============================================================================
// roadSDF_renderPS.hlsl
// Pixel Stage: Road SDF surface rendering — layered intersection blending
//
// CHANGES: Replaced manual PBR with engine's Surface + ForwardLighting pipeline
//          Roads now properly receive cascade shadows and all scene lights.
//          Removed hardcoded debugMode. Added fog support.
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
//   EMISSIVEMAP    (5) = World-space asphalt base texture (worldUV = worldPos.xz * 0.05)
//   OCCLUSIONMAP   (6) = Road marking texture (RGBA) — tiled with per-traffic-lane UV
//   TRANSMISSIONMAP(7) = (reserved)
// =============================================================================

// The road's custom-shader PSO only registers RENDERPASS_MAIN (RoadSDFRenderer::Initialize) — it
// never draws into the Z-prepass / primitiveID visibility buffer (same gap already worked around
// below for SSAO/SSGI: "rtLinearDepth lacks it"). Screen-space contact shadows ray-march that same
// prepass depth, so once "Contact Shadows" is enabled (GraphicsConfig::contact_shadows) the road
// inherited a depth-mismatch artifact from objectHF.hlsli's SHADOW_MASK_ENABLED: bright/dark halo
// rings exactly at nearby object silhouettes (cars/buildings/bridge pillars), looking like inverted
// self-shadowing. Cascade shadow receiving (section 9's TiledLighting + manual lift) doesn't depend
// on the prepass and is unaffected — only the screen-space contact term is opted out here.
#define DISABLE_CONTACT_SHADOW
#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"
#include "ShaderInterop_RoadSDF.h"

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

void DecodeHeightType(float packedG, out float outHeight, out uint outType)
{
    float intG  = floor(packedG);
    float fracG = packedG - intG;
    // roadType is encoded as roadType*0.01; the fracH*0.001 term only adds <0.001, so the
    // "true" type lies in fracG*100 ∈ [type, type+0.1). On elevated/sloped meshes the float32
    // rounding of (intH + type*0.01) can push fracG*100 a hair BELOW an integer, and a bare
    // floor() then decodes type-1 — a road type with no per-type texture → BASECOLORMAP
    // (the random yellow squares on inclined SDF roads). Rounding to nearest tolerates ±0.5 of
    // noise and is still exact (the fracH contribution <0.1 never reaches the next type).
    outType     = (uint)clamp(floor(fracG * 100.0f + 0.5f), 0.0f, (float)(ROAD_TYPE_COUNT - 1u));
    float fracH = (fracG - (float)outType * 0.01f) * 1000.0f;
    outHeight   = intG + fracH;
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
    uint  laneCount = (uint)clamp(floor(sdfPacked.a * 0.1f), 1.0f, 12.0f);
    float V1        = saturate(sdfSample.a - (float)laneCount * 10.0f);

    float roadHeight1;
    uint  roadType;
    DecodeHeightType(sdfPacked.g, roadHeight1, roadType); // POINT sample: no cross-texel type bleed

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

    [branch]
    if (d1 > edgeAA * 2.0f)
        discard;

    // =========================================================================
    // 3. CURB HEIGHT OFFSET
    // =========================================================================

    const float curbHeightVal = 0.15f;
    // abs(V1-0.5)*2 > 0.76: in curb/sidewalk zone — lift by curbHeight (edgeDist defined below in section 7)
    float displacedHeight = (abs(V1 - 0.5f) * 2.0f > 0.76f) ? roadHeight1 + curbHeightVal : roadHeight1;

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

    float3 worldPos = input.GetPos3D();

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

    // V1 spans [0..1] across full road width; U1 = arcLength / perLaneWidth.
    // For 1:1 texel density V must advance at the same world-space rate as U:
    //   V1 * laneCount = signedLat / perLaneWidth  (one tile per lane-width, like U).
    // texScale applied to both axes keeps square tiles at any scale setting.
    float2 roadUV1 = float2(frac(V1 * (float)laneCount * texScale), frac(U1 * texScale));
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
    // 6b. JUNCTION BLEND (jb) — DIRECTIONAL SDF patch
    //
    // The per-segment UV (U1 = arc-length, V1 = lateral) is C0 only WITHIN one road, so at
    // real junctions (3+ roads) the nearest-segment assignment flips between texels and the
    // UV swirls. The CS bakes a disk (jb 0..1) around every junction node into outputSDF2.R,
    // plus a ROAD-ALIGNED coordinate (G = along-road m, B = across-road m) anchored at the
    // node. Inside the disk we crossfade asphalt to a tiling driven by THAT coordinate, so
    // the grain runs ALONG the road through the crossing (a directional patch, not a planar
    // world-space stamp), drop lane markings, and force flat asphalt zoning. (Slice-0 only.)
    // =========================================================================
    float  jb     = 0.0f;
    float2 jUV    = float2(0.0f, 0.0f); // road-aligned junction coordinate (along, across) in metres
    [branch]
    if (junctionTexIdx >= 0 && sliceIdx == 0)
    {
        Texture2D<float4> junctionTex = bindless_textures[descriptor_index(junctionTexIdx)];
        float4 js = junctionTex.SampleLevel(sampler_linear_clamp, saturate(sdfUV), 0);
        jb  = saturate(js.r);
        jUV = js.gb;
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

    // Junction disk: V1 is the swirling per-segment value here → force flat asphalt
    // (no curb/sidewalk through a crossing — also matches real intersections).
    curbMask     *= (1.0f - jb);
    sidewalkMask *= (1.0f - jb);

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
    float laneMask = 1.0f - smoothstep(0.76f, 0.84f, edgeDist);

    // =========================================================================
    // 8. PBR MATERIAL SAMPLING — per-type bindless textures
    //
    // userdata.w = SRV index of road-type texture buffer (ByteAddressBuffer).
    // Buffer layout: 7 entries × 16 bytes, each = {albedoIdx, normalIdx, surfaceIdx, pad}.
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

    [branch]
    if (roadTypeBufferIdx >= 0)
    {
        ByteAddressBuffer roadTypeBuf = bindless_buffers[descriptor_index(roadTypeBufferIdx)];
        // 16 bytes per entry: int albedoIdx, int normalIdx, int surfaceIdx, int pad
        uint4 entry = roadTypeBuf.Load4(roadType * 16u);
        perTypeAlbedoIdx  = (int)entry.x;
        perTypeNormalIdx  = (int)entry.y;
        perTypeSurfaceIdx = (int)entry.z;
    }

    // --- Albedo ---
    [branch]
    if (perTypeAlbedoIdx >= 0)
    {
        // Per-type buffer path: separate texture per road type
        Texture2D<float4> albedoTex = bindless_textures[descriptor_index(perTypeAlbedoIdx)];
        float3 sampled = albedoTex.Sample(sampler_objectshader, float4(roadUV1, 0, 0)).rgb;
        // Junction disk: crossfade to a DIRECTIONAL patch — asphalt tiled by the baked
        // road-aligned coordinate (jUV = along/across in metres) so the grain runs ALONG the
        // road through the crossing instead of swirling. jUV is smooth within an arm (no frac),
        // so plain Sample mips cleanly; only the thin medial seam between arms blurs slightly.
        [branch]
        if (jb > 0.01f)
        {
            float2 dirUV = jUV * texScale * 0.3f; // same density as the old crossfade, road-aligned
            float3 ws = albedoTex.Sample(sampler_objectshader, float4(dirUV, 0, 0)).rgb;
            sampled   = lerp(sampled, ws, jb);
        }
        albedo = sampled                                  * asphaltMask
               + sampled * float3(0.75f, 0.72f, 0.70f)   * curbMask
               + sampled * float3(1.12f, 1.10f, 1.06f)   * sidewalkMask;
    }
    else if (material.textures[BASECOLORMAP].IsValid())
    {
        // Fallback: BASECOLORMAP loaded by ApplyRoadTextures() — used when per-type buffer isn't ready yet
        float3 sampled = (float3)material.textures[BASECOLORMAP].Sample(
            sampler_objectshader, float4(roadUV1, 0, 0)).rgb;
        // Junction disk: crossfade to the DIRECTIONAL patch (road-aligned jUV tiling).
        [branch]
        if (jb > 0.01f)
        {
            float2 dirUV = jUV * texScale;
            float3 ws = (float3)material.textures[BASECOLORMAP].Sample(
                sampler_objectshader, float4(dirUV, 0, 0)).rgb;
            sampled   = lerp(sampled, ws, jb);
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
        float4 ns  = normalTex.Sample(sampler_objectshader, float4(roadUV1, 0, 0));
        float3 Nts;
        Nts.xy = ns.rg * 2.0f - 1.0f;
        Nts.z  = sqrt(saturate(1.0f - dot(Nts.xy, Nts.xy)));
        Nts.xy *= (float)material.GetNormalMapStrength();
        N_surface = normalize(mul(normalize(Nts), TBN));
    }
    // else: N_surface stays as N_geom (flat)

    // Junction disk: TBN is garbage where UV swirls → fall back to flat geom normal.
    N_surface = normalize(lerp(N_surface, N_geom, jb));

    // --- Surface map (AO, roughness, metalness) ---
    [branch]
    if (perTypeSurfaceIdx >= 0)
    {
        // Per-type surface map
        Texture2D<float4> surfTex = bindless_textures[descriptor_index(perTypeSurfaceIdx)];
        float4 s  = surfTex.Sample(sampler_objectshader, float4(roadUV1, 0, 0));
        ao        = s.r;
        roughness = s.g * (float)material.GetRoughness();
        metalness = s.b * (float)material.GetMetalness();
        roughness = lerp(roughness, min(roughness + 0.10f, 1.0f), curbMask);
        roughness = lerp(roughness, min(roughness + 0.05f, 1.0f), sidewalkMask);
    }
    else if (material.textures[SURFACEMAP].IsValid())
    {
        // Fallback: SURFACEMAP loaded by ApplyRoadTextures — ao from texture prevents road from being too bright vs terrain
        float4 s  = (float4)material.textures[SURFACEMAP].Sample(sampler_objectshader, float4(roadUV1, 0, 0));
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
    // Sampled with laneUV = float2(frac(markV), frac(markU*texScale)),
    // identical method to how the asphalt texture uses roadUV1 = float2(frac(V1), frac(U1*texScale)).
    // Alpha channel controls where the marking is visible; RGB is the marking colour.
    [branch]
    if (material.textures[OCCLUSIONMAP].IsValid() && laneMask > 0.01f)
    {
        float4 markSample  = material.textures[OCCLUSIONMAP].Sample(
            sampler_objectshader, float4(laneUV, 0, 0));
        float  blendWeight = markSample.a * laneMask * (1.0f - jb); // no lane stripes across junctions
        albedo    = lerp(albedo,    markSample.rgb, blendWeight);
        roughness = lerp(roughness, 0.45f,          blendWeight);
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

    // Mode 17: per-lane UV tile — R=frac(V1*laneCount), G=frac(U1*texScale)
    // Should show exactly laneCount tiles laterally and texScale tiles per lane-width longitudinally
    [branch]
    if (debugMode == ROAD_DEBUG_UV_LANE_TILE)
    {
        // Show the EFFECTIVE per-lane UV: inside the junction disk (jb) the swirling
        // per-segment tile is replaced by the DIRECTIONAL road-aligned tile (jUV) actually
        // used for asphalt — so a clean junction reads as a clean grid aligned to the road.
        float2 tile = (jb > 0.5f)
                    ? frac(jUV * texScale)
                    : float2(frac(V1 * (float)laneCount), frac(U1 * texScale));
        return saturateMediump(float4(tile.x, tile.y, jb, roadMask)); // B = junction blend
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
    surface.baseColor   = half4((half3)albedo, (half)roadMask);
    surface.albedo      = (half3)albedo;
    surface.f0          = lerp((half3)0.04f, (half3)albedo, (half)metalness);
    surface.roughness   = (half)roughness;
    surface.occlusion   = (half)ao;
    surface.opacity     = (half)roadMask;
    surface.facenormal  = (half3)N_geom;
    surface.update(); // computes NdotV, R, F

    float2 ScreenCoord = surface.screenUV;

    // SSAO — multiply texture AO by screen-space AO, same as standard objectHF pipeline.
    // FLOORED like terrainCDLOD_PS: the road is a custom-shader object NOT in the primitiveID
    // visibility buffer, so rtLinearDepth (what SSAO/HBAO read) lacks it → the sampled AO is the
    // building-silhouette halo over "background", not real ground occlusion. At full strength it
    // crushes the road's ambient to black inside a cast shadow. Floor it so the bogus AO can only
    // softly dim, never blacken. Texture/baked AO (surface map .r, applied above) is unaffected.
    [branch]
    if (camera.texture_ao_index >= 0)
    {
        const half kRoadAOFloor = 0.75h;
        half screenAO = bindless_textures_half4[descriptor_index(camera.texture_ao_index)]
                        .SampleLevel(sampler_linear_clamp, ScreenCoord, 0).r;
        surface.occlusion *= max(screenAO, kRoadAOFloor);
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
    // is not attenuated. (Constant for now; can be driven by terrain_cast_shadow_lift via RoadSDFCB.)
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

    half4 color = half4((half3)albedo, (half)roadMask);
    ApplyLighting(surface, lighting, color);

    // =========================================================================
    // 10. EDGE DARKENING + CURB FACE SHADOW
    // =========================================================================

    color.rgb *= (half)(0.92f + smoothstep(0.0f, 0.5f, -d1) * 0.08f);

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

    color.a = (half)roadMask;

    [branch]
    if (color.a < 0.01h)
        discard;

    return saturateMediump(color);
}
