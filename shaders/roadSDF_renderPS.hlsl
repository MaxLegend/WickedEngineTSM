// =============================================================================
// roadSDF_renderPS.hlsl
// Pixel Stage: Road SDF surface rendering — layered intersection blending
//
// SDF DATA: two bindless textures via material.userdata:
//   userdata.x (int)          = primary SDF texture index
//                               R=d1, G=packedHeightType1, B=U1, A=V1
//   userdata.z (int)          = secondary SDF texture index
//                               R=d2, G=packedHeightType2, B=U2, A=V2
//   userdata.y (asfloat float)= textureScale  (tiles per road-width; 1.0 = square)
//
// MATERIAL SLOT LAYOUT:
//   BASECOLORMAP   (0) = Road albedo      (BC1/BC7)
//   NORMALMAP      (1) = Road normal map  (BC5 RG tangent-space)
//   SURFACEMAP     (2) = PBR surface      (R=AO, G=roughness, B=metalness)
//   DISPLACEMENTMAP(3) = reserved
//
// UV TILING:
//   U and V are both road-width-normalized in the CS (1 UV = 1 road-width).
//   texScale multiplies U in the PS: texScale=1 → square tiles (default).
//   V is always saturated to [0..1] — no tiling across the road width.
//   U tiles with frac() to ensure uniform repeats regardless of road length.
//
// LAYERED BLENDING (5-step):
//   Step 1 — sample primary (d1/UV1) and secondary (d2/UV2) SDF textures
//   Step 2 — base asphalt in world-space XZ (seam-free, shown at intersections)
//   Step 3 — W1 = smoothstep weight: 1 when road1 dominates, 0 when road2 does
//   Step 4 — road detail: lerp(detail_road2, detail_road1, W1)
//   Step 5 — Mint fades markings → clean world asphalt where d1 ≈ d2
// =============================================================================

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
    outType     = (uint)clamp(floor(fracG * 100.0f), 0.0f, 4.0f);
    float fracH = (fracG - (float)outType * 0.01f) * 1000.0f;
    outHeight   = intG + fracH;
}

// =============================================================================
// GGX NDF + Schlick-Smith visibility
// =============================================================================

float GGXSpecular(float3 N, float3 H, float NdotV, float roughness)
{
    float alpha  = roughness * roughness;
    float alpha2 = alpha * alpha;
    float NdotH  = saturate(dot(N, H));

    float denom = NdotH * NdotH * (alpha2 - 1.0f) + 1.0f;
    float D     = alpha2 / (3.14159265f * denom * denom + 1e-7f);

    float k = alpha * 0.5f;
    float G = NdotV / (NdotV * (1.0f - k) + k + 1e-7f);

    return D * G;
}

float3 FresnelSchlick(float cosTheta, float3 F0)
{
    return F0 + (1.0f - F0) * pow(saturate(1.0f - cosTheta), 5.0f);
}

// =============================================================================
// Main pixel shader
// =============================================================================

//[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();
    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    int sdfTexIdx      = (int)material.userdata.x;
    int sdfBlendTexIdx = (int)material.userdata.z;

    // =========================================================================
    // 1. SAMPLE PRIMARY SDF — d1, U1, V1, height1, type1
    // =========================================================================

    float2 sdfUV     = uvsets.xy;
    float4 sdfSample = float4(1000.0f, 0.0f, 0.0f, 0.5f);

    [branch]
    if (sdfTexIdx >= 0)
    {
        Texture2D<float4> sdfTex = bindless_textures[descriptor_index(sdfTexIdx)];
        sdfSample = sdfTex.SampleLevel(sampler_linear_clamp, saturate(sdfUV), 0);
    }

    float d1 = sdfSample.r;
    float U1 = sdfSample.b;   // arc-length / roadWidth (road-width-normalized)
    float V1 = sdfSample.a;   // lateral [0=left edge .. 0.5=center .. 1=right edge]

    float roadHeight1;
    uint  roadType;
    DecodeHeightType(sdfSample.g, roadHeight1, roadType);

    // =========================================================================
    // 1b. SAMPLE SECONDARY SDF — d2, U2, V2, type2
    // =========================================================================

    float4 sdfSample2 = float4(10000.0f, 0.0f, 0.0f, 0.5f);
    [branch]
    if (sdfBlendTexIdx >= 0)
    {
        Texture2D<float4> sdfBlend = bindless_textures[descriptor_index(sdfBlendTexIdx)];
        sdfSample2 = sdfBlend.SampleLevel(sampler_linear_clamp, saturate(sdfUV), 0);
    }

    float d2 = sdfSample2.r;
    float U2 = sdfSample2.b;
    float V2 = sdfSample2.a;
    float roadHeight2;
    uint  roadType2;
    DecodeHeightType(sdfSample2.g, roadHeight2, roadType2);

    // =========================================================================
    // 2. EDGE MASK + DISCARD
    // =========================================================================

    float edgeAA   = fwidth(d1) * 1.5f;
    float roadMask = 1.0f - smoothstep(-edgeAA, edgeAA, d1);

    [branch]
    if (d1 > edgeAA * 2.0f)
        discard;

    // =========================================================================
    // 3. CURB HEIGHT OFFSET
    // =========================================================================

    const float curbHeightVal = 0.15f;
    float displacedHeight     = (V1 > 1.0f) ? roadHeight1 + curbHeightVal : roadHeight1;

    // =========================================================================
    // 4. GEOMETRIC NORMAL
    // =========================================================================

    float3 N_geom = normalize(input.nor);
    if (N_geom.y < 0.0f)
        N_geom = -N_geom;

    // =========================================================================
    // 5. TEXTURE UVs
    //
    //  texScale: tiles per road-width (stored in userdata.y as plain float).
    //    texScale = 1.0  → 1 tile per road-width (square tiling, default)
    //    texScale = 2.0  → 2 tiles per road-width (finer pattern)
    //    texScale = 0.5  → 1 tile per 2 road-widths (coarser pattern)
    //
    //  roadUV1/2: road-aligned UVs.
    //    X = saturate(V) → [0..1] lateral, no tiling across road
    //    Y = frac(U * texScale) → tiling along road, explicit frac
    //
    //  worldUV: world-space XZ projection at half scale.
    //    Used for the seam-free asphalt base layer at intersection centers.
    //    Half scale (0.5 * texScale) makes world tiles coarser than road tiles,
    //    providing a visually distinct "clean asphalt" look at junctions.
    // =========================================================================

    float texScale = asfloat(material.userdata.y);
    if (texScale < 0.001f) texScale = 1.0f;  // default: square tiles

    float3 worldPos = input.GetPos3D();

    // frac() for explicit tiling — ensures uniform repeats regardless of road length.
    float2 roadUV1 = float2(saturate(V1), frac(U1 * texScale));
    float2 roadUV2 = float2(saturate(V2), frac(U2 * texScale));

    // World-space base for intersection centers (Step 2)
 //   float2 worldUV = worldPos.xz * (texScale * 0.5f);
float2 worldUV = worldPos.xz * 0.05f;
    // =========================================================================
    // 5b. BLEND WEIGHTS
    //
    //  W1:   road1 dominance [0..1].
    //        W1=1 when road1 is clearly closer, W1=0 when road2 closer.
    //        Smooth transition over blendRadius world units.
    //
    //  Mint: intersection mask [0..1].
    //        Peaks at 1 where d1 ≈ d2 (intersection center).
    //        Used in Step 5 to fade markings → clean world-space asphalt.
    // =========================================================================

    const float blendRadius = 3.0f;  // transition zone half-width (world units)

    float W1   = smoothstep(-blendRadius, blendRadius, d2 - d1);
    float Mint = 1.0f - saturate(abs(d1 - d2) / max(blendRadius, 0.01f));

    // Single-road mode: no blending, no intersection effect
    if (sdfBlendTexIdx < 0 || d2 > 999.0f)
    {
        W1   = 1.0f;
        Mint = 0.0f;
    }

    // =========================================================================
    // 6. ROAD-ALIGNED TBN (from primary road UV for geometry-consistent normals)
    // =========================================================================

    float3 dPdx = ddx_coarse(worldPos);
    float3 dPdy = ddy_coarse(worldPos);

    float dUdx = ddx_coarse(U1);
    float dUdy = ddy_coarse(U1);
    float dVdx = ddx_coarse(V1);
    float dVdy = ddy_coarse(V1);

float det    = dUdx * dVdy - dUdy * dVdx;
    float invDet = (abs(det) > 1e-5f) ? (1.0f / det) : 0.0f;  // 0 → zero T_raw, not garbage

    float3 T_raw = (dPdx * dVdy - dPdy * dVdx) * invDet;
    float3 B_raw = (dPdy * dUdx - dPdx * dUdy) * invDet;

    // Safe Gram-Schmidt: if T_raw is degenerate, fall back to geometric tangent
    float3 T_gs   = T_raw - dot(T_raw, N_geom) * N_geom;
    float  T_len  = dot(T_gs, T_gs);
    float3 T      = (T_len > 1e-8f) ? (T_gs * rsqrt(T_len)) : normalize(dPdx - dot(dPdx, N_geom) * N_geom);

    // NaN final guard — if T is still NaN (pathological triangle), use world X axis
    [flatten]
    if (any(isnan(T)))
        T = normalize(float3(1, 0, 0) - dot(float3(1, 0, 0), N_geom) * N_geom);

    if (dot(cross(N_geom, T), B_raw) < 0.0f)
        T = -T;
    float3 B = cross(N_geom, T);

    float3x3 TBN = float3x3(T, B, N_geom);

    // =========================================================================
    // 7. ZONE MASKS (based on primary road V1)
    //    curbMask:     V in [0.85..1.05] — raised kerb strip
    //    sidewalkMask: V > 1.05          — paved sidewalk
    //    asphaltMask:  remainder          — road surface
    // =========================================================================

    float curbMask     = smoothstep(0.85f, 0.95f, V1) *
                         (1.0f - smoothstep(1.05f, 1.15f, V1));
    float sidewalkMask = smoothstep(1.05f, 1.15f, V1);
    float asphaltMask  = saturate(1.0f - curbMask - sidewalkMask);

    // =========================================================================
    // 8. PBR MATERIAL SAMPLING — Layered blending
    //
    //  Layer A (Step 2) — world-space asphalt base: seamless, no road-direction bias
    //  Layer B (Step 4) — road1-aligned detail (markings, grain) using roadUV1
    //  Layer C (Step 4) — road2-aligned detail using roadUV2
    //  Blend B+C:  lerp(C, B, W1)  — road1 wins when closer
    //  Step 5:     lerp(blend, A, Mint) — at intersection center, pure asphalt
    // =========================================================================

    float3 albedo    = float3(0.18f, 0.18f, 0.20f);
    float3 N_surface = N_geom;
    float  ao        = 1.0f;
    float  roughness = 0.88f;
    float  metalness = 0.0f;

    // --- BASECOLORMAP (0) ---
    [branch]
    if (material.textures[BASECOLORMAP].IsValid())
    {
        // Step 2: world-space asphalt base (no road-direction, no seams at junctions)
   //     float3 asphaltBase = material.textures[BASECOLORMAP].Sample(
  //          sampler_objectshader, float4(worldUV, 0, 0)).rgb;
float3 asphaltBase;
        [branch]
        if (material.textures[EMISSIVEMAP].IsValid())
        {
            // Dedicated intersection texture: clean asphalt, no lane markings
            asphaltBase = material.textures[EMISSIVEMAP].Sample(
                sampler_objectshader, float4(worldUV, 0, 0)).rgb;
        }
        else
        {
            // Fallback: same texture at world-scale (may carry marking artefacts)
            asphaltBase = material.textures[BASECOLORMAP].Sample(
                sampler_objectshader, float4(worldUV, 0, 0)).rgb;
        }

        // Step 4: road-aligned detail for road1
        float3 detail1 = material.textures[BASECOLORMAP].Sample(
            sampler_objectshader, float4(roadUV1, 0, 0)).rgb;

        // Step 4: road-aligned detail for road2
        float3 detail2 = material.textures[BASECOLORMAP].Sample(
            sampler_objectshader, float4(roadUV2, 0, 0)).rgb;

        // Road-type tint multipliers applied before blending
        [flatten]
        if      (roadType  == ROAD_TYPE_DIRT)        detail1 *= float3(1.15f, 1.05f, 0.82f);
        else if (roadType  == ROAD_TYPE_COBBLESTONE)  detail1 *= float3(0.98f, 0.95f, 0.92f);
        else if (roadType  == ROAD_TYPE_RAILWAY)      detail1 *= float3(0.90f, 0.85f, 0.78f);
        else if (roadType  == ROAD_TYPE_FOOTPATH)     detail1 *= float3(1.10f, 1.06f, 0.96f);

        [flatten]
        if      (roadType2 == ROAD_TYPE_DIRT)        detail2 *= float3(1.15f, 1.05f, 0.82f);
        else if (roadType2 == ROAD_TYPE_COBBLESTONE)  detail2 *= float3(0.98f, 0.95f, 0.92f);
        else if (roadType2 == ROAD_TYPE_RAILWAY)      detail2 *= float3(0.90f, 0.85f, 0.78f);
        else if (roadType2 == ROAD_TYPE_FOOTPATH)     detail2 *= float3(1.10f, 1.06f, 0.96f);

        // Blend road details by proximity weight (Step 4)
        float3 blendedDetail = lerp(detail2, detail1, W1);

        // Intersection fade: dissolve markings → clean world asphalt (Step 5)
        float3 baseAlbedo = lerp(blendedDetail, asphaltBase, Mint);

        // Zone compositing
        float3 curbAlbedo     = baseAlbedo * float3(0.75f, 0.72f, 0.70f);
        float3 sidewalkAlbedo = baseAlbedo * float3(1.12f, 1.10f, 1.06f);
        albedo = baseAlbedo     * asphaltMask
               + curbAlbedo     * curbMask
               + sidewalkAlbedo * sidewalkMask;
    }
    else
    {
        // Procedural fallback (no texture assigned)
        if      (roadType == ROAD_TYPE_DIRT)        albedo = float3(0.45f, 0.35f, 0.22f);
        else if (roadType == ROAD_TYPE_COBBLESTONE)  albedo = float3(0.42f, 0.40f, 0.37f);
        else if (roadType == ROAD_TYPE_RAILWAY)      albedo = float3(0.32f, 0.27f, 0.22f);
        else if (roadType == ROAD_TYPE_FOOTPATH)     albedo = float3(0.62f, 0.57f, 0.47f);

        if (roadType == ROAD_TYPE_ASPHALT)
        {
            float n = ValueNoise(worldPos.xz * 0.25f) * 0.30f
                    + ValueNoise(worldPos.xz * 1.10f) * 0.40f
                    + ValueNoise(worldPos.xz * 4.00f) * 0.30f;
            albedo *= 0.85f + n * 0.30f;
        }

        albedo = albedo                         * asphaltMask
               + float3(0.55f, 0.52f, 0.48f)   * curbMask
               + float3(0.64f, 0.61f, 0.57f)   * sidewalkMask;
    }

    // --- NORMALMAP (1): blend both road normals, fade to flat at intersections ---
    [branch]
    if (material.textures[NORMALMAP].IsValid())
    {
        // Sample tangent-space normal for road1
        float4 ns1  = material.textures[NORMALMAP].Sample(sampler_objectshader, float4(roadUV1, 0, 0));
        float3 Nts1;
        Nts1.xy = ns1.rg * 2.0f - 1.0f;
        Nts1.z  = sqrt(saturate(1.0f - dot(Nts1.xy, Nts1.xy)));
        Nts1.xy *= (float)material.GetNormalMapStrength();
        Nts1     = normalize(Nts1);

        // Sample tangent-space normal for road2
        float4 ns2  = material.textures[NORMALMAP].Sample(sampler_objectshader, float4(roadUV2, 0, 0));
        float3 Nts2;
        Nts2.xy = ns2.rg * 2.0f - 1.0f;
        Nts2.z  = sqrt(saturate(1.0f - dot(Nts2.xy, Nts2.xy)));
        Nts2.xy *= (float)material.GetNormalMapStrength();
        Nts2     = normalize(Nts2);

        // Blend normals by road weight, fade to flat at intersection center
 //       float3 Nts_blend = normalize(lerp(Nts2, Nts1, W1));
   //     float3 Nts_flat  = float3(0.0f, 0.0f, 1.0f);
   //     float3 Nts       = normalize(lerp(Nts_blend, Nts_flat, Mint));

  //      N_surface = normalize(mul(Nts, TBN));
// Blend normals by road weight
        float3 Nts_blend = normalize(lerp(Nts2, Nts1, W1));

        // Intersection normal: use dedicated slot if available, else flat
        float3 Nts_intersection;
        [branch]
        if (material.textures[OCCLUSIONMAP].IsValid())
        {
            float4 nsX  = material.textures[OCCLUSIONMAP].Sample(sampler_objectshader, float4(worldUV, 0, 0));
            Nts_intersection.xy = nsX.rg * 2.0f - 1.0f;
            Nts_intersection.z  = sqrt(saturate(1.0f - dot(Nts_intersection.xy, Nts_intersection.xy)));
            Nts_intersection    = normalize(Nts_intersection);
        }
        else
        {
            Nts_intersection = float3(0.0f, 0.0f, 1.0f);  // flat fallback
        }

        float3 Nts = normalize(lerp(Nts_blend, Nts_intersection, Mint));
        N_surface = normalize(mul(Nts, TBN));
    }

    // --- SURFACEMAP (2): R=AO, G=roughness, B=metalness — blend both road UVs ---
    [branch]
    if (material.textures[SURFACEMAP].IsValid())
    {
        float4 s1 = material.textures[SURFACEMAP].Sample(sampler_objectshader, float4(roadUV1, 0, 0));
        float4 s2 = material.textures[SURFACEMAP].Sample(sampler_objectshader, float4(roadUV2, 0, 0));

        float4 sBlend = lerp(s2, s1, W1);
        ao        = sBlend.r;
        roughness = sBlend.g * (float)material.GetRoughness();
        metalness = sBlend.b * (float)material.GetMetalness();
 // At intersection center, blend towards dedicated intersection surface if bound
        [branch]
        if (material.textures[TRANSMISSIONMAP].IsValid() && Mint > 0.0f)
        {
            float4 sX = material.textures[TRANSMISSIONMAP].Sample(sampler_objectshader, float4(worldUV, 0, 0));
            float aoX        = sX.r;
            float roughnessX = sX.g * (float)material.GetRoughness();
            float metalnessX = sX.b * (float)material.GetMetalness();
            ao        = lerp(ao,        aoX,        Mint);
            roughness = lerp(roughness, roughnessX, Mint);
            metalness = lerp(metalness, metalnessX, Mint);
        }
        roughness = lerp(roughness, min(roughness + 0.10f, 1.0f), curbMask);
        roughness = lerp(roughness, min(roughness + 0.05f, 1.0f), sidewalkMask);
    }
    else
    {
        roughness = lerp(0.88f, 0.60f, curbMask);
        roughness = lerp(roughness, 0.75f, sidewalkMask);
    }

    // =========================================================================
    // 9. PBR LIGHTING
    // =========================================================================

    float3 L = (float3)GetSunDirection();
    float3 V = normalize(input.GetViewVector());
    float3 H = normalize(L + V);
    float3 N = N_surface;

    float NdotL = saturate(dot(N, L));
    float NdotV = saturate(dot(N, V));

    float3 F0 = lerp(float3(0.04f, 0.04f, 0.04f), albedo, metalness);
    float3 F  = FresnelSchlick(saturate(dot(H, V)), F0);
    float3 kD = (1.0f - F) * (1.0f - metalness);

    float3 sunColor = (float3)GetSunColor();
    float3 ambient  = (float3)GetAmbient(N) * ao;
    float3 diffuse  = kD * albedo * NdotL * sunColor;
    float3 specular = F * GGXSpecular(N, H, NdotV, roughness) * NdotL * sunColor;

    float3 finalColor = ambient * albedo * kD + diffuse + specular;

    // =========================================================================
    // 10. EDGE DARKENING + CURB FACE SHADOW
    // =========================================================================

    finalColor *= 0.80f + smoothstep(0.0f, 0.5f, -d1) * 0.20f;

    if (curbMask > 0.01f)
        finalColor *= lerp(1.0f, 0.65f, (1.0f - abs(N_surface.y)) * curbMask);

    // =========================================================================
    // 11. OUTPUT
    // =========================================================================

    float4 result = float4(finalColor, roadMask);

    [branch]
    if (result.a < 0.01f)
        discard;
 // =========================================================================
    // DEBUG VISUALIZATION (userdata.w != 0)
    //   Mode 1 = NaN detection       (RED=NaN in TBN/final, GREEN=OK)
    //   Mode 2 = TBN det health      (RED=degenerate <1e-5, GREEN=healthy)
    //   Mode 3 = raw d1 value        (WHITE=inside, gradient at edge)
    //   Mode 4 = U1 magnitude        (heatmap: BLUE=low, RED=high → fp16 risk)
    //   Mode 5 = frac() seam zones   (YELLOW=near wrap point, BLACK=safe)
    // =========================================================================
    uint debugMode = 2u;
    [branch]
    if (debugMode != 0u)
    {
        bool nanInT      = any(isnan(T));
        bool nanInN      = any(isnan(N_surface));
        bool nanInFinal  = any(isnan(finalColor)) || any(isinf(finalColor));

        float3 dbg = finalColor;

        if      (debugMode == 1u)
        {
            // NaN probe: red=TBN nan, magenta=final nan, green=OK
            if      (nanInFinal) dbg = float3(1, 0, 1);
            else if (nanInT)     dbg = float3(1, 0, 0);
            else if (nanInN)     dbg = float3(1, 0.5f, 0);
            else                 dbg = float3(0, 1, 0);
        }
        else if (debugMode == 2u)
        {
            // TBN determinant health: 0=red(singular), 1=green(healthy)
            float detHealth = saturate(abs(det) / 1e-3f);
            dbg = float3(1.0f - detHealth, detHealth, 0);
        }
        else if (debugMode == 3u)
        {
            // Raw SDF d1: white=deep inside, dark grey=edge, black=outside
            dbg = float3(saturate(-d1 * 2.0f).xxx);
        }
        else if (debugMode == 4u)
        {
            // U1 magnitude heatmap — large U1 = fp16 precision degradation risk
            // fp16 loses sub-pixel precision above ~64; red = dangerous range
            float u1norm = saturate(U1 / 128.0f);
            dbg = float3(u1norm, 1.0f - u1norm, 0);
        }
        else if (debugMode == 5u)
        {
            // frac() seam proximity: yellow = within 0.05 of wrap boundary
            float fracU = frac(U1 * texScale);
            float seam  = 1.0f - saturate(min(fracU, 1.0f - fracU) / 0.05f);
            dbg = lerp(float3(0.2f, 0.2f, 0.2f), float3(1, 1, 0), seam);
        }

        finalColor = dbg;
    }
    return saturateMediump(result);
}
