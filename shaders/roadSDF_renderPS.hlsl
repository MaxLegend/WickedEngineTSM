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
//   BASECOLORMAP   (0) = Road albedo      (BC1/BC7)
//   NORMALMAP      (1) = Road normal map  (BC5 RG tangent-space)
//   SURFACEMAP     (2) = PBR surface      (R=AO, G=roughness, B=metalness)
//   EMISSIVEMAP    (5) = Intersection albedo
//   OCCLUSIONMAP   (6) = Intersection normal
//   TRANSMISSIONMAP(7) = Intersection surface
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
// Main pixel shader
// =============================================================================

float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();
    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    int sdfTexIdx      = (int)material.userdata.x;
    int sdfBlendTexIdx = (int)material.userdata.z;

    // =========================================================================
    // 1. SAMPLE PRIMARY SDF
    // =========================================================================

    float2 sdfUV     = uvsets.xy;
    float4 sdfSample = float4(1000.0f, 0.0f, 0.0f, 10.5f);

    [branch]
    if (sdfTexIdx >= 0)
    {
        Texture2D<float4> sdfTex = bindless_textures[descriptor_index(sdfTexIdx)];
        sdfSample = sdfTex.SampleLevel(sampler_linear_clamp, saturate(sdfUV), 0);
    }

    float d1 = sdfSample.r;
    float U1 = sdfSample.b;

    // Decode lane count from packed alpha: A = V + laneCount * 10
    float rawA1     = sdfSample.a;
    uint  laneCount = (uint)clamp(floor(rawA1 * 0.1f), 1.0f, 6.0f);
    float V1        = rawA1 - (float)laneCount * 10.0f;

    float roadHeight1;
    uint  roadType;
    DecodeHeightType(sdfSample.g, roadHeight1, roadType);

    // =========================================================================
    // 1b. SAMPLE SECONDARY SDF
    // =========================================================================

    float4 sdfSample2 = float4(10000.0f, 0.0f, 0.0f, 10.5f);
    [branch]
    if (sdfBlendTexIdx >= 0)
    {
        Texture2D<float4> sdfBlend = bindless_textures[descriptor_index(sdfBlendTexIdx)];
        sdfSample2 = sdfBlend.SampleLevel(sampler_linear_clamp, saturate(sdfUV), 0);
    }

    float d2 = sdfSample2.r;
    float U2 = sdfSample2.b;

    float rawA2      = sdfSample2.a;
    uint  laneCount2 = (uint)clamp(floor(rawA2 * 0.1f), 1.0f, 6.0f);
    float V2         = rawA2 - (float)laneCount2 * 10.0f;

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
    // =========================================================================

    float texScale = asfloat(material.userdata.y);
    if (texScale < 0.001f) texScale = 1.0f;

    float3 worldPos = input.GetPos3D();

    float2 roadUV1 = float2(saturate(V1), frac(U1 * texScale));
    float2 roadUV2 = float2(saturate(V2), frac(U2 * texScale));
    float2 worldUV = worldPos.xz * 0.05f;

    // =========================================================================
    // 5b. BLEND WEIGHTS
    // =========================================================================

    const float blendRadius = 3.0f;
    float W1   = smoothstep(-blendRadius, blendRadius, d2 - d1);
    float Mint = 1.0f - saturate(abs(d1 - d2) / max(blendRadius, 0.01f));

    if (sdfBlendTexIdx < 0 || d2 > 999.0f)
    {
        W1   = 1.0f;
        Mint = 0.0f;
    }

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
    // 7. ZONE MASKS
    // =========================================================================

    float curbMask     = smoothstep(0.85f, 0.95f, V1) *
                         (1.0f - smoothstep(1.05f, 1.15f, V1));
    float sidewalkMask = smoothstep(1.05f, 1.15f, V1);
    float asphaltMask  = saturate(1.0f - curbMask - sidewalkMask);

    // =========================================================================
    // 7b. LANE MARKINGS (dashed white lines between lanes)
    // =========================================================================

    float laneMarkMask = 0.0f;
    if (laneCount >= 2u && asphaltMask > 0.01f)
    {
        float N = (float)laneCount;
        float markHalfWidth = 0.008f;

        // Interior lane dividers: dashed white at V = k/N, k = 1..N-1
        float interiorMask = 0.0f;
        for (uint k = 1; k < laneCount; k++)
        {
            float boundary = (float)k / N;
            float dist = abs(V1 - boundary);
            interiorMask = max(interiorMask, 1.0f - smoothstep(0.0f, markHalfWidth, dist));
        }

        // Dashed pattern for interior dividers
        float dashU = frac(U1 * texScale * 0.5f);
        interiorMask *= step(dashU, 0.375f);

        // Solid edge lines at road boundaries
        float edgeMarkL = 1.0f - smoothstep(0.0f, markHalfWidth, abs(V1 - 0.02f));
        float edgeMarkR = 1.0f - smoothstep(0.0f, markHalfWidth, abs(V1 - 0.98f));

        laneMarkMask = max(interiorMask, max(edgeMarkL, edgeMarkR));
    }

    // =========================================================================
    // 8. PBR MATERIAL SAMPLING — Layered blending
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
        float3 asphaltBase;
        [branch]
        if (material.textures[EMISSIVEMAP].IsValid())
        {
            asphaltBase = material.textures[EMISSIVEMAP].Sample(
                sampler_objectshader, float4(worldUV, 0, 0)).rgb;
        }
        else
        {
            asphaltBase = material.textures[BASECOLORMAP].Sample(
                sampler_objectshader, float4(worldUV, 0, 0)).rgb;
        }

        float3 detail1 = material.textures[BASECOLORMAP].Sample(
            sampler_objectshader, float4(roadUV1, 0, 0)).rgb;
        float3 detail2 = material.textures[BASECOLORMAP].Sample(
            sampler_objectshader, float4(roadUV2, 0, 0)).rgb;

        // Road-type tint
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

        float3 blendedDetail = lerp(detail2, detail1, W1);
        float3 baseAlbedo    = lerp(blendedDetail, asphaltBase, Mint);

        float3 curbAlbedo     = baseAlbedo * float3(0.75f, 0.72f, 0.70f);
        float3 sidewalkAlbedo = baseAlbedo * float3(1.12f, 1.10f, 1.06f);
        albedo = baseAlbedo     * asphaltMask
               + curbAlbedo     * curbMask
               + sidewalkAlbedo * sidewalkMask;
    }
    else
    {
        // Procedural fallback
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

    // --- Lane markings: white paint over asphalt ---
    if (laneMarkMask > 0.01f)
    {
        float3 markColor = float3(0.92f, 0.92f, 0.90f);
        albedo = lerp(albedo, markColor, laneMarkMask * 0.85f);
    }

    // --- NORMALMAP (1) ---
    [branch]
    if (material.textures[NORMALMAP].IsValid())
    {
        float4 ns1  = material.textures[NORMALMAP].Sample(sampler_objectshader, float4(roadUV1, 0, 0));
        float3 Nts1;
        Nts1.xy = ns1.rg * 2.0f - 1.0f;
        Nts1.z  = sqrt(saturate(1.0f - dot(Nts1.xy, Nts1.xy)));
        Nts1.xy *= (float)material.GetNormalMapStrength();
        Nts1     = normalize(Nts1);

        float4 ns2  = material.textures[NORMALMAP].Sample(sampler_objectshader, float4(roadUV2, 0, 0));
        float3 Nts2;
        Nts2.xy = ns2.rg * 2.0f - 1.0f;
        Nts2.z  = sqrt(saturate(1.0f - dot(Nts2.xy, Nts2.xy)));
        Nts2.xy *= (float)material.GetNormalMapStrength();
        Nts2     = normalize(Nts2);

        float3 Nts_blend = normalize(lerp(Nts2, Nts1, W1));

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
            Nts_intersection = float3(0.0f, 0.0f, 1.0f);
        }

        float3 Nts = normalize(lerp(Nts_blend, Nts_intersection, Mint));
        N_surface = normalize(mul(Nts, TBN));
    }

    // --- SURFACEMAP (2) ---
    [branch]
    if (material.textures[SURFACEMAP].IsValid())
    {
        float4 s1 = material.textures[SURFACEMAP].Sample(sampler_objectshader, float4(roadUV1, 0, 0));
        float4 s2 = material.textures[SURFACEMAP].Sample(sampler_objectshader, float4(roadUV2, 0, 0));
        float4 sBlend = lerp(s2, s1, W1);
        ao        = sBlend.r;
        roughness = sBlend.g * (float)material.GetRoughness();
        metalness = sBlend.b * (float)material.GetMetalness();

        [branch]
        if (material.textures[TRANSMISSIONMAP].IsValid() && Mint > 0.0f)
        {
            float4 sX = material.textures[TRANSMISSIONMAP].Sample(sampler_objectshader, float4(worldUV, 0, 0));
            ao        = lerp(ao,        sX.r,                                    Mint);
            roughness = lerp(roughness, sX.g * (float)material.GetRoughness(),   Mint);
            metalness = lerp(metalness, sX.b * (float)material.GetMetalness(),   Mint);
        }
        roughness = lerp(roughness, min(roughness + 0.10f, 1.0f), curbMask);
        roughness = lerp(roughness, min(roughness + 0.05f, 1.0f), sidewalkMask);
    }
    else
    {
        roughness = lerp(0.88f, 0.60f, curbMask);
        roughness = lerp(roughness, 0.75f, sidewalkMask);
    }

    // Lane marking paint: smoother than asphalt
    if (laneMarkMask > 0.01f)
        roughness = lerp(roughness, 0.45f, laneMarkMask);

    // =========================================================================
    // 9. ENGINE LIGHTING — Surface + ForwardLighting (shadows, all lights)
    //    Replaces manual PBR. Roads now participate in full scene lighting.
    // =========================================================================

    Surface surface;
    surface.init();
    surface.P           = worldPos;
    surface.N           = N_surface;
    surface.V           = normalize(GetCamera().position - worldPos);
    surface.pixel       = (min16uint2)input.pos.xy;
    // screenUV for reflections/effects
    surface.screenUV    = input.pos.xy * GetCamera().internal_resolution_rcp;
    surface.baseColor   = half4((half3)albedo, (half)roadMask);
    surface.albedo      = (half3)albedo;
    surface.f0          = lerp((half3)0.04f, (half3)albedo, (half)metalness);
    surface.roughness   = (half)roughness;
    surface.occlusion   = (half)ao;
    surface.opacity     = (half)roadMask;
    surface.facenormal  = (half3)N_geom;
    // receiveshadow is already true from init(), just ensure it
    surface.receiveshadow = true;
    surface.update(); // computes NdotV, R, F

    Lighting lighting;
    lighting.create(0, 0, GetAmbient(N_surface), 0);

    ForwardLighting(surface, lighting);

    half4 color = half4((half3)albedo, (half)roadMask);
    ApplyLighting(surface, lighting, color);

    // =========================================================================
    // 10. EDGE DARKENING + CURB FACE SHADOW
    // =========================================================================

    color.rgb *= (half)(0.80f + smoothstep(0.0f, 0.5f, -d1) * 0.20f);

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
