// CONTACT SHADOWS (screen-space shadow mask) — the terrain is a RECEIVER.
// This is what puts the short, sharp darkening at the foot of every wall / wheel / trunk that the
// cascade shadow map is far too coarse to resolve; without it placed objects read as "floating".
// Requirements, all satisfied here: the terrain writes real depth in the Z-prepass
// (RenderCDLODPrepass -> depthBuffer_Main, merged into rtLinearDepth by TerrainDepth_Patch) and
// screenspaceshadowCS now rebuilds a geometric normal for pixels without a primitiveID — the
// terrain has none, and without that fix its mask would come back 0 (= pitch black), which is the
// reason this define used to be absent. Runtime switch is the global "Contact Shadows" setting
// (GraphicsConfig::contact_shadows -> OPTION_BIT_SHADOW_MASK); with it off the mask stays 1 here.
#define SHADOW_MASK_ENABLED
#include "globals.hlsli"
// Terrain-PS cost sweep: lets the sweep switch individual TiledLighting blocks off (see the hook in
// shadingHF.hlsli). A static global because the CB that carries the bits is declared further down;
// main() copies terrainProfileFlags into it right before the TiledLighting call.
static uint g_terrainTiledLightingSkip = 0u;
#define TILEDLIGHTING_SKIP(bit) ((g_terrainTiledLightingSkip & (bit)) != 0u)
#include "shadingHF.hlsli"   // provides TiledLighting, GetFlatTileIndex, ApplyFog (includes lightingHF)
#include "ShaderInterop_Renderer.h"
#include "ShaderInterop_CDLODTerrain.h"
#include "ShaderInterop_TerrainDecal.h"
#include "ShaderInterop_CDLODOre.h"
#include "texelChecker.hlsli"   // shared texel-density checker (CB terrainCheckerTexels)
#include "terrainBlendmapFilter.hlsli"   // B-spline blendmap weights (shared with the VT bake)
#include "terrainGroundZones.hlsli"      // dry/bare/canopy-floor zones (shared with the VT bake)

// PRODUCTION PERMUTATION (socrep perf 2026-09-24). The ~20 diagnostic modes of this shader sit
// behind a CB value, so the compiler allocated registers for the heaviest debug path in EVERY
// shipped pixel (RenderDoc driver ISA: 128 VGPR at wave64, ~30k instructions, 942 branches).
// terrainCDLOD_PS_TERRAIN_DIAG.cso keeps them (SurfaceTerrain binds it only while a diag mode is
// on); the default .cso folds the mode to 0 here — AFTER the CB declaration above — so every
// `terrainDiagMode == N` branch below is a compile-time false and is removed.
#ifndef TERRAIN_DIAG
#define terrainDiagMode 0
#endif

#define WETMAP_DEBUG_VISUAL 0
#define DECAL_DEBUG_VISUAL 0

// Explicit atlas bindings (sparse textures for VT sampling)
Texture2D<half4>  vtAlbedo  : register(t2);
Texture2D<half4>  vtNormal  : register(t3);
Texture2D<half4>  vtSurface : register(t4);
// DIAG 18/19 probe: raw depthBuffer_Main copy (terrainDepthSnapshot; heightmap bound as a
// harmless stand-in when the snapshot is unavailable — diag modes 18/19 are meaningless then).
Texture2D<float> diagSnapshot : register(t5);
RWTexture2D<uint> g_feedbackMap : register(u0);

struct PixelInput
{
    float4 pos       : SV_POSITION;
    float3 worldPos  : TEXCOORD0;
    float2 terrainUV : TEXCOORD1;
    float3 normal    : NORMAL;
    nointerpolation uint lodLevel : TEXCOORD2; // CDLOD quadtree level (0=finest..7=coarsest); DIAG 20
    // Mirrors terrainCDLOD_VS::PixelInput — see the note there. Consumed by the rasterizer, not
    // read here, but the VS output and PS input signatures have to line up.
    float clip       : SV_ClipDistance;
};

// Resolved VT atlas coordinates — SHARED across the 3 atlas maps (albedo/normal/surface).
// All three atlases are 16384² with identical residency indexing (see CreateVirtualTextures),
// so the residency Loads + tile mapping are atlas-INDEPENDENT: only the final SampleLevel differs.
// Resolving ONCE and sampling all 3 atlases removes 2/3 of the residency Loads vs. the old
// per-atlas SampleVT (perf: this PS is the terrain color-pass bottleneck).
struct VTCoord
{
    float2 uv0;     // normalized atlas UV, detailed mip
    float2 uv1;     // normalized atlas UV, coarser mip
    half   fracLod; // lerp weight  value0 -> value1
    // --- VT-space parallax (TerrainPOM_VT) ---------------------------------------------------
    // Inside one tile the mapping terrainUV -> atlas UV is LINEAR, so a terrain-UV offset can be
    // converted to an atlas-UV offset with a single multiply instead of re-resolving residency
    // per raymarch step (a residency Load per step would make POM unaffordable).
    float2 duvScale; // d(atlasUV)/d(terrainUV) at the detailed mip
    // Largest terrain-UV offset that still lands inside this tile's border. The linear shortcut
    // above only holds within the tile: past the border the atlas neighbour is an UNRELATED page,
    // so the march is clamped here instead of fetching garbage heights near tile edges.
    float2 maxOff;
};

// Mirrors ShaderTextureSlot::SampleVirtual coordinate math. atlas_dim_rcp is passed in (equal for
// all 3 atlases) so we never call GetDimensions per-atlas.
VTCoord ResolveVT(float2 uv, float virtual_lod, float2 atlas_dim_rcp)
{
    VTCoord o;
    virtual_lod = max(0, virtual_lod);

    Texture2D<uint4> residency_map =
        bindless_textures_uint4[descriptor_index(vtResidencyDescriptor)];

    const uint max_nonpacked_lod = vtMaxNonPackedLod;
    virtual_lod = min(virtual_lod, max_nonpacked_lod + SVT_PACKED_MIP_COUNT);
    bool packed_mips = uint(virtual_lod) > max_nonpacked_lod;

    uint2 pixel = uint2(saturate(uv) * vtVirtualTileCount);

    uint4 residency = residency_map.Load(
        uint3(pixel >> uint(virtual_lod), min(max_nonpacked_lod, uint(virtual_lod))));
    uint2 tile = packed_mips ? residency.zw : residency.xy;
    const float clamped_lod = (virtual_lod < (float)max_nonpacked_lod)
        ? max(virtual_lod, (float)residency.z)
        : virtual_lod;

    // Mip - more detailed
    {
        uint lod0 = uint(clamped_lod);
        const uint packed_mip_idx = packed_mips ? uint(virtual_lod - max_nonpacked_lod - 1) : 0u;
        uint2 tile_pixel_upperleft = tile * SVT_TILE_SIZE_PADDED
            + SVT_TILE_BORDER
            + SVT_PACKED_MIP_OFFSETS[packed_mip_idx];
        uint2 virtual_lod_dim = max(4u, uint2(vtVirtualImageDim) >> lod0);
        float2 virtual_pixel  = uv * virtual_lod_dim;
        float2 virtual_tile_pixel = fmod(virtual_pixel, SVT_TILE_SIZE);
        float2 atlas_tile_pixel   = tile_pixel_upperleft + 0.5 + virtual_tile_pixel;
        o.uv0 = atlas_tile_pixel * atlas_dim_rcp;
        // Linear terrainUV -> atlasUV factor + the in-tile travel budget (see VTCoord).
        o.duvScale = float2(virtual_lod_dim) * atlas_dim_rcp;
        o.maxOff   = float2(SVT_TILE_BORDER, SVT_TILE_BORDER) / float2(virtual_lod_dim);
    }

    // Mip - less detailed
    {
        uint lod1 = uint(clamped_lod + 1);
        bool packed1 = lod1 > max_nonpacked_lod;
        const uint packed_mip_idx1 = packed1 ? uint(lod1 - max_nonpacked_lod - 1) : 0u;
        residency = residency_map.Load(uint3(pixel >> lod1, min(max_nonpacked_lod, lod1)));
        uint2 tile1 = packed1 ? residency.zw : residency.xy;
        uint2 tile_pixel_upperleft1 = tile1 * SVT_TILE_SIZE_PADDED
            + SVT_TILE_BORDER
            + SVT_PACKED_MIP_OFFSETS[packed_mip_idx1];
        uint2 virtual_lod_dim1 = max(4u, uint2(vtVirtualImageDim) >> lod1);
        float2 virtual_pixel1  = uv * virtual_lod_dim1;
        float2 virtual_tile_pixel1 = fmod(virtual_pixel1, SVT_TILE_SIZE);
        float2 atlas_tile_pixel1   = tile_pixel_upperleft1 + 0.5 + virtual_tile_pixel1;
        o.uv1 = atlas_tile_pixel1 * atlas_dim_rcp;
    }

    o.fracLod = (half)frac(clamped_lod);
    return o;
}

// Sample ONE atlas at pre-resolved coordinates (2 taps + mip lerp). Cheap — no residency work.
half4 SampleVTAtlas(Texture2D<half4> atlas, VTCoord c)
{
    half4 value0 = atlas.SampleLevel(sampler_linear_clamp, c.uv0, 0);
    half4 value1 = atlas.SampleLevel(sampler_linear_clamp, c.uv1, 0);
    return lerp(value0, value1, c.fracLod);
}

// ============================================================================
// Anti-tiling: per-tile random UV offset (replaces 90-deg rotation).
// Rotation creates seams on textures that are only seamless in standard
// orientation. Offset preserves orientation — wrap sampler hides the boundary.
// ============================================================================

// Returns two independent [0,1) offsets packed from a single integer hash
float2 GetTileOffset(int2 tileIdx)
{
    uint h = (uint)tileIdx.x * 1664525u ^ (uint)tileIdx.y * 22695477u;
    h ^= h >> 16u;
    h *= 0x45d9f3bu;
    h ^= h >> 16u;
    return float2(float(h & 0xFFFFu), float(h >> 16u)) * (1.0f / 65536.0f);
}

// Bilinear 4-cell stochastic VT sample of ALL 3 atlases at once. C0-continuous at tile edges
// because both pixels on either side of any boundary share the same dominant cell (and its
// offset). [branch] skips cells with negligible bilinear weight, so interior pixels cost ~1 cell
// and edge pixels ~2. Each cell's atlas coordinates are resolved ONCE (ResolveVT) and reused for
// the 3 atlases → residency Loads cut ~2/3 vs. calling the old SampleVT 3× per cell.
void SampleVT_Stochastic3(float2 uv, float tilingScale, float lod, float2 atlas_dim_rcp,
                          out half4 outAlbedo, out half4 outNormal, out half4 outSurface)
{
    float2 matCell  = uv * tilingScale;
    int2   tileBase = int2(floor(matCell));
    float2 f        = frac(matCell);

    float w00 = (1.0f - f.x) * (1.0f - f.y);
    float w10 = f.x           * (1.0f - f.y);
    float w01 = (1.0f - f.x) * f.y;
    float w11 = f.x           * f.y;

    const float kMinW = 0.005f;
    outAlbedo = (half4)0; outNormal = (half4)0; outSurface = (half4)0;

    // Cell (0,0) — dominant on interior pixels; always processed
    {
        float2 off = GetTileOffset(tileBase);
        float2 sUV = (float2(tileBase) + frac(f + off)) / tilingScale;
        VTCoord c  = ResolveVT(sUV, lod, atlas_dim_rcp);
        outAlbedo  += (half)w00 * SampleVTAtlas(vtAlbedo,  c);
        outNormal  += (half)w00 * SampleVTAtlas(vtNormal,  c);
        outSurface += (half)w00 * SampleVTAtlas(vtSurface, c);
    }
    [branch] if (w10 > kMinW)
    {
        int2   idx = tileBase + int2(1, 0);
        float2 off = GetTileOffset(idx);
        float2 sUV = (float2(idx) + frac(f - float2(1.0f, 0.0f) + off)) / tilingScale;
        VTCoord c  = ResolveVT(sUV, lod, atlas_dim_rcp);
        outAlbedo  += (half)w10 * SampleVTAtlas(vtAlbedo,  c);
        outNormal  += (half)w10 * SampleVTAtlas(vtNormal,  c);
        outSurface += (half)w10 * SampleVTAtlas(vtSurface, c);
    }
    [branch] if (w01 > kMinW)
    {
        int2   idx = tileBase + int2(0, 1);
        float2 off = GetTileOffset(idx);
        float2 sUV = (float2(idx) + frac(f - float2(0.0f, 1.0f) + off)) / tilingScale;
        VTCoord c  = ResolveVT(sUV, lod, atlas_dim_rcp);
        outAlbedo  += (half)w01 * SampleVTAtlas(vtAlbedo,  c);
        outNormal  += (half)w01 * SampleVTAtlas(vtNormal,  c);
        outSurface += (half)w01 * SampleVTAtlas(vtSurface, c);
    }
    [branch] if (w11 > kMinW)
    {
        int2   idx = tileBase + int2(1, 1);
        float2 off = GetTileOffset(idx);
        float2 sUV = (float2(idx) + frac(f - float2(1.0f, 1.0f) + off)) / tilingScale;
        VTCoord c  = ResolveVT(sUV, lod, atlas_dim_rcp);
        outAlbedo  += (half)w11 * SampleVTAtlas(vtAlbedo,  c);
        outNormal  += (half)w11 * SampleVTAtlas(vtNormal,  c);
        outSurface += (half)w11 * SampleVTAtlas(vtSurface, c);
    }
}

// ============================================================================
// PARALLAX OCCLUSION MAPPING (terrain detail layer)
// Pipeline stage: Pixel Shader. Raymarches the DOMINANT material's displacement
// map along the tangent-space view ray and returns a UV offset that shifts ALL
// detail samples, faking geometric depth without tessellation. Only the dominant
// (highest-weight) material is marched — blended neighbours ride the same offset,
// so cost stays bounded regardless of how many materials overlap in the pixel.
// disp map convention: white = high surface (height in [0,1]); depth = 1 - height.
// ============================================================================
float2 TerrainPOM(Texture2D dispTex, float2 baseUV, float2 dx, float2 dy,
                  float3 viewTS, float heightScale, uint maxLayers)
{
    // Step count scales with grazing angle: head-on (|NdotV|→1) needs few steps,
    // grazing (→0) needs many to avoid stair-stepping. viewTS.z == NdotV.
    float nz        = max(abs(viewTS.z), 1e-3f);
    float layersMin = max(4.0f, (float)maxLayers * 0.25f);
    float numLayers = lerp((float)maxLayers, layersMin, saturate(nz));
    float layerDepth = 1.0f / numLayers;

    // Total UV travel from surface (depth 0) to depth 1 along the view ray.
    float2 P       = (viewTS.xy / nz) * heightScale;
    float2 deltaUV = P / numLayers;

    float  curDepth = 0.0f;
    float2 curUV    = baseUV;
    float  curH     = 1.0f - dispTex.SampleGrad(sampler_linear_wrap, curUV, dx, dy).r;

    // Steep-parallax march: walk the ray until it sinks below the heightfield.
    // Fixed upper bound (compiler-friendly); curDepth>=curH is the real exit.
    [loop]
    for (uint i = 0; i < 64u; ++i)
    {
        if (curDepth >= curH) break;
        curUV    -= deltaUV;
        curH      = 1.0f - dispTex.SampleGrad(sampler_linear_wrap, curUV, dx, dy).r;
        curDepth += layerDepth;
    }

    // Occlusion interpolation between the last two steps → smooth intersection.
    float2 prevUV  = curUV + deltaUV;
    float  afterD  = curH - curDepth;
    float  beforeD = (1.0f - dispTex.SampleGrad(sampler_linear_wrap, prevUV, dx, dy).r)
                     - curDepth + layerDepth;
    float  w       = afterD / max(afterD - beforeD, 1e-5f);
    float2 finalUV = lerp(curUV, prevUV, saturate(w));
    return finalUV - baseUV;
}

// ============================================================================
// PARALLAX OCCLUSION MAPPING against the VIRTUAL TEXTURE
// Pipeline stage: Pixel Shader.
//
// The detail-layer POM above marches a single material's DDS displacement map, so it dies with
// the detail layer — switch the layer off (or pull back past its fade) and the ground goes
// perfectly flat. This variant marches the displacement BAKED INTO THE VT surface atlas alpha
// (see terrainVirtualTextureUpdateCS "SURFACE MAP ALPHA = HEIGHT"), which is available wherever
// the VT is, already blended across every material in the texel, and costs one SampleLevel per
// step — no residency Load, because the terrainUV -> atlasUV mapping is linear inside a tile
// (VTCoord::duvScale) and the march is clamped to the tile border (VTCoord::maxOff).
//
// Returns a TERRAIN-UV offset. heightScale keeps the detail layer's convention (material-UV tile
// units) and uvPerMat converts to terrain UV, including the bake's V flip — so both POM paths
// displace the surface by the same physical amount and agree through the detail crossfade.
// ============================================================================
float2 TerrainPOM_VT(Texture2D<half4> heightAtlas, VTCoord c, float2 uvPerMat,
                     float3 viewTS, float heightScale, uint maxLayers)
{
    float nz        = max(abs(viewTS.z), 1e-3f);
    float layersMin = max(4.0f, (float)maxLayers * 0.25f);
    float numLayers = lerp((float)maxLayers, layersMin, saturate(nz));
    float layerDepth = 1.0f / numLayers;

    // Ray travel per step, material UV -> terrain UV.
    float2 deltaUV = ((viewTS.xy / nz) * heightScale / numLayers) * uvPerMat;

    float2 curOff   = float2(0.0f, 0.0f);
    float  curDepth = 0.0f;
    float  curH     = 1.0f - (float)heightAtlas.SampleLevel(
                          sampler_linear_clamp, c.uv0 + curOff * c.duvScale, 0).a;

    [loop]
    for (uint i = 0; i < 64u; ++i)
    {
        if (curDepth >= curH) break;
        curOff    = clamp(curOff - deltaUV, -c.maxOff, c.maxOff);
        curH      = 1.0f - (float)heightAtlas.SampleLevel(
                        sampler_linear_clamp, c.uv0 + curOff * c.duvScale, 0).a;
        curDepth += layerDepth;
    }

    // Occlusion interpolation between the last two steps → smooth intersection.
    float2 prevOff = clamp(curOff + deltaUV, -c.maxOff, c.maxOff);
    float  afterD  = curH - curDepth;
    float  beforeD = (1.0f - (float)heightAtlas.SampleLevel(
                          sampler_linear_clamp, c.uv0 + prevOff * c.duvScale, 0).a)
                     - curDepth + layerDepth;
    float  w       = afterD / max(afterD - beforeD, 1e-5f);
    return lerp(curOff, prevOff, saturate(w));
}

// ============================================================================
// Anti-tiling A: macro color variation. Multiplies the tiled albedo by two
// low-frequency FBM fields (brightness + warm/cool hue) PLUS the medium-scale
// A2 variation (TerrainMacroMidTint, 45..360 m). The repeat PATTERN stays, but
// the large-scale uniform tint that makes the eye lock onto the tiling is
// broken, and — unlike A alone, whose 600/1400 m blobs swallow a whole
// strategy-view hillside — A2 keeps uneven colour INSIDE each hillside, which
// is what lets the relief read at distance. Coordinate is CENTERED world XZ
// → small magnitudes → stable hash precision.
// ============================================================================
// `uv` is terrainUV (linear in world XZ), used to fetch the baked LUT; `worldXZ` is only needed
// for the inline fallback. The LUT stores exactly the two FBM values below, baked on the CPU with
// the bit-identical mirror (TerrainDecalSystem::CpuFBM), so the two paths agree.
// `footprintM` = world metres per screen pixel (band-limits the A2 octaves; same value the
// VT bake derives from its page texel size).
half3 TerrainMacroTint(float2 worldXZ, float2 uv, float footprintM)
{
    float n1, n2;
    [branch]
    if (macroTintLUTIndex >= 0)
    {
        const float2 lut = bindless_textures[descriptor_index(macroTintLUTIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0).rg;
        n1 = lut.r;
        n2 = lut.g;
    }
    else
    {
        n1 = TerrainDecal_FBM(worldXZ * 0.0016f, 11.7f, 3); // ~600 m brightness blobs
        n2 = TerrainDecal_FBM(worldXZ * 0.0007f, 53.3f, 3); // ~1400 m hue drift
    }
    // Amplitude widened (0.82/1.18 -> 0.72/1.28, hue +/-5% -> +/-8%): at strategy
    // camera heights the old range was too gentle — the ground read as one flat
    // mustard sheet. The LUT stores the raw n1/n2 noises, so widening the remap
    // here stays consistent with the baked path.
    float bright = lerp(0.72f, 1.28f, n1);
    half3 warm = half3(1.08h, 1.00h, 0.92h);
    half3 cool = half3(0.93h, 1.00h, 1.08h);
    // A2: continuous 45..360 m drift, offset by the per-map zone seed. The 600/1400 m
    // LUT fields stay fixed-seed (they are baked into the CPU LUT as raw noise).
    const half3 midTint = TerrainMacroMidTint(
        worldXZ + float2(groundZoneOffsetX, groundZoneOffsetZ), footprintM);
    return (half3)bright * lerp(cool, warm, (half)n2) * midTint;
}

// ===== TRIPLANAR DETAIL SAMPLING =====================================================
// The close-up detail layer sampled every material top-down (matUV), which stretches texels
// into vertical streaks on cliffs. This projects each material along the 3 world axes and
// blends by the geometric normal — SAME mapping the VT bake uses (triFreq =
// vtMaterialTilingScale/terrainWorldSizeX), so VT (far) and detail (near) stay seamless.
// uvY == the legacy top-down matUV, so flat ground is bit-identical at the same cost
// (blend≈(0,1,0) → only the Y sample runs). Each projection carries its OWN ddx/ddy for
// correct SampleGrad mips.
struct DetailTriProj
{
    float2 uvY, dxY, dyY;   // top-down  (== legacy matUV)
    float2 uvX, dxX, dyX;   // X-plane   (world Z,Y)
    float2 uvZ, dxZ, dyZ;   // Z-plane   (world X,Y)
    float3 blend;           // per-axis weights (sum 1)
};

// Axis cutoff is kTriAxisMinW (2%), not 0.1%: each skipped axis is one SampleGrad per material
// per frequency. blend sums to 1 and the result is RE-NORMALIZED by the surviving weight, so
// dropping a 2% axis is exact-to-2% in color, not a darkening. On flat ground blend == (0,1,0)
// so only the Y tap ever ran anyway — this only bites on moderate slopes, where the near-zero
// axis contributed nothing visible.
static const float kTriAxisMinW = 0.02f;

half3 DetailTriColor(Texture2D tex, DetailTriProj p)
{
    half3 c = 0;
    float wsum = 0.0f;
    [branch] if (p.blend.y > kTriAxisMinW) { c += (half3)(p.blend.y * tex.SampleGrad(sampler_linear_wrap, p.uvY, p.dxY, p.dyY).rgb); wsum += p.blend.y; }
    [branch] if (p.blend.x > kTriAxisMinW) { c += (half3)(p.blend.x * tex.SampleGrad(sampler_linear_wrap, p.uvX, p.dxX, p.dyX).rgb); wsum += p.blend.x; }
    [branch] if (p.blend.z > kTriAxisMinW) { c += (half3)(p.blend.z * tex.SampleGrad(sampler_linear_wrap, p.uvZ, p.dxZ, p.dyZ).rgb); wsum += p.blend.z; }
    return c * (half)rcp(max(wsum, 1e-4f));
}

half2 DetailTriNormal(Texture2D tex, DetailTriProj p)
{
    half2 n = 0;
    float wsum = 0.0f;
    [branch] if (p.blend.y > kTriAxisMinW) { n += (half2)(p.blend.y * tex.SampleGrad(sampler_linear_wrap, p.uvY, p.dxY, p.dyY).rg); wsum += p.blend.y; }
    [branch] if (p.blend.x > kTriAxisMinW) { n += (half2)(p.blend.x * tex.SampleGrad(sampler_linear_wrap, p.uvX, p.dxX, p.dyX).rg); wsum += p.blend.x; }
    [branch] if (p.blend.z > kTriAxisMinW) { n += (half2)(p.blend.z * tex.SampleGrad(sampler_linear_wrap, p.uvZ, p.dxZ, p.dyZ).rg); wsum += p.blend.z; }
    return n * (half)rcp(max(wsum, 1e-4f));
}

// Solid rainbow per CDLOD node level — shared by DIAG 20 and the debug wireframe.
float3 LodLevelColor(uint lodLevel)
{
    static const float3 kLodColors[8] = {
        float3(1.00, 0.10, 0.10), // 0 finest  - red
        float3(1.00, 0.55, 0.05), // 1         - orange
        float3(1.00, 0.95, 0.10), // 2         - yellow
        float3(0.20, 0.90, 0.20), // 3         - green
        float3(0.10, 0.85, 0.85), // 4         - cyan
        float3(0.20, 0.35, 1.00), // 5         - blue
        float3(0.65, 0.15, 0.90), // 6         - purple
        float3(1.00, 1.00, 1.00), // 7 coarsest- white
    };
    return kLodColors[min(lodLevel, 7u)];
}

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    // ── DEBUG WIREFRAME (terrainWireframe != 0) — see ShaderInterop_CDLODTerrain.h ────────
    // 1 = the solid underlay (dim LOD colour, so the pixels between the lines are defined and
    // the ring structure still reads), 2 = the wireframe overlay draw (full LOD colour). Before
    // anything else: no VT, no lighting, nothing but the node level from the VS. Uniform branch
    // (CB constant), so the derivatives below are unaffected on the normal path.
    [branch]
    if (terrainWireframe != 0)
    {
        const float3 c = LodLevelColor(input.lodLevel);
        return float4(c * ((terrainWireframe == 2) ? 1.0 : 0.22), 1.0);
    }

    float2 uv = input.terrainUV;

    // Anti-tiling technique gates (TERRAIN DEBUG cycle).
    bool atMacro  = (antiTilingMode == 1) || (antiTilingMode == 4);
    bool atDecals = (antiTilingMode == 2) || (antiTilingMode == 4);
    // Anti-tiling C is DETAIL-ONLY (the VT bake has no dual-frequency pass), so while it is on the
    // near field shows a ~2.4x larger tile than the far field and the scale visibly shifts across
    // the detail fade. terrainProfileFlags bit 4 (TERRAIN DEBUG "DETAIL DUAL-FREQ", off by default)
    // suppresses it so detail and VT share one mapping at every distance.
    bool atDetail = ((antiTilingMode == 3) || (antiTilingMode == 4)) &&
                    ((terrainProfileFlags & 16u) == 0u);
    // Centered world XZ: shared by detail dual-freq, macro tint and decals. Smaller
    // magnitude than terrainUV*span ([0,~8km]) → the FBM gradient hash keeps precision
    // far from origin (was the source of blocky "hard-cut" decal spots at the map edges).
    float2 worldXZc = input.worldPos.xz;

    float wetness = 0.0f;
    if (wetmapTexIndex >= 0)
    {
        Texture2D<float4> wetTex = bindless_textures[descriptor_index(wetmapTexIndex)];
        wetness = saturate(wetTex.SampleLevel(sampler_linear_clamp, uv, 0).r);
    }

    // Compute LOD once — reuse for feedback, VT sampling, detail fade, decals, ore
    float2 duvdx = ddx_coarse(uv);
    float2 duvdy = ddy_coarse(uv);
    float2 scaledDx = duvdx * vtVirtualImageDim;
    float2 scaledDy = duvdy * vtVirtualImageDim;
    float maxD = max(dot(scaledDx, scaledDx), dot(scaledDy, scaledDy));
    float maxLod = (float)(vtMaxNonPackedLod + SVT_PACKED_MIP_COUNT);
    float lod = clamp(0.5f * log2(max(maxD, 1e-8f)), 0.0f, maxLod);

    // World metres covered by one screen pixel — the footprint the medium-scale macro
    // variation (TerrainMacroMidTint) band-limits its octaves by. Same quantity the VT
    // bake uses (its page texel size), so near/far fields fade the same octaves. Taken
    // here in uniform flow: TerrainMacroTint runs inside a [branch] below, where
    // derivatives are illegal.
    const float terrainPixelWorldM = max(
        max(length(duvdx * float2(terrainWorldSizeX, terrainWorldSizeZ)),
            length(duvdy * float2(terrainWorldSizeX, terrainWorldSizeZ))), 1e-3f);

    // ── MAP-SIZE-INVARIANT DETAIL METRIC ────────────────────────────────────────────────
    // `lod` above is the VIRTUAL TEXTURE mip: its texel density is vtVirtualImageDim/worldSize,
    // and vtVirtualImageDim is a FIXED authoring constant — so a bigger map (larger xzScale at the
    // same heightmap/VT resolution) drops `lod` by log2(scale) everywhere. Anything gated on `lod`
    // (the detail layer below) then stretches its world-space reach by the SAME factor, which is
    // why frame time used to scale with map size even though CDLOD geometry does not (leafSize and
    // every lodRange are multiplied by xzScale, so node count / screen triangle density are
    // scale-invariant by construction).
    //
    // The detail layer's real question is "how many DDS material texels fit in this pixel", and
    // THAT is map-size independent: vtMaterialTilingScale = materialTilingScale * xzScale, so the
    // physical size of one material repeat (worldSize / vtMaterialTilingScale) stays constant.
    // Derive the fade LOD from matUV derivatives (units = material repeats) instead — it is the
    // honest DDS mip and it does not move when xzScale changes.
    float2 matUVFade = uv * vtMaterialTilingScale;
    float2 matFadeDx = ddx_coarse(matUVFade);
    float2 matFadeDy = ddy_coarse(matUVFade);
    // Nominal material DDS resolution. Drives the detail fade SHAPE, and the near half of the
    // texel-density checker below. Now published by the CPU (CB vtDetailTexDim) instead of being
    // hard-coded at 512: the terrain has its OWN texture-quality folder, and "Maximum" loads a
    // 1024 set — a stale 512 here would put the detail crossfade a whole material mip off and
    // make the checker read half the real density. Guarded so a zero-filled CB (an older save of
    // the constant buffer, a debug path that never fills it) still behaves like the old code.
    const float kDetailTexDim = (vtDetailTexDim > 1.0f) ? vtDetailTexDim : 512.0f;
    float matFadeD  = max(dot(matFadeDx, matFadeDx), dot(matFadeDy, matFadeDy));
    float detailLod = 0.5f * log2(max(matFadeD * (kDetailTexDim * kDetailTexDim), 1e-8f));
    // Material cells (one texture repeat) covered by this pixel — drives the stochastic-VT gate.
    float matCellPx = sqrt(max(matFadeD, 1e-12f));

    // VT sampling/feedback LOD bias (vtLodBias, CB — live TERRAIN DEBUG slider) — request &
    // sample mips COARSER than the derivative-ideal LOD. The near field otherwise pins LOD0
    // virtual tiles across the whole 8 km map (TERRAIN DEBUG mode 7 = almost all blue), thrashing
    // the resident tile pool. Biasing up cuts resident fine-tile demand ~4× per +1. The detail
    // layer below is driven by the UNBIASED `lod`, so close-up sharpness is preserved and the bias
    // is hidden up close — only mid/far VT gets softer. 0 = disable.
    float vtLod = clamp(lod + vtLodBias, 0.0f, maxLod);

    // ── COARSE VT STEP (two discrete tile levels) ───────────────────────────────────────────────
    // Pipeline stage: Pixel Shader. `lod` above is continuous, so it gains a whole mip every time
    // screen texel density doubles — on a city camera that is a coarser tile every few dozen metres
    // of pull-back, and every one of those steps re-blurs the VT normal/AO, which reads as the
    // terrain changing height. This collapses the ramp into ONE switch keyed on WORLD DISTANCE
    // (angle-independent, unlike a texel-density metric): near field = untouched auto LOD, far
    // field = a single pinned coarse mip, with a narrow crossfade in between.
    //
    // The crossfade needs no extra sampling: vtLod stays fractional through the band and ResolveVT
    // already lerps mip N <-> N+1 by frac(lod), so the transition is seam-free for free.
    //
    // max(): the pin only ever COARSENS. The atlas is read with SampleLevel (no mip chain of its
    // own), so forcing a mip finer than minification demands would alias/shimmer on the horizon —
    // past the distance where the auto LOD overtakes vtCoarseLod, the auto LOD wins.
    [branch]
    if (vtCoarseDistEnd > 0.0f)
    {
        float camDistC = distance(input.worldPos, GetCamera().position);
        float tC = saturate((camDistC - vtCoarseDistStart) /
                            max(vtCoarseDistEnd - vtCoarseDistStart, 0.0001f));
        tC = tC * tC * (3.0f - 2.0f * tC);   // smoothstep — soften both ends of the band
        float coarseTarget = max(vtLod, vtCoarseLod);
        vtLod = clamp(lerp(vtLod, coarseTarget, tC), 0.0f, maxLod);
    }

    // Debug hard override (TERRAIN DEBUG "VT FORCED LOD" slider): pins the VT sampling AND
    // feedback-request LOD to a fixed value everywhere, bypassing both the derivative-driven
    // auto `lod` and `vtLodBias`. Overriding `vtLod` itself (used below by both the feedback
    // request and every atlas resolve/sample) is enough — one knob, no separate code paths.
    // -1 = auto/off (default terrain behavior).
    if (vtForcedLod >= 0.0f)
        vtLod = clamp(vtForcedLod, 0.0f, maxLod);

    // VT feedback — request the (biased) mip at the true terrain UV
    if (vtResidencyDescriptor >= 0)
    {
        uint reqMip = (uint)vtLod;
        uint2 fbSize = uint2(feedbackMapSize);
        uint2 fbPx   = min(uint2(saturate(uv) * feedbackMapSize), fbSize - 1u);
        InterlockedMin(g_feedbackMap[fbPx], reqMip);
    }

    // ── DETAIL COVERAGE (computed HERE, before the VT sample) ───────────────────────────────
    // Hoisted out of the detail-layer block below because the VT-side POM needs it: the two POM
    // paths are mutually exclusive (detail POM already displaces every close-up sample), so the
    // VT march only runs on the share of the pixel the detail layer does NOT cover. Without this
    // the near field would pay for both marches for no visible gain.
    // detailFade = 1 when detailLod <= blendStart (close), 0 when detailLod >= blendEnd (far);
    // driven by detailLod (material-DDS mip), NOT the VT `lod` — see MAP-SIZE-INVARIANT above.
    float detailFade = 0.0f;
    [branch]
    if (vtDetailBlendmapDesc >= 0 && vtDetailMaterialBufDesc >= 0)
    {
        detailFade = 1.0f - saturate(
            (detailLod - vtDetailBlendStart) /
            max(vtDetailBlendEnd - vtDetailBlendStart, 0.0001f));

        // WORLD-DISTANCE leash (TERRAIN DEBUG "DETAIL DIST START/END", metres; <=0 = off).
        // detailLod is a TEXEL-DENSITY metric: looking along the ground keeps density high out to
        // the horizon, so the mip band alone can leave the expensive layer covering most of the
        // screen. Take the MIN of the two fades so the layer can be pinned to "only within N m of
        // the camera" regardless of view angle.
        [branch]
        if (vtDetailDistEnd > 0.0f)
        {
            float camDist  = distance(input.worldPos, GetCamera().position);
            float distFade = 1.0f - saturate(
                (camDist - vtDetailDistStart) /
                max(vtDetailDistEnd - vtDetailDistStart, 0.0001f));
            detailFade = min(detailFade, distFade);
        }
    }

    // -------------------------------------------------------------------------
    // Tangent basis (TBN) — STABLE world-axis construction.
    //
    // terrainUV maps LINEARLY to world XZ (VS: terrainUV = (worldXZ - min)/size),
    // so the tangent frame is simply the world X/Z axes projected onto the surface.
    //
    // The previous version reconstructed T/B from screen-space derivatives of
    // terrainUV via 1/det(d(terrainUV)). Over this 8 km terrain terrainUV spans
    // [0,1] across ~8066 m, so up close d(terrainUV)/d(pixel) ≈ 1e-6 and
    // det ≈ 1e-12 — far below float32 precision. The tangent DIRECTION then became
    // numerical noise that changed every frame → the normal-mapped surface flickered
    // ("black bands" up close; gone in diag mode 12 / geometric normal; GSAA could not
    // fix it because the noise is temporal, not spatial). World-axis projection has no
    // such precision dependency and reproduces the prior handedness (T≈+worldX, B≈−worldZ).
    //
    // Computed before the VT sample (it used to sit after) because the VT-side POM below needs
    // the tangent frame to build the view ray; nothing in it depends on the sampled maps.
    // -------------------------------------------------------------------------
    float3 N = normalize(input.normal);
    // Robust world-axis tangent: project +worldX onto the surface. If N is nearly
    // parallel to worldX (near-vertical X-facing cliffs) that projection collapses to
    // ~0 and normalize() returns NaN — a single NaN pixel then poisons its 2x2 quad via
    // the GSAA ddx/ddy(surf.N) below and spreads through TAA → black terrain. Fall back
    // to +worldZ as the reference there so T stays well-defined for ANY slope. For all
    // normal/flat terrain (|N.x|<0.99) refAxis is still +worldX, so T≈+worldX, B≈−worldZ —
    // bit-identical to before (handedness + normal-map orientation unchanged).
    float3 refAxis = (abs(N.x) < 0.99) ? float3(1.0, 0.0, 0.0) : float3(0.0, 0.0, 1.0);
    float3 T = normalize(refAxis - N * dot(N, refAxis));
    float3 B = normalize(cross(N, T));                      // ≈ −worldZ — matches prior basis

    // All 3 atlases share dims → resolve rcp once, reuse across the POM march and every map.
    float2 atlasDim; vtAlbedo.GetDimensions(atlasDim.x, atlasDim.y);
    float2 atlas_dim_rcp = rcp(atlasDim);

    // ── VT-SIDE PARALLAX ────────────────────────────────────────────────────────────────────
    // Raymarch the height baked into the VT surface alpha and shift the terrain UV used for the
    // atlas reads (feedback above deliberately keeps the TRUE uv, so residency tracks the real
    // surface). Gated by texel density: past ~2 mips of minification a VT texel is smaller than a
    // pixel, the offset is sub-pixel and the march is pure cost.
    // terrainProfileFlags bit 3 (sweep: "skip the atlas read") also skips the march — otherwise the
    // step would still pay for it and misprice the atlas.
    float2 uvVT = uv;
    [branch]
    if (terrainParallaxScale > 0.0001f && vtResidencyDescriptor >= 0 &&
        (terrainProfileFlags & 8u) == 0u)
    {
        const float kVtPomLodStart = 0.5f;   // full-strength parallax below this VT mip
        const float kVtPomLodEnd   = 2.0f;   // fully faded out above it
        float pomFade = (1.0f - smoothstep(kVtPomLodStart, kVtPomLodEnd, vtLod)) *
                        (1.0f - detailFade);
        [branch]
        if (pomFade > 0.01f)
        {
            VTCoord ch = ResolveVT(uv, vtLod, atlas_dim_rcp);
            float3 Vw  = normalize(GetCamera().position - input.worldPos);
            float3 Vts = float3(dot(Vw, T), dot(Vw, B), dot(Vw, N));
            // material UV -> terrain UV, including the bake's V flip (uv2 = (uv.x, 1-uv.y)*tiling)
            float2 uvPerMat = float2(1.0f, -1.0f) / max(vtMaterialTilingScale, 1e-4f);
            uvVT += TerrainPOM_VT(vtSurface, ch, uvPerMat, Vts,
                                  terrainParallaxScale * pomFade, terrainParallaxLayers);
        }
    }

    half4 albedo;
    half4 normalSample;
    half4 surfaceSamp;

    // terrainProfileFlags bit 3: the sweep skips the atlas read (falls through to the flat
    // constants below) to price the VT resolve/sample. The feedback write above is left alone
    // on purpose — killing it would let residency decay during the step.
    if (vtResidencyDescriptor >= 0 && (terrainProfileFlags & 8u) == 0u)
    {
        // Stochastic tiling only pays off while a material cell is bigger than a couple of pixels.
        // Past that the cell is sub-pixel, its random offset is invisible, yet EVERY pixel lands on
        // a cell boundary so all 4 bilinear weights clear kMinW → 4 ResolveVT + 24 atlas taps for a
        // pattern nobody can resolve. matCellPx is derivative-driven, so this gate follows the
        // camera, not the map size. Far field falls back to the plain 1-resolve path (3× cheaper).
        // terrainProfileFlags bit 0: the cost-breakdown sweep forces the plain path so the
        // stochastic sample can be priced (it has no other runtime switch).
        if (vtMaterialTilingScale > 0.5f && matCellPx < 0.5f && (terrainProfileFlags & 1u) == 0u)
        {
            // Stochastic bilinear blend: seamless on any wrap-seamless texture. Avoids 90-deg
            // rotation which creates directional seams on textures only seamless in standard
            // orientation. One resolve per cell, shared across albedo/normal/surface.
            SampleVT_Stochastic3(uvVT, vtMaterialTilingScale, vtLod, atlas_dim_rcp,
                                 albedo, normalSample, surfaceSamp);
        }
        else
        {
            VTCoord c    = ResolveVT(uvVT, vtLod, atlas_dim_rcp);
            albedo       = SampleVTAtlas(vtAlbedo,  c);
            normalSample = SampleVTAtlas(vtNormal,  c);
            surfaceSamp  = SampleVTAtlas(vtSurface, c);
        }
    }
    else
    {
        albedo       = half4(0.4h, 0.35h, 0.25h, 1.0h);
        normalSample = half4(0.5h, 0.5h, 1.0h, 1.0h);
        surfaceSamp  = half4(1.0h, 0.7h, 0.0h, 1.0h);
    }

    // 0=VT atlas, 1=detail BASECOLORMAP dominant, 2=procedural gray
    uint diagAlbedoSrc = (vtResidencyDescriptor >= 0) ? 0u : 2u;

    // OVERLAY BAKE bookkeeping (CB vtOverlaysBaked, socrep perf 2026-09-24): the VT values as
    // sampled and the detail layer's raw contribution, so macro tint / decals / ore can be applied
    // to the DETAIL part only — the VT tiles already carry them (see the block after the detail
    // layer).
    const half3 vtAlbedoBase = albedo.rgb;
    const half2 vtNormalBase = normalSample.rg;
    half3 detailAlbedoRaw   = half3(0.0h, 0.0h, 0.0h);
    half2 detailNormalRaw   = half2(0.5h, 0.5h);
    bool  detailAlbedoValid = false;
    bool  detailNormalValid = false;

    // =========================================================================
    // DETAIL LAYER — bypass VT for close-up full-res DDS sampling
    // At low VT LOD (close camera), VT resolution is limited to
    // vtVirtualImageDim/vtMaterialTilingScale px per material repeat.
    // This layer samples DDS textures directly to restore full DDS sharpness.
    // =========================================================================
    [branch]
    if (vtDetailBlendmapDesc >= 0 && vtDetailMaterialBufDesc >= 0)
    {
        // detailFade (mip band + optional world-distance leash) is computed ABOVE, before the VT
        // sample, because the VT-side POM is gated on it — see the DETAIL COVERAGE block.
        [branch]
        if (detailFade > 0.001f)
        {
            Texture2DArray bmap = bindless_textures2DArray[descriptor_index(vtDetailBlendmapDesc)];
            ByteAddressBuffer matBuf = bindless_buffers[descriptor_index(vtDetailMaterialBufDesc)];

            // Material UV: no rotation — blendmap variety provides sufficient close-up
            // variation and rotation causes visible seams on non-fully-seamless textures.
            // The wrap sampler handles tiling; ddx/ddy are computed from the plain UV.
            float2 matUV = float2(uv.x, 1.0f - uv.y) * vtMaterialTilingScale;
            float2 matDx = ddx(matUV);
            float2 matDy = ddy(matUV);
            const float2 matUVBase = matUV;   // pre-POM — the triplanar side planes key off this

            // Anti-tiling C: detail dual-frequency blend. Sample each material a 2nd time at
            // a different (non-integer-ratio) scale and lerp by a low-freq mask, so the obvious
            // base repeat is dissolved up close. Computed once; only the dominant material's
            // color sample is doubled (guarded by atDetail), so cost stays bounded.
            // Ratio + mask come from terrainFBM.hlsli, SHARED with the VT bake
            // (terrainVirtualTextureUpdateCS): the far field now dissolves the repeat with the very
            // same field, so nothing shifts scale or pattern across the detail→VT crossfade.
            const float kDetailFreq2 = kTerrainDualFreqRatio;
            float2 matUV2 = matUV * kDetailFreq2;
            float2 matDx2 = matDx * kDetailFreq2;
            float2 matDy2 = matDy * kDetailFreq2;

            // Dual-frequency (anti-tiling C) doubles the colour tap of EVERY blended material and
            // adds a 3-octave FBM mask. Its whole point is dissolving the repeat you can see up
            // close; out at the fade edge the base repeat is already sub-pixel, so it buys nothing
            // there while still costing full price. Restrict it to the near half of the band.
            // CHEAP DETAIL (CB vtDetailCheap) — keep the texel density, drop everything that
            // multiplies the sample count for it (see the CB comment for the arithmetic).
            const bool cheapDetail = (vtDetailCheap != 0);
            // Weight cutoff for a material to be sampled at all. 2% in full mode; 8% in cheap mode
            // cuts a typical pixel from ~5 contributors to ~2. Both are auto-renormalized by
            // accum_color below, so raising it shifts weight to the survivors rather than biasing.
            const float wCut = cheapDetail ? 0.08f : 0.02f;

            const bool atDetailNear = atDetail && (detailFade > 0.5f) && !cheapDetail;
            half detailMixT = 0.5h;
            [branch]
            if (atDetailNear)
            {
                detailMixT = (half)TerrainDualFreqMix(worldXZc); // ~33 m blend mask, [0.25,0.75]
            }

            // Triplanar exists to stop texels smearing on steep slopes — visible up close, not at
            // the far edge of the detail band where the surface is a few pixels tall. Collapse to
            // the plain top-down projection there: 1 SampleGrad per material instead of up to 3.
            const bool triplanarNear = (detailFade > 0.35f) && !cheapDetail;

            // Surface weights: layers 0-3 primary + layers 4-7 variants.
            // Layout matches VT CS: sw[sj] → material_lookup_index = biome*8 + sj
            // 0=base, 1=base_var, 2=slope, 3=slope_var,
            // 4=low,  5=low_var,  6=high,  7=high_var
            // Same B-spline reconstruction as the VT bake — with bilinear here the near field
            // would show the 8 m staircase edge the far field no longer has, and the edge would
            // visibly change shape across the detail→VT crossfade.
            const BlendmapBSpline bms = BlendmapBSplineSetup(bmap, uv);
            float sw[8] = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
            sw[0] = BlendmapSampleBSpline(bmap, bms, 0); // base
            sw[2] = BlendmapSampleBSpline(bmap, bms, 1); // slope
            sw[4] = BlendmapSampleBSpline(bmap, bms, 2); // low
            sw[6] = BlendmapSampleBSpline(bmap, bms, 3); // high

            // Variant weights (layers 4-7 in blendmap → sw slots 1,3,5,7)
            [branch]
            if (vtDetailBlendmapLayerCount >= 8)
            {
                sw[1] = BlendmapSampleBSpline(bmap, bms, 4); // base_var
                sw[3] = BlendmapSampleBSpline(bmap, bms, 5); // slope_var
                sw[5] = BlendmapSampleBSpline(bmap, bms, 6); // low_var
                sw[7] = BlendmapSampleBSpline(bmap, bms, 7); // high_var
            }

            // Normalize all 8 weights together — mirrors VT CS normalization
            float st = sw[0]+sw[1]+sw[2]+sw[3]+sw[4]+sw[5]+sw[6]+sw[7] + 1e-4f;
            [unroll] for (uint k = 0; k < 8; k++) sw[k] /= st;

            // Biome weights (layers 8-11), fallback to temperate if unavailable
            float wb0 = 0, wb1 = 0, wb2 = 1, wb3 = 0;
            [branch]
            if (vtDetailBlendmapLayerCount >= 12)
            {
                wb0 = BlendmapSampleBSpline(bmap, bms,  8);
                wb1 = BlendmapSampleBSpline(bmap, bms,  9);
                wb2 = BlendmapSampleBSpline(bmap, bms, 10);
                wb3 = BlendmapSampleBSpline(bmap, bms, 11);
                float bt = wb0 + wb1 + wb2 + wb3 + 1e-4f;
                wb0 /= bt; wb1 /= bt; wb2 /= bt; wb3 /= bt;
            }

            float bw[4] = { wb0, wb1, wb2, wb3 };

            // Special paint-only materials (layers 12-14: gravel/dirt/sand). Brush-only —
            // never written by procedural biome generation. Not renormalized against the grid:
            // gridScale below shrinks the 32-material grid's contribution so the special
            // materials properly REPLACE it (gridScale + specTotal == 1) instead of adding on top.
            float specW[3] = { 0.0f, 0.0f, 0.0f };
            [branch]
            if (vtDetailBlendmapLayerCount >= 15)
            {
                specW[0] = BlendmapSampleBSpline(bmap, bms, 12); // gravel
                specW[1] = BlendmapSampleBSpline(bmap, bms, 13); // dirt
                specW[2] = BlendmapSampleBSpline(bmap, bms, 14); // sand
            }
            float specTotal = saturate(specW[0] + specW[1] + specW[2]);
            float gridScale = 1.0f - specTotal;

            // -----------------------------------------------------------------
            // Parallax Occlusion Mapping: offset the detail UVs by the DOMINANT
            // material's displacement depth. Runs once per pixel (single march),
            // faded out with the detail layer so it never pops at the far seam.
            // Skipped in cheap mode — a raymarch is the opposite of what that mode is for.
            // -----------------------------------------------------------------
            [branch]
            if (terrainParallaxScale > 0.0001f && !cheapDetail)
            {
                // Dominant material (grid biome×surface OR special gravel/dirt/sand) = the one
                // carrying the depth. Grid candidates are scaled by gridScale so a fully-painted
                // special material (gridScale≈0) always wins, matching the visible surface.
                float bestW = 0.0f; uint bestMat = 0u; bool haveBest = false;
                [unroll] for (uint pbi = 0; pbi < 4; ++pbi)
                {
                    [branch] if (bw[pbi] < 0.002f) continue;
                    [unroll] for (uint psj = 0; psj < 8; ++psj)
                    {
                        float pw = bw[pbi] * sw[psj] * gridScale;
                        if (pw > bestW) { bestW = pw; bestMat = pbi * 8u + psj; haveBest = true; }
                    }
                }
                [unroll] for (uint psi = 0; psi < 3; ++psi)
                {
                    [branch] if (specW[psi] < 0.002f) continue;
                    if (specW[psi] > bestW) { bestW = specW[psi]; bestMat = 32u + psi; haveBest = true; }
                }

                [branch]
                if (haveBest)
                {
                    uint pmIdx = matBuf.Load(vtDetailMaterialBufOffset + bestMat * 4u);
                    ShaderMaterial pmat = load_material(pmIdx);
                    [branch]
                    if (pmat.textures[DISPLACEMENTMAP].IsValid())
                    {
                        Texture2D pdisp = bindless_textures[
                            descriptor_index(pmat.textures[DISPLACEMENTMAP].texture_descriptor)];
                        float3 Vw  = normalize(GetCamera().position - input.worldPos);
                        float3 Vts = float3(dot(Vw, T), dot(Vw, B), dot(Vw, N));
                        float  pScale = terrainParallaxScale * detailFade; // fade with detail
                        float2 pOff = TerrainPOM(pdisp, matUV, matDx, matDy,
                                                 Vts, pScale, terrainParallaxLayers);
                        matUV  += pOff;
                        matUV2  = matUV * kDetailFreq2; // keep dual-freq sample aligned
                    }
                }
            }

            // ---- Triplanar projections (built AFTER POM so uvY carries the offset) ----------
            // triFreq = repeats per world meter, matching matUV's horizontal density AND the VT
            // bake, so the near (detail) and far (VT) triplanar mappings line up seamlessly.
            // ddx/ddy of the world projections are taken in UNIFORM flow (worldPos always valid,
            // no branch) — required for legal derivatives; the CB flag only gates the weights.
            // Horizontal axis comes from matUVBase, NOT from raw worldPos.xz: the bake builds its
            // side planes as (uv2.y, vCoord) / (uv2.x, vCoord) with uv2 = (uv.x, 1-uv.y)*tiling —
            // i.e. the Z axis runs MIRRORED and phase-shifted relative to world Z. Keying the PS
            // off worldPos.zy matched the frequency but not the phase/handedness, so on slopes the
            // material visibly slid and flipped as the detail layer crossfaded into the VT.
            float triFreq = vtMaterialTilingScale / max(terrainWorldSizeX, 1.0f);
            float  vCoord = input.worldPos.y * triFreq;          // shared vertical axis (== bake)
            float  vCdx = ddx(vCoord), vCdy = ddy(vCoord);
            float2 tpWX = float2(matUVBase.y, vCoord);   // X-plane: (worldZ mirrored, worldY)
            float2 tpWZ = float2(matUVBase.x, vCoord);   // Z-plane: (worldX,          worldY)
            float2 tpWXdx = float2(matDx.y, vCdx), tpWXdy = float2(matDy.y, vCdy);
            float2 tpWZdx = float2(matDx.x, vCdx), tpWZdy = float2(matDy.x, vCdy);

            float3 tpBlend = float3(0, 1, 0);            // default = pure top-down (planar)
            [branch]
            if (vtTriplanarEnabled != 0 && triplanarNear)
            {
                float3 tb = pow(abs(N), max(vtTriplanarSharpness, 1.0f));
                tpBlend = tb / (tb.x + tb.y + tb.z + 1e-5f);
            }

            DetailTriProj tp;
            tp.uvY = matUV;  tp.dxY = matDx;   tp.dyY = matDy;
            tp.uvX = tpWX;   tp.dxX = tpWXdx;  tp.dyX = tpWXdy;
            tp.uvZ = tpWZ;   tp.dxZ = tpWZdx;  tp.dyZ = tpWZdy;
            tp.blend = tpBlend;

            // Second frequency (anti-tiling C) — same triplanar basis scaled by kDetailFreq2.
            DetailTriProj tp2 = tp;
            tp2.uvY = matUV2; tp2.dxY = matDx2;           tp2.dyY = matDy2;
            tp2.uvX = tpWX * kDetailFreq2; tp2.dxX = tpWXdx * kDetailFreq2; tp2.dyX = tpWXdy * kDetailFreq2;
            tp2.uvZ = tpWZ * kDetailFreq2; tp2.dxZ = tpWZdx * kDetailFreq2; tp2.dyZ = tpWZdy * kDetailFreq2;

            half3 detail_color  = 0;
            // MUST start at 0 (a weight accumulator, like detail_color), NOT 0.5. It is summed
            // as detail_normal += w*n then divided by accum_normal below. Seeding it with the
            // 0.5 "flat encoded normal" added a spurious +0.5/Σw bias, pushing the decoded RG
            // toward ~1.0 → tsNormal.xy ≈ +1 → the shading normal was yanked hard toward a fixed
            // world direction. With the sun high (~midday) NdotL on that tilted normal collapses,
            // so the near field (where the detail layer is active) read pitch-black ("night"
            // terrain) while the far field — VT normal only, no detail — stayed correctly lit.
            half2 detail_normal = half2(0.0h, 0.0h);
            half  accum_color   = 0;
            half  accum_normal  = 0;

            // 4 biomes × 8 surface slots = 32 combos, matching VT CS layout exactly.
            // sj IS the direct material buffer index: lookup = biome*8 + sj
            // Weight cutoff `wCut` (0.02 full / 0.08 cheap): each surviving combo costs up to 9
            // SampleGrad (3 triplanar axes × color, ×2 for dual-freq, + 3 for normal) plus a
            // load_material — 1 in cheap mode. detail_color/detail_normal are normalized by
            // accum_color/accum_normal below, so dropping a weak contributor is auto-renormalized
            // — it is a cost cut, not a bias.
            // Ground zones — the SAME evaluation as the VT bake (world XZ = terrainWorldMin + uv*size
            // there; the pixel's own world position here), so the zones do not jump at the crossfade.
            const GroundZones gzD = GZ_Evaluate(worldXZc, uv);
            float4 zoneMatW = 0;   // absolute weights: real zone materials (slots 35..37) + forest podzol (33)
            for (uint bi = 0; bi < 4; ++bi)
            {
                [branch]
                if (bw[bi] < wCut) continue;

                float swz[8];
                [unroll] for (uint zk = 0; zk < 8; ++zk) swz[zk] = sw[zk];
                GroundZones gzB = gzD;   // scaled to the legacy (non-material) remainder
                float4 zoneMat;
                GZ_ApplyWeights(swz, bi, gzB, zoneMat);
                zoneMatW += bw[bi] * zoneMat * gridScale;

                for (uint sj = 0; sj < 8; ++sj)
                {
                    [branch]
                    if (swz[sj] < wCut) continue;

                    half w = (half)(bw[bi] * swz[sj] * gridScale);
                    uint lookup = bi * 8u + sj;
                    uint matIdx = matBuf.Load(vtDetailMaterialBufOffset + lookup * 4u);
                    ShaderMaterial mat = load_material(matIdx);

                    [branch]
                    if (mat.textures[BASECOLORMAP].IsValid())
                    {
                        Texture2D colTex = bindless_textures[
                            descriptor_index(mat.textures[BASECOLORMAP].texture_descriptor)];
                        half3 c = DetailTriColor(colTex, tp);
                        [branch]
                        if (atDetailNear)
                        {
                            half3 c2 = DetailTriColor(colTex, tp2);
                            c = lerp(c, c2, detailMixT);
                        }
                        c *= (half3)GZ_AlbedoTint(bi, sj, gzB);
                        detail_color = mad(w, c, detail_color);
                        accum_color += w;
                    }

                    // Cheap mode drops the detail NORMAL entirely (up to 3 more SampleGrad per
                    // material). The VT normal survives, and it is the low-frequency shape that
                    // actually reads at these distances — what is lost is sub-material relief.
                    [branch]
                    if (!cheapDetail && mat.textures[NORMALMAP].IsValid())
                    {
                        Texture2D nrmTex = bindless_textures[
                            descriptor_index(mat.textures[NORMALMAP].texture_descriptor)];
                        half2 n = DetailTriNormal(nrmTex, tp);
                        detail_normal = mad(w, n, detail_normal);
                        accum_normal += w;
                    }
                }
            }

            // Real ground-zone materials (buffer slots 35..37) — same weights and UV scale as the VT
            // bake. The projection is the shared one scaled by the material's own UV multiplier
            // (derivatives too, so SampleGrad picks the matching mip).
            [loop]
            for (uint zi = 0; zi < GZ_ZONE_WEIGHT_COUNT; ++zi)
            {
                [branch]
                if (zoneMatW[zi] < wCut) continue;

                const float zs = max(groundZoneMatUVScale[zi], 0.01f);
                DetailTriProj ztp = tp;
                ztp.uvY *= zs; ztp.dxY *= zs; ztp.dyY *= zs;
                ztp.uvX *= zs; ztp.dxX *= zs; ztp.dyX *= zs;
                ztp.uvZ *= zs; ztp.dxZ *= zs; ztp.dyZ *= zs;

                half w = (half)zoneMatW[zi];
                uint matIdx = matBuf.Load(vtDetailMaterialBufOffset + GZ_ZoneMaterialSlot(zi) * 4u);
                ShaderMaterial mat = load_material(matIdx);

                [branch]
                if (mat.textures[BASECOLORMAP].IsValid())
                {
                    Texture2D colTex = bindless_textures[
                        descriptor_index(mat.textures[BASECOLORMAP].texture_descriptor)];
                    half3 c = DetailTriColor(colTex, ztp);
                    [branch]
                    if (atDetailNear)
                    {
                        DetailTriProj ztp2 = ztp;
                        ztp2.uvY *= kDetailFreq2; ztp2.dxY *= kDetailFreq2; ztp2.dyY *= kDetailFreq2;
                        ztp2.uvX *= kDetailFreq2; ztp2.dxX *= kDetailFreq2; ztp2.dyX *= kDetailFreq2;
                        ztp2.uvZ *= kDetailFreq2; ztp2.dxZ *= kDetailFreq2; ztp2.dyZ *= kDetailFreq2;
                        c = lerp(c, DetailTriColor(colTex, ztp2), detailMixT);
                    }
                    detail_color = mad(w, c, detail_color);
                    accum_color += w;
                }

                [branch]
                if (!cheapDetail && mat.textures[NORMALMAP].IsValid())
                {
                    Texture2D nrmTex = bindless_textures[
                        descriptor_index(mat.textures[NORMALMAP].texture_descriptor)];
                    half2 n = DetailTriNormal(nrmTex, ztp);
                    detail_normal = mad(w, n, detail_normal);
                    accum_normal += w;
                }
            }

            // Special materials (gravel/dirt/sand, buffer indices 32-34). Own absolute weight
            // (not renormalized against the grid) — combined with the gridScale applied above,
            // accum_color/accum_normal still sum to ~1 across grid+special.
            [unroll]
            for (uint si = 0; si < 3; ++si)
            {
                [branch]
                if (specW[si] < wCut) continue;   // same cutoff as the grid loop above

                half w = (half)specW[si];
                uint matIdx = matBuf.Load(vtDetailMaterialBufOffset + (32u + si) * 4u);
                ShaderMaterial mat = load_material(matIdx);

                [branch]
                if (mat.textures[BASECOLORMAP].IsValid())
                {
                    Texture2D colTex = bindless_textures[
                        descriptor_index(mat.textures[BASECOLORMAP].texture_descriptor)];
                    half3 c = DetailTriColor(colTex, tp);
                    [branch]
                    if (atDetailNear)
                    {
                        half3 c2 = DetailTriColor(colTex, tp2);
                        c = lerp(c, c2, detailMixT);
                    }
                    detail_color = mad(w, c, detail_color);
                    accum_color += w;
                }

                [branch]
                if (!cheapDetail && mat.textures[NORMALMAP].IsValid())
                {
                    Texture2D nrmTex = bindless_textures[
                        descriptor_index(mat.textures[NORMALMAP].texture_descriptor)];
                    half2 n = DetailTriNormal(nrmTex, tp);
                    detail_normal = mad(w, n, detail_normal);
                    accum_normal += w;
                }
            }

            // Normalize by accumulated weight (handles missing textures gracefully)
            [branch]
            if (accum_color > 0.001h)
            {
                detail_color /= accum_color;
                albedo.rgb = (half3)lerp((float3)albedo.rgb, (float3)detail_color, detailFade);
                if (detailFade > 0.5f) diagAlbedoSrc = 1u; // detail BASECOLORMAP dominant
                detailAlbedoRaw   = (half3)detail_color;
                detailAlbedoValid = true;
            }
            [branch]
            if (accum_normal > 0.001h)
            {
                detail_normal /= accum_normal;
                normalSample.rg = lerp(normalSample.rg, detail_normal, (half)detailFade);
                detailNormalRaw   = (half2)detail_normal;
                detailNormalValid = true;
            }
        }
    }
    // =========================================================================
    // END DETAIL LAYER
    // =========================================================================

    // OVERLAYS BAKED INTO THE VT (CB vtOverlaysBaked): the tiles already carry macro tint, decals
    // and ore, so the far field (no detail layer) skips all three blocks below. Where the detail
    // layer replaced part of the VT sample, the overlays still have to reach THAT part: run them on
    // the raw detail values and recombine afterwards —
    //     lerp(VT_baked, overlays(detail), detailFade) == overlays(lerp(VT, detail, detailFade))
    // because every overlay op (tint multiply, lerp toward a decal/ore sample, normal bump) is
    // affine in the colour it modifies. The VT surface map carries the baked roughness/AO deltas,
    // so surfaceSamp is restored after the near-field pass instead of receiving them twice.
    const bool overlaysBaked   = (vtOverlaysBaked != 0);
    const bool overlayOnDetail = overlaysBaked && detailFade > 0.001f && (detailAlbedoValid || detailNormalValid);
    const bool runOverlays     = !overlaysBaked || overlayOnDetail;
    const half4 surfaceBeforeOverlays = surfaceSamp;
    [branch]
    if (overlayOnDetail)
    {
        albedo.rgb      = detailAlbedoValid ? detailAlbedoRaw : vtAlbedoBase;
        normalSample.rg = detailNormalValid ? detailNormalRaw : vtNormalBase;
    }

    // Anti-tiling A: macro color variation over the (now combined) base albedo. Kept in a
    // variable: the textured decal layers below REPLACE the albedo, so they re-apply it to their
    // own colour (otherwise a moss patch would be the one flat-coloured hole in the variation).
    half3 macroTintAT = 1.0h;
    [branch]
    if (atMacro && runOverlays)
    {
        macroTintAT = TerrainMacroTint(worldXZc, uv, terrainPixelWorldM);
        albedo.rgb *= macroTintAT;
    }

    // =========================================================================
    // TERRAIN MICRO-DETAIL OVERLAY  (see ShaderInterop_TerrainDecal.h for the design)
    //
    // Fills the 5-50 m variation band that neither the material textures (~0.1 m / 64 m repeat)
    // nor the macro tint (600-1400 m) nor the blendmap (8 m per texel, so 8 m blobs) can produce.
    //
    // Structure: THREE shared FBM fields are evaluated once per pixel; each layer picks one,
    // thresholds it, and is then narrowed by slope / height / curvature gates. Layers therefore
    // look unrelated without each paying for its own noise. Gradients of the three fields are
    // taken here too (uniform control flow — required for ddx/ddy) so a texture-less layer can
    // still perturb the normal and read as relief.
    //
    // Kept from the original single-layer version:
    //  - noise from CENTERED world XZ → C0-continuous across LOD seams + stable hash precision
    //  - SampleGrad with the decal's OWN UV gradients → correct mip (no VT-LOD reuse)
    //  - fwidth-based analytic AA on the mask edge → no shimmer at distance
    //  - tiling LINKED to material tile (tileScale × materialWorldTile) → scales with the ground
    // =========================================================================
    [branch]
    if (layerCount > 0 && atDecals && runOverlays)
    {
        const float globalSeed = float(noiseSeed) * 0.0073f;

        // Terrain world span maps [0,1] terrainUV → world meters; (worldUVdx,worldUVdy) is the
        // screen-space gradient of world XZ. We drive both the FBM mask and the decal tiling UV
        // from CENTERED world XZ (worldXZc) instead of terrainUV*span: worldXZc is small and
        // symmetric (±half-extent) so the FBM gradient hash keeps float32 precision at the map
        // edges — fixes the blocky "hard-cut" spots that shifted with the camera far from origin.
        const float2 worldSpan = float2(terrainWorldSizeX, terrainWorldSizeZ);
        const float2 worldUVdx = duvdx * worldSpan; // == d(worldXZ)/dscreen
        const float2 worldUVdy = duvdy * worldSpan;
        // World metres covered by one screen pixel — used to convert screen-space noise
        // gradients into world-space ones for the normal perturbation below.
        const float pixelWorld = max(max(length(worldUVdx), length(worldUVdy)), 1e-4f);

        // Decal tiling is LINKED to the terrain material tiling (like the snow PS), so it
        // follows the MATERIAL TILING slider live. materialWorldTile = world meters per material
        // repeat; each layer's tileScale is a multiple of it (1.0 = same as ground).
        const float materialWorldTile = terrainWorldSizeX / max(vtMaterialTilingScale, 1.0f);

        // ── Domain warp, applied to ALL shared fields ────────────────────────────────────
        // Plain FBM thresholded at a constant produces round, evenly-sized islands — the
        // "cow spots" look. Displacing the sample coordinate by a lower-frequency vector field
        // shears those islands into fingers and inlets for the cost of two extra noise taps
        // TOTAL (not per layer, and not per octave).
        float2 warpP = worldXZc;
        [branch]
        if (decalWarpAmount > 0.001f)
        {
            const float2 wc = worldXZc * decalWarpFrequency;
            warpP += float2(TerrainDecal_GradNoise(wc, globalSeed + 11.3f),
                            TerrainDecal_GradNoise(wc, globalSeed + 71.7f)) * decalWarpAmount;
        }

        // ── The three shared fields ─────────────────────────────────────────────────────
        const float nField[3] = {
            TerrainDecal_FBM(warpP * decalFreqMacro, globalSeed +  0.0f, noiseOctaves),
            TerrainDecal_FBM(warpP * decalFreqMid,   globalSeed + 23.9f, noiseOctaves),
            TerrainDecal_FBM(warpP * decalFreqFine,  globalSeed + 57.1f, noiseOctaves),
        };
        // Screen-space gradients of each field, taken in UNIFORM flow (illegal inside the loop
        // below, which branches per layer). Converted to world space so the derived normal
        // perturbation shrinks naturally with distance instead of aliasing.
        const float2 gField[3] = {
            float2(ddx(nField[0]), ddy(nField[0])) / pixelWorld,
            float2(ddx(nField[1]), ddy(nField[1])) / pixelWorld,
            float2(ddx(nField[2]), ddy(nField[2])) / pixelWorld,
        };

        // Gate inputs. slope/height are free (already interpolated); curvature costs 4 heightmap
        // taps and is therefore computed lazily, only if some layer actually asks for it.
        const float gateSlope  = saturate(1.0f - N.y);   // geometric normal, pre normal-mapping
        const float gateHeight = input.worldPos.y;
        const float camDistDecal = distance(input.worldPos, GetCamera().position);

        float gateCurv = 0.0f;
        bool  curvReady = false;

        for (uint dl = 0; dl < layerCount; dl++)
        {
            TerrainDecalLayer layer = layers[dl];

            // ── Distance fade: kill expensive layers before they turn sub-pixel ──────────
            float distFade = 1.0f;
            [branch]
            if (layer.distFadeEnd > 0.0f)
            {
                distFade = 1.0f - smoothstep(layer.distFadeEnd * 0.7f, layer.distFadeEnd, camDistDecal);
                [branch]
                if (distFade <= 0.001f)
                    continue;
            }

            // ── Mask source ─────────────────────────────────────────────────────────────
            const uint fieldIdx = (layer.flags >> TERRAIN_DECAL_FIELD_SHIFT) & TERRAIN_DECAL_FIELD_MASK;
            float  noiseVal;
            float2 noiseGrad;
            [branch]
            if (fieldIdx == TERRAIN_DECAL_FIELD_OWN)
            {
                // Opt-in private field — only when a layer genuinely needs a frequency the three
                // shared ones do not cover. Its gradient is not available (no derivatives inside
                // this branch), so such a layer cannot perturb the normal.
                noiseVal  = TerrainDecal_FBM(warpP * layer.noiseFrequency,
                                             globalSeed + layer.noiseSeedOffset, noiseOctaves);
                noiseGrad = float2(0.0f, 0.0f);
            }
            else
            {
                // min(): fieldIdx is 0..2 in this branch by construction, but the compiler cannot
                // know that and an unclamped dynamic index into a local array is undefined.
                const uint fi = min(fieldIdx, 2u);
                noiseVal  = nField[fi];
                noiseGrad = gField[fi];
            }

            // FLOW-ALIGNED variant: stretch the coordinate ACROSS the downhill direction so the
            // pattern becomes streaks running down the slope — erosion channels, which no
            // isotropic field can produce. Only for layers that ask (one extra FBM).
            [branch]
            if ((layer.flags & TERRAIN_DECAL_FLAG_FLOW) != 0u)
            {
                // Downhill direction = the horizontal part of the surface normal.
                const float2 down = normalize(float2(N.x, N.z) + float2(1e-5f, 0.0f));
                const float2 side = float2(-down.y, down.x);
                // 6x compression across the flow, none along it.
                const float2 fp = float2(dot(warpP, down), dot(warpP, side) * 6.0f);
                noiseVal  = TerrainDecal_FBM(fp * decalFreqMid,
                                             globalSeed + layer.noiseSeedOffset, noiseOctaves);
                noiseGrad = float2(0.0f, 0.0f);
            }

            [branch]
            if ((layer.flags & TERRAIN_DECAL_FLAG_INVERT) != 0u)
            {
                noiseVal  = 1.0f - noiseVal;
                noiseGrad = -noiseGrad;
            }

            // Analytic edge AA: never let the threshold band fall below one pixel of noise
            // change, so spot borders stay ~1px wide at any distance (kills crawl/shimmer).
            // Upper-clamped so distant spots don't wash out into a uniform tint at the horizon.
            const float aaWidth = clamp(max(layer.noiseEdgeSoftness, fwidth(noiseVal)),
                                        layer.noiseEdgeSoftness, 0.35f);
            float mask = smoothstep(layer.noiseThreshold - aaWidth,
                                    layer.noiseThreshold + aaWidth,
                                    noiseVal) * layer.opacity * distFade;

            // ── Gates: what turns one shared field into unrelated-looking layers ─────────
            [branch]
            if (layer.slopeSoftness > 0.0f)
            {
                const float s = layer.slopeSoftness;
                mask *= smoothstep(layer.slopeMin - s, layer.slopeMin + s, gateSlope) *
                        (1.0f - smoothstep(layer.slopeMax - s, layer.slopeMax + s, gateSlope));
            }
            [branch]
            if (layer.heightSoftness > 0.0f)
            {
                const float s = layer.heightSoftness;
                mask *= smoothstep(layer.heightMin - s, layer.heightMin + s, gateHeight) *
                        (1.0f - smoothstep(layer.heightMax - s, layer.heightMax + s, gateHeight));
            }
            [branch]
            if (abs(layer.curvatureGate) > 0.001f && heightmapIndex >= 0)
            {
                // Laplacian of the heightfield: > 0 on convex ground (ridges, crests), < 0 in
                // gullies. Slope alone cannot tell a broad crest from the flat ground beside it,
                // which is why rock outcrops need this to sit ON ridges rather than around them.
                // Computed at most once per pixel, and only if a layer asks for it.
                [branch]
                if (!curvReady)
                {
                    curvReady = true;
                    Texture2D<float> hmap = bindless_textures_float[descriptor_index(heightmapIndex)];
                    // 24 m step: large enough to ignore heightmap noise, small enough to resolve
                    // the ridges this is meant to find. Expressed in terrain UV.
                    const float kCurvStepM = 24.0f;
                    const float2 hstep = kCurvStepM / float2(max(terrainWorldSizeX, 1.0f),
                                                             max(terrainWorldSizeZ, 1.0f));
                    const float hC = hmap.SampleLevel(sampler_linear_clamp, uv, 0);
                    const float hL = hmap.SampleLevel(sampler_linear_clamp, uv - float2(hstep.x, 0), 0);
                    const float hR = hmap.SampleLevel(sampler_linear_clamp, uv + float2(hstep.x, 0), 0);
                    const float hD = hmap.SampleLevel(sampler_linear_clamp, uv - float2(0, hstep.y), 0);
                    const float hU = hmap.SampleLevel(sampler_linear_clamp, uv + float2(0, hstep.y), 0);
                    // The heightmap stores [0,1]; convert the laplacian to metres, then divide by
                    // the step so the result is a dimensionless curvature (same convention as
                    // SurfaceTerrain::TerrainRidgeConvexity on the CPU side).
                    const float lap = (hC - (hL + hR + hD + hU) * 0.25f) * (heightMax - heightMin);
                    gateCurv = lap / kCurvStepM;
                }
                // Positive curvatureGate selects convex ground (ridges), negative selects gullies.
                // |curvatureGate| is how STRICT the selection is: 1 = only curved ground survives,
                // 0.5 = the layer merely thins out on the wrong curvature.
                const float want = (layer.curvatureGate > 0.0f) ? gateCurv : -gateCurv;
                const float curvSel = smoothstep(0.004f, 0.030f, want);
                mask *= lerp(1.0f, curvSel, saturate(abs(layer.curvatureGate)));
            }

#if DECAL_DEBUG_VISUAL == 1
            albedo.rgb = lerp(albedo.rgb, half3(0.0h, (half)noiseVal, 0.0h), 0.85h);
            continue;
#elif DECAL_DEBUG_VISUAL == 2
            albedo.rgb = lerp(albedo.rgb, half3((half)mask, 0.0h, 0.0h), 0.85h);
            continue;
#endif

            [branch]
            if (mask < 0.003f)
                continue;

            const half hmask = (half)saturate(mask);

            // ── Tint: the cheap layer. MULTIPLIES the albedo instead of replacing it, so the
            // underlying material texture keeps its detail and only its colour shifts. This is
            // what lets scrub/soil/dry-grass layers exist without a single texture asset.
            [branch]
            if (layer.tintStrength > 0.001f)
            {
                albedo.rgb = lerp(albedo.rgb, albedo.rgb * (half3)layer.tintColor,
                                  hmask * (half)layer.tintStrength);
            }

            // ── Textured layers ─────────────────────────────────────────────────────────
            [branch]
            if (layer.albedoDesc >= 0 || layer.normalDesc >= 0)
            {
                // tileScale is relative to the material tile, so decals scale with the ground.
                const float  invTile = 1.0f / max(materialWorldTile * layer.tileScale, 0.01f);
                const float2 decalUV = worldXZc  * invTile;
                const float2 decalDx = worldUVdx * invTile;
                const float2 decalDy = worldUVdy * invTile;

                [branch]
                if (layer.albedoDesc >= 0)
                {
                    Texture2D decalTex = bindless_textures[descriptor_index(layer.albedoDesc)];
                    half3 decalColor = (half3)decalTex.SampleGrad(sampler_linear_wrap, decalUV, decalDx, decalDy).rgb;
                    // Anti-tiling C, same contract as the ground materials (terrainFBM.hlsli) and
                    // keyed on the same flag as the VT bake, so near and far use one pattern.
                    [branch]
                    if (vtDualFreqEnabled != 0)
                    {
                        const float  r  = kTerrainDualFreqRatio;
                        const half3  c2 = (half3)decalTex.SampleGrad(sampler_linear_wrap, decalUV * r,
                                                                     decalDx * r, decalDy * r).rgb;
                        decalColor = lerp(decalColor, c2, (half)TerrainDualFreqMix(worldXZc));
                    }
                    // Anti-tiling A: the decal replaces the albedo, so it carries the macro tint itself.
                    decalColor *= macroTintAT;
                    albedo.rgb = lerp(albedo.rgb, decalColor, hmask);
                }
                [branch]
                if (layer.normalDesc >= 0)
                {
                    Texture2D decalNrm = bindless_textures[descriptor_index(layer.normalDesc)];
                    half2 decalN = (half2)decalNrm.SampleGrad(sampler_linear_wrap, decalUV, decalDx, decalDy).rg;
                    normalSample.rg = lerp(normalSample.rg, decalN,
                                           hmask * (half)max(layer.normalStrength, 0.0f));
                }
            }
            else [branch] if (layer.normalStrength > 0.001f)
            {
                // Texture-less relief: tilt the tangent-space normal along the noise field's own
                // world-space gradient. Costs two mads — the gradient was already taken above —
                // and is what stops a tint-only layer from reading as a flat colour wash.
                // T ~ +worldX and B ~ -worldZ (see the TBN note earlier), hence the sign on .y.
                const half2 bump = half2(noiseGrad.x, -noiseGrad.y) *
                                   (half)(layer.normalStrength * mask);
                normalSample.rg = saturate(normalSample.rg + bump * 0.5h);
            }

            // ── Surface response ────────────────────────────────────────────────────────
            // VT bake layout: R = AO, G = roughness.
            [branch]
            if (abs(layer.roughnessDelta) > 0.001f)
                surfaceSamp.g = saturate(surfaceSamp.g + hmask * (half)layer.roughnessDelta);
            [branch]
            if (abs(layer.aoDelta) > 0.001f)
                surfaceSamp.r = saturate(surfaceSamp.r + hmask * (half)layer.aoDelta);
        }
    }
    // =========================================================================
    // END TERRAIN MICRO-DETAIL OVERLAY
    // =========================================================================

    // =========================================================================
    // ORE OVERLAY — slope-gated, deposit-footprint-masked ore texture layers.
    // Pipeline stage: Pixel Shader (terrainCDLOD_PS.hlsl)
    // =========================================================================
    [branch]
    if (oreLayerCount > 0 && runOverlays)
    {
        float oreSlopeW;
        if (vtDetailBlendmapDesc >= 0)
        {
            oreSlopeW = OreOverlay_SlopeWeight(uv, vtDetailBlendmapDesc);
        }
        else
        {
            // Fallback: derive slope weight from vertex normal (y≈1 flat, y≈0 vertical)
            oreSlopeW = saturate(1.0f - input.normal.y);
        }

        float oreMip = clamp(lod, 0.0f, 7.0f);

        for (uint oi = 0; oi < oreLayerCount; oi++)
        {
            OreOverlayLayer oreLayer = oreLayers[oi];

            float depositPresence = 0.0f;
            [branch]
            if (oreLayer.maskTexIndex >= 0)
            {
                Texture2D oreMaskTex = bindless_textures[descriptor_index(oreLayer.maskTexIndex)];
                depositPresence = oreMaskTex.SampleLevel(sampler_linear_clamp, uv, 0).r;
            }

            [branch]
            if (depositPresence < 0.005f) continue;

            float slopeGate = smoothstep(
                oreLayer.slopeBias - oreLayer.slopeSoftness,
                oreLayer.slopeBias + oreLayer.slopeSoftness,
                oreSlopeW);

            float oreBlend = depositPresence * slopeGate * oreLayer.opacity;

            [branch]
            if (oreBlend < 0.005f) continue;

            float2 oreUV = input.terrainUV
                * float2(terrainWorldSizeX, terrainWorldSizeZ)
                / max(oreLayer.worldTileSize, 0.01f);

            [branch]
            if (oreLayer.albedoDesc >= 0)
            {
                Texture2D oreTex = bindless_textures[descriptor_index(oreLayer.albedoDesc)];
                half3 oreColor = (half3)oreTex.SampleLevel(sampler_linear_wrap, oreUV, oreMip).rgb;
                albedo.rgb = lerp(albedo.rgb, oreColor, (half)oreBlend);
            }

            [branch]
            if (oreLayer.normalDesc >= 0)
            {
                Texture2D oreNrm = bindless_textures[descriptor_index(oreLayer.normalDesc)];
                half2 oreN = (half2)oreNrm.SampleLevel(sampler_linear_wrap, oreUV, oreMip).rg;
                normalSample.rg = lerp(normalSample.rg, oreN, (half)(oreBlend * 0.5f));
            }

            // Surface blend (roughness + AO)
            [branch]
            if (oreLayer.surfaceDesc >= 0)
            {
                Texture2D oreSurf = bindless_textures[descriptor_index(oreLayer.surfaceDesc)];
                half4 oreSurfSamp = (half4)oreSurf.SampleLevel(sampler_linear_wrap, oreUV, oreMip);
                // Ore surface: R=AO, G=roughness — matches VT bake layout
                surfaceSamp.g = lerp(surfaceSamp.g, oreSurfSamp.g, (half)oreBlend); // roughness G→G
                surfaceSamp.r = lerp(surfaceSamp.r, oreSurfSamp.r, (half)oreBlend); // AO     R→R
            }

            // Displacement parallax offset
            [branch]
            if (oreLayer.displacementDesc >= 0 && oreLayer.displacementScale > 0.0f)
            {
                Texture2D oreDisp = bindless_textures[descriptor_index(oreLayer.displacementDesc)];
                float dispH = oreDisp.SampleLevel(sampler_linear_wrap, oreUV, oreMip).r - 0.5f;
                float3 V_local = normalize(GetCamera().position - input.worldPos);
                float2 parallaxOffset = V_local.xz * dispH * oreLayer.displacementScale
                    / max(abs(V_local.y), 0.15f);
                float2 uvPerWorld = float2(1.0f, 1.0f) / max(oreLayer.worldTileSize, 0.01f);
                oreUV += parallaxOffset * uvPerWorld;

                [branch]
                if (oreLayer.albedoDesc >= 0)
                {
                    Texture2D oreTex2 = bindless_textures[descriptor_index(oreLayer.albedoDesc)];
                    half3 oreColorDisp = (half3)oreTex2.SampleLevel(sampler_linear_wrap, oreUV, oreMip).rgb;
                    albedo.rgb = lerp(albedo.rgb, oreColorDisp, (half)(oreBlend * 0.4f));
                }
            }
        }
    }
    // =========================================================================
    // END ORE OVERLAY
    // =========================================================================

    // Recombine the near-field pass with the baked VT (see OVERLAYS BAKED INTO THE VT above).
    [branch]
    if (overlayOnDetail)
    {
        albedo.rgb      = detailAlbedoValid
                        ? (half3)lerp((float3)vtAlbedoBase, (float3)albedo.rgb, detailFade)
                        : vtAlbedoBase;
        normalSample.rg = detailNormalValid
                        ? lerp(vtNormalBase, normalSample.rg, (half)detailFade)
                        : vtNormalBase;
        surfaceSamp     = surfaceBeforeOverlays;
    }

    // Decode tangent-space normal from BC5 (RG only). TBN basis (N,T,B) was built
    // up front (before the detail layer) and shared with the parallax mapping.
    float3 tsNormal = normalize(float3(
        float(normalSample.r) * 2.0 - 1.0,
        float(normalSample.g) * 2.0 - 1.0,
        1.0));

    float3 worldN = normalize(tsNormal.x * T + tsNormal.y * B + tsNormal.z * N);

    // Hemisphere clamp: never let the normal-mapped bump tilt worldN below the geometric
    // surface horizon. On steep slopes the tangent-space normal can push worldN under the
    // face plane (dot(worldN, N) < 0); with the sun high (midday) NdotL then flips negative,
    // saturates to 0 and the slope reads pitch-black ("night" terrain) while objects beside
    // it stay lit. Re-project any below-horizon normal back onto the geometric tangent plane
    // — the bump direction is preserved but the surface can never face away from its own
    // geometry. No-op on flat ground and on bumps that stay above the horizon.
    float NdotGeom = dot(worldN, N);
    [flatten]
    if (NdotGeom < 0.0)
        worldN = normalize(worldN - N * NdotGeom);

    // =========================================================================
    // MACRO SKY OCCLUSION — baked terrain-scale sky visibility (see the CB comment).
    // ONE bilinear tap of a map laid out over terrainUV, so it costs the same at every
    // distance and needs no marching here. Sampled before the diagnostic block so DIAG 21
    // can return it raw; applied further down in two places with independent weights.
    // =========================================================================
    float skyOcc   = 1.0f;
    [branch]
    if (terrainSkyOccIndex >= 0)
    {
        const float rawOcc = bindless_textures[descriptor_index(terrainSkyOccIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0).r;
        skyOcc = pow(saturate(rawOcc), max(terrainSkyOccPower, 0.01f));
    }
    // SEABED SHADING (per pixel, socrep 2026-10-06 — see the CB comment). The depth is this pixel's
    // OWN rendered height below the sea surface, so it is exact right at the waterline (the baked
    // 16 m/texel G channel it replaces averaged the whole shallow shelf to "dry"). Per channel:
    // red dies first, so a shelf turns blue-green before it turns dark, like a real one does.
    float3 oceanOcc = float3(1.0f, 1.0f, 1.0f);
    [branch]
    if (terrainOceanOccStrength > 0.0f)
    {
        const float seaDepth = terrainOceanLevelY - input.worldPos.y;
        [branch]
        if (seaDepth > 0.0f)
        {
            const float3 absorb = float3(terrainOceanAbsorbR, terrainOceanAbsorbG, terrainOceanAbsorbB);
            const float3 att    = terrainOceanOccFloor + (1.0f - terrainOceanOccFloor)
                                * exp(-seaDepth * terrainOceanOccInvDepth * absorb);
            oceanOcc = lerp(float3(1.0f, 1.0f, 1.0f), att, saturate(terrainOceanOccStrength));
        }
    }

    // =========================================================================
    // TEXEL-DENSITY CHECKER (CB terrainCheckerTexels, 0 = off)
    // Replaces the terrain albedo with a checker whose cell is a fixed number of texels, so
    // its on-screen size IS the texel density: cells twice as wide mean half the texels per
    // metre. Normal and surface are neutralised so nothing modulates the pattern; lighting
    // still runs, so terrain and meshes are compared under the same shading.
    //
    // TWO densities, crossfaded by the SAME detailFade the real albedo uses, because the
    // terrain genuinely has two texel grids and which one you are looking at depends on
    // distance:
    //   * far  — the VIRTUAL TEXTURE, a unique bake of the whole map: vtVirtualImageDim
    //            texels over the world, hard-capped by the SVT plumbing (65536 = 4 texel/m
    //            on the shipping map). This is the one that cannot be raised further.
    //   * near — the DETAIL LAYER, which samples the material DDS directly at
    //            kDetailTexDim texels per material repeat, so its density is set by the
    //            repeat (SurfaceTerrain::SetMaterialWorldRepeat) and is NOT capped.
    // Showing only the VT half would report the terrain as permanently coarse even after the
    // detail layer has been turned on and re-tiled to match the scene — the checker has to
    // read what is actually being sampled.
    // =========================================================================
    [branch]
    if (terrainCheckerTexels > 0.0f)
    {
        float cellTexels = max(terrainCheckerTexels, 1.0f);
        // Far half: cells across the whole map = virtual image dim / cell size.
        float chkVT  = CheckerFiltered(uv * (vtVirtualImageDim / cellTexels));
        // Near half: material-UV grid (same mapping the detail layer samples with).
        float chkDet = CheckerFiltered(matUVFade * (kDetailTexDim / cellTexels));
        albedo.rgb   = (half3)CheckerAlbedo2(lerp(chkVT, chkDet, detailFade));
        albedo.a     = 1.0h;
        worldN       = normalize(input.normal);           // geometric normal: no normal-map shading over the cells
        surfaceSamp  = half4(1.0h, 0.9h, 0.0h, surfaceSamp.a);
    }

    // =========================================================================
    // TERRAIN DIAGNOSTIC VISUALIZATION
    // Mode  0 NONE        — normal PBR render
    // Mode  1 ALBEDO_RAW  — albedo without lighting
    // Mode  2 ALBEDO_SRC  — CYAN=VT atlas, YELLOW=detail BASECOLORMAP, ORANGE=procedural gray
    // Mode  3 NORMALS     — world-space normal as RGB
    // Mode  4 AO          — GREEN=1.0 (correct), RED=0.0 (occlusion black — suspect)
    // Mode  5 ROUGHNESS   — RED=rough, BLUE=smooth
    // Mode  6 METALNESS   — grayscale: WHITE=metallic(1), BLACK=dielectric(0); terrain expected ~black
    // Mode  7 VT_LOD      — virtual-texture LOD heatmap (BLUE=lod0 close, GREEN=mid, RED=far);
    //                       flicker/oscillation of these colors up close = LOD popping → mip shimmer
    // Mode  8 LIGHTING_ALL   — white albedo + all lighting
    // Mode  9 AMBIENT_ONLY   — white albedo + indirect/ambient only
    // Mode 10 DIRECT_ONLY    — white albedo + direct lights only
    // Mode 11 NO_ALBEDO      — 18% neutral gray + full PBR
    // Mode 12 NO_NORMAL      — geometric normal + full PBR
    // Mode 13 NO_SURFACE     — AO=1, roughness=0.88 + full PBR
    // Mode 14 NO_AMBIENT     — real textures + direct light only
    // Mode 15 SCREEN_AO      — raw rtAO the terrain receives (white=1=no occlusion)
    // Mode 16 AO_INPUT_DEPTH — rtLinearDepth the AO passes read: R=mip0, G=mip1 (z/400m),
    //                          B=|mip1-mip0|×0.25/m (bright blue = pyramid destroyed boundary)
    // Mode 17 HBAO_EMU       — full-res HBAO-march emulation from rtLinearDepth mip1
    //                          (dark=occluder found; splits kernel-bug vs pyramid-bug)
    // Mode 18 SNAPSHOT_EMU    — same march from terrainDepthSnapshot (raw depthBuffer_Main,
    //                          pre-resolve): splits "not in opaque prepass" vs "lost downstream"
    // Mode 20 LOD_LEVEL       — solid color per CDLOD quadtree node LOD (rainbow: RED=lod0
    //                          finest .. WHITE=lod7 coarsest). Confirms whether crack/sparkle
    //                          artifacts line up with LOD-transition rings.
    // Mode 21 SKY_OCC         — the baked macro sky-visibility map after the contrast power,
    //                          greyscale (white = open sky, black = fully enclosed). MAGENTA =
    //                          no map bound (bake failed / disabled), which is the decisive
    //                          check when the terrain shows no macro shading at all.
    // =========================================================================
    [branch]
    if (terrainDiagMode >= 1 && terrainDiagMode <= 7)
    {
        if (terrainDiagMode == 1)
            return float4(albedo.rgb, 1.0h);

        if (terrainDiagMode == 2)
        {
            float3 srcColor = (diagAlbedoSrc == 0u) ? float3(0.0, 1.0, 1.0)   // CYAN  = VT atlas
                            : (diagAlbedoSrc == 1u) ? float3(1.0, 1.0, 0.0)   // YELLOW = detail BASECOLORMAP
                            :                         float3(1.0, 0.5, 0.0);   // ORANGE = procedural gray
            return float4(srcColor, 1.0);
        }

        if (terrainDiagMode == 3)
            return float4(worldN * 0.5 + 0.5, 1.0);

        if (terrainDiagMode == 4)
        {
            float ao = float(surfaceSamp.r); // R=AO in VT bake layout
            return float4(ao, 1.0 - ao, 0.0, 1.0); // GREEN=ao=1 (correct), RED=ao=0 (suspect)
        }

        if (terrainDiagMode == 5)
        {
            float rough = float(surfaceSamp.g); // G=roughness in VT bake layout
            return float4(rough, 0.0, 1.0 - rough, 1.0); // RED=rough, BLUE=smooth
        }

        if (terrainDiagMode == 6)
        {
            float metal = float(surfaceSamp.b); // B=metalness in VT bake layout
            return float4(metal, metal, metal, 1.0); // WHITE=metallic, BLACK=dielectric
        }

        if (terrainDiagMode == 7)
        {
            // VT LOD heatmap — visualizes the BIASED `vtLod` actually requested/sampled
            // (vtLod = clamp(lod + vtLodBias, ...)), so the live VT LOD BIAS slider shifts
            // the heatmap in real time. (Was unbiased `lod` → slider had no visible effect.)
            float maxLod = (float)(vtMaxNonPackedLod + SVT_PACKED_MIP_COUNT);
            float t = saturate(vtLod / max(maxLod, 1.0f));
            float3 c = (t < 0.5f)
                ? lerp(float3(0, 0, 1), float3(0, 1, 0), t * 2.0f)        // blue→green (close→mid)
                : lerp(float3(0, 1, 0), float3(1, 0, 0), (t - 0.5f) * 2.0f); // green→red (mid→far)
            return float4(c, 1.0);
        }

        return float4(1, 0, 1, 1); // magenta: unknown mode id
    }

    // [DIAG 20 = LOD_LEVEL] Solid rainbow color per CDLOD node LOD level — no lighting, no VT
    // sample needed (input.lodLevel comes straight from CDLODNodeData via the VS, one value per
    // node instance). Lets you eyeball whether the LOD rings sit exactly where crack/sparkle
    // artifacts appear on screen, independent of material/lighting noise.
    [branch] if (terrainDiagMode == 20)
        return float4(LodLevelColor(input.lodLevel), 1.0);

    // [DIAG 21 = SKY_OCC] The baked macro sky-visibility map, after the contrast power but
    // BEFORE either weight — i.e. exactly what the bake produced. Magenta = nothing bound.
    [branch] if (terrainDiagMode == 21)
        return (terrainSkyOccIndex >= 0) ? float4((float3)skyOcc, 1.0) : float4(1, 0, 1, 1);

    // [DIAG 22 = OCEAN_OCC] The per-pixel seabed attenuation (RGB, after the strength weight) —
    // white = dry land, blue-green -> dark = deeper sea floor. Magenta = the effect is off
    // (strength 0, disabled, or the map has no ocean).
    [branch] if (terrainDiagMode == 22)
        return (terrainOceanOccStrength > 0.0f) ? float4(oceanOcc, 1.0) : float4(1, 0, 1, 1);

    // Pre-lighting overrides for lighting diagnostic modes (8-14)
    [branch] if (terrainDiagMode == 8 || terrainDiagMode == 9 || terrainDiagMode == 10)
        albedo.rgb = 1.0h; // white albedo isolates lighting contribution

    [branch] if (terrainDiagMode == 11)
        albedo.rgb = 0.18h; // 18% neutral gray

    [branch] if (terrainDiagMode == 12)
        worldN = normalize(input.normal); // geometric normal, bypass normal map

    [branch] if (terrainDiagMode == 13)
    {
        surfaceSamp.r = 1.0h;  // AO = 1.0 (R=AO in VT bake layout)
        surfaceSamp.g = 0.88h; // roughness = 0.88 (G=roughness in VT bake layout)
    }
    // =========================================================================
    // END DIAGNOSTIC
    // =========================================================================

    ShaderCamera camera = GetCamera();

    Surface surf;
    surf.init();
    surf.P          = input.worldPos;
    surf.N          = worldN;
    surf.V          = normalize(camera.position - input.worldPos);
    surf.albedo     = albedo.rgb;
    surf.f0         = (half3)0.04f; // terrain is non-metallic
    surf.roughness  = surfaceSamp.g;  // VT bake: R=AO, G=roughness, B=metalness
    // Material AO (centimetre scale) x macro sky occlusion (hundreds of metres), at a REDUCED
    // weight: surface.occlusion also attenuates half of the direct diffuse in ApplyLighting, so
    // pushing the full sky term through here would darken sunlit valley floors. The full-strength
    // path is the sky-ambient multiply further down.
    surf.occlusion  = surfaceSamp.r * (half)lerp(1.0f, skyOcc, saturate(terrainSkyOccDirect));
    surf.facenormal = (half3)normalize(input.normal); // geometric normal before normal map
    surf.pixel      = uint2(input.pos.xy);
    surf.screenUV   = input.pos.xy * camera.internal_resolution_rcp; // required for SSAO/SSR/SSGI

    // Wetmap visual effect — darkened, desaturated, shiny wet ground.
    // wetSpec drives the SPECULAR sheen only (low roughness → sun glint, and the water
    // reflection layer at the end of the shader). It equals `wetness` above the ocean
    // but fades to 0 once the ground is below the ocean surface — the sun glint on a wet
    // surface is an air/water-interface effect and must not appear on a submerged seabed
    // ("sparkling from underwater"). The wet DIFFUSE darkening below stays at full
    // `wetness`, so submerged ground still reads dark/wet — only the glint is removed.
    float submerged = saturate((oceanWaterLevel - input.worldPos.y) / max(oceanSubmergeFade, 1e-3f));
    float wetSpec   = wetness * (1.0f - submerged);

    surf.albedo    = lerp(surf.albedo, surf.albedo * 0.15f, wetness);
    surf.albedo   *= lerp(1.0, 0.82, wetness);
    surf.N         = normalize(lerp(surf.N, input.normal, wetness * 0.5f));
    surf.roughness = lerp(surf.roughness, 0.02f, wetSpec);
    surf.albedo    = lerp(surf.albedo, dot(surf.albedo, 0.33) * 0.3f, wetness * 0.6f);

    // =========================================================================
    // GEOMETRIC SPECULAR ANTI-ALIASING (Kaplanyan/Tokuyoshi NDF filtering)
    // Converts sub-pixel shading-normal variance into extra roughness to suppress
    // genuine specular shimmer from normal-map minification at mid distance. (The
    // close-up "black band" flicker was a separate bug — unstable TBN from
    // near-degenerate terrainUV derivatives — now fixed by the world-axis TBN above.)
    // Roughness-only: never softens the normal, so surface detail is preserved.
    // =========================================================================
    // terrainProfileFlags bit 1: skipped by the cost-breakdown sweep to price GSAA.
    [branch]
    if ((terrainProfileFlags & 2u) == 0u)
    {
        float3 dNdx     = ddx_fine((float3)surf.N);
        float3 dNdy     = ddy_fine((float3)surf.N);
        float  variance = dot(dNdx, dNdx) + dot(dNdy, dNdy);
        float  rough2   = (float)surf.roughness * (float)surf.roughness;
        float  kernel   = min(0.5f * variance, 0.18f);     // max added roughness²
        surf.roughness  = (half)sqrt(saturate(rough2 + kernel));
    }

    surf.update(); // computes NdotV, R, F

    // Screen-space AO — applied at FULL strength on the terrain.
    // SSAO/HBAO/MSAO read rtLinearDepth, which USED to lack the custom CDLOD terrain (no
    // primitiveID), so the sampled AO was the building silhouette halo over "background", not real
    // ground occlusion — hence an old floor (kTerrainAOFloor) clamped it. That root cause is now
    // fixed: the terrain depth Z-prepass injects terrain depth into depthBuffer_Main, and
    // TerrainDepth_Patch (terrainDepthPatchCS.hlsl) writes it back into ALL mips of rtLinearDepth
    // BEFORE RenderAO. The AO sampled here is therefore genuine ground occlusion, so no floor is
    // needed — let it darken creases/contacts fully. Texture/baked AO (surfaceSamp.r) still stacks
    // multiplicatively. NOTE: RTAO is the exception — rtaoCS gates on the primitiveID buffer and so
    // never shades terrain pixels; with AO=RTAO this sample stays 1 (rtAO cleared) → no effect here.
    half screenAO_dbg = 1.0h;
    [branch]
    if (camera.texture_ao_index >= 0)
    {
        screenAO_dbg = bindless_textures_half4[descriptor_index(camera.texture_ao_index)]
            .SampleLevel(sampler_linear_clamp, surf.screenUV, 0).r;
        surf.occlusion *= screenAO_dbg;
    }

    // [DIAG 15 = SCREEN_AO] Return the RAW sampled rtAO the terrain receives (white=1=no
    // occlusion, dark=occluded). Decisive per-mode check: MSAO should show grey creases;
    // if HBAO shows pure white here, HBAO wrote no occlusion at all (shader/data bug, not
    // sampling). texture_ao_index<0 (AO off) => stays white.
    [branch] if (terrainDiagMode == 15)
        return float4((float3)screenAO_dbg, 1.0);

    // [DIAG 16 = AO_INPUT_DEPTH] Visualize the exact depth the AO passes read (rtLinearDepth).
    //   R = mip0 (SSAO compare source), G = mip1 (HBAO march source) — both z in metres / 400.
    //   B = |mip1 - mip0| amplified 0.25/m: bright BLUE at a pixel means the point-sampled
    //   pyramid destroyed the depth boundary there (wall lost at half res).
    // Wall must read DARK (close) against lighter ground; if the building is invisible in G,
    // the input pyramid lacks it; if G holds it but SCREEN_AO stays white, the kernel is at fault.
    [branch] if (terrainDiagMode == 16)
    {
        float3 ldDbg = float3(1.0f, 0.0f, 1.0f); // magenta = no lineardepth bound
        if (camera.texture_lineardepth_index >= 0)
        {
            Texture2D<float> ldTex = bindless_textures_float[descriptor_index(camera.texture_lineardepth_index)];
            const float z0 = ldTex.SampleLevel(sampler_linear_clamp, surf.screenUV, 0) * camera.z_far;
            const float z1 = ldTex.SampleLevel(sampler_linear_clamp, surf.screenUV, 1) * camera.z_far;
            ldDbg = float3(saturate(z0 / 400.0f), saturate(z1 / 400.0f), saturate(abs(z1 - z0) * 0.25f));
        }
        return float4(ldDbg, 1.0);
    }

    // [DIAG 17 = HBAO_EMU] Emulate HBAO's vertical march straight from rtLinearDepth mip1
    // (the exact texture+mip the HBAO kernel reads), at full res: 16 taps x 4 half-res px
    // up-screen and down-screen. Each direction's taps are compared against the LINEAR
    // extrapolation of the local ground slope (1-step neighbours), same role as HBAO's
    // tangent+bias baseline — only a rise ABOVE that plane counts as an occluder
    // (>=0.3 m; darkness = strongest excess, 2 m -> black).
    // Decisive split at the wall base:
    //   dark here but white in SCREEN_AO(15) => HBAO kernel/params at fault;
    //   white here too                     => the pyramid lacks the wall (resolve/patch).
    [branch] if (terrainDiagMode == 17)
    {
        float emuAO = 1.0f;
        if (camera.texture_lineardepth_index >= 0)
        {
            Texture2D<float> ldTex = bindless_textures_float[descriptor_index(camera.texture_lineardepth_index)];
            const float2 hpx = camera.internal_resolution_rcp * 2.0f; // one mip1 texel in UV
            const float zC = ldTex.SampleLevel(sampler_linear_clamp, surf.screenUV, 1) * camera.z_far;
            // Local ground slope per march step, each direction (linear-depth differences
            // over equal screen steps are ~affine, good enough for a horizon baseline).
            const float zU1 = ldTex.SampleLevel(sampler_linear_clamp, surf.screenUV - float2(0.0f, 4.0f) * hpx, 1) * camera.z_far;
            const float zD1 = ldTex.SampleLevel(sampler_linear_clamp, surf.screenUV + float2(0.0f, 4.0f) * hpx, 1) * camera.z_far;
            const float slopeU = zU1 - zC;
            const float slopeD = zD1 - zC;
            float rise = 0.0f;
            [unroll]
            for (int t = 2; t <= 16; ++t)
            {
                const float zU = ldTex.SampleLevel(sampler_linear_clamp, surf.screenUV - float2(0.0f, (float)t * 4.0f) * hpx, 1) * camera.z_far;
                const float zD = ldTex.SampleLevel(sampler_linear_clamp, surf.screenUV + float2(0.0f, (float)t * 4.0f) * hpx, 1) * camera.z_far;
                // excess = how much CLOSER the tap is vs the local ground plane extrapolated
                rise = max(rise, (zC + (float)t * slopeU) - zU);
                rise = max(rise, (zC + (float)t * slopeD) - zD);
            }
            emuAO = 1.0f - saturate(max(rise - 0.3f, 0.0f) * 0.5f);
        }
        return float4((float3)emuAO, 1.0);
    }

    // [DIAG 18 = SNAPSHOT_EMU] Same march as DIAG 17, but reading terrainDepthSnapshot — the
    // RAW depthBuffer_Main copy (buildings+terrain, BEFORE the primitiveID resolve/patch).
    // Values are raw reversed-Z depth, converted to metres via compute_lineardepth.
    // Decisive split vs DIAG 17:
    //   wall dark here but white in 17 => depthBuffer_Main HAS the building; lost downstream
    //                                     (resolve/primitiveID or patch) — impossible per the
    //                                     max-merge, so would expose a patch/barrier bug;
    //   wall white here too            => the opaque Z-prepass truly lacks the building
    //                                     (not drawn / culled / no depth write).
    [branch] if (terrainDiagMode == 18)
    {
        float emuAO = 1.0f;
        const float2 hpx = camera.internal_resolution_rcp * 2.0f; // same UV march as diag 17
        const float zC = compute_lineardepth(diagSnapshot.SampleLevel(sampler_linear_clamp, surf.screenUV, 0));
        const float zU1 = compute_lineardepth(diagSnapshot.SampleLevel(sampler_linear_clamp, surf.screenUV - float2(0.0f, 4.0f) * hpx, 0));
        const float zD1 = compute_lineardepth(diagSnapshot.SampleLevel(sampler_linear_clamp, surf.screenUV + float2(0.0f, 4.0f) * hpx, 0));
        const float slopeU = zU1 - zC;
        const float slopeD = zD1 - zC;
        float rise = 0.0f;
        [unroll]
        for (int t = 2; t <= 16; ++t)
        {
            const float zU = compute_lineardepth(diagSnapshot.SampleLevel(sampler_linear_clamp, surf.screenUV - float2(0.0f, (float)t * 4.0f) * hpx, 0));
            const float zD = compute_lineardepth(diagSnapshot.SampleLevel(sampler_linear_clamp, surf.screenUV + float2(0.0f, (float)t * 4.0f) * hpx, 0));
            rise = max(rise, (zC + (float)t * slopeU) - zU);
            rise = max(rise, (zC + (float)t * slopeD) - zD);
        }
        emuAO = 1.0f - saturate(max(rise - 0.3f, 0.0f) * 0.5f);
        return float4((float3)emuAO, 1.0);
    }

    // [DIAG 19 = WALL_DETECT] Wall detector immune to BOTH earlier failure modes:
    // no 1-step-neighbour baseline (DIAG 17/18 extrapolated ALONG the wall when the
    // neighbour already sat on it) and no raw z-difference (first DIAG 19 version lit
    // up everywhere — marching down-screen over sloping ground always finds "closer"
    // depth). Instead every tap is reconstructed to a WORLD position and measured
    // against the terrain's own plane: h = dot(w - surf.P, surf.N). Terrain taps lie
    // ON the plane (h≈0) at any slope; a wall stands metres ABOVE it -> bright.
    // Sky/far taps are rejected (reversed-Z raw==0 / lindepth >= 0.98*far).
    // Done from two depth sources:
    //   R = rise from terrainDepthSnapshot (raw depthBuffer_Main: opaque prepass + terrain)
    //   G = rise from rtLinearDepth mip0 (what the AO kernels actually read)
    // Reading at the wall base:
    //   R bright, G dark  => building lost between snapshot and rtLinearDepth
    //                        (Visibility_Prepare copy / TerrainDepth_Patch overwrite);
    //   dark in BOTH      => the opaque Z-prepass genuinely lacks the building;
    //   bright in BOTH    => depth chain is fine end-to-end — the HBAO/SSAO kernel or its
    //                        parameters are at fault (then we fix the kernel, not depth).
    [branch] if (terrainDiagMode == 19)
    {
        const float2 hpx19 = camera.internal_resolution_rcp * 2.0f; // one mip1 texel in UV
        const bool hasLin = camera.texture_lineardepth_index >= 0;
        float riseSnap = 0.0f;
        float riseLin = 0.0f;
        [unroll]
        for (int t19 = 1; t19 <= 16; ++t19)
        {
            const float2 off19 = float2(0.0f, (float)t19 * 4.0f) * hpx19;
            [unroll]
            for (int s19 = -1; s19 <= 1; s19 += 2)
            {
                const float2 uv19 = surf.screenUV + (float)s19 * off19;
                // --- R channel: raw device depth from the snapshot ---
                const float raw19 = diagSnapshot.SampleLevel(sampler_linear_clamp, uv19, 0);
                if (raw19 > 1e-6f) // reversed-Z: 0 == far/sky
                {
                    const float3 w19 = reconstruct_position(uv19, raw19);
                    riseSnap = max(riseSnap, dot(w19 - surf.P, surf.N));
                }
                // --- G channel: normalized linear depth (x z_far) from rtLinearDepth ---
                if (hasLin)
                {
                    const float zl19 = bindless_textures_float[descriptor_index(camera.texture_lineardepth_index)]
                        .SampleLevel(sampler_linear_clamp, uv19, 0) * camera.z_far;
                    if (zl19 < 0.98f * camera.z_far)
                    {
                        // World point on the tap's ray at view-z zl19: lerp between the
                        // far/near-plane unprojects (view-z is affine along the segment).
                        const float x19 = uv19.x * 2.0f - 1.0f;
                        const float y19 = (1.0f - uv19.y) * 2.0f - 1.0f;
                        const float4 f4 = mul(camera.inverse_view_projection, float4(x19, y19, 0.0f, 1.0f));
                        const float4 n4 = mul(camera.inverse_view_projection, float4(x19, y19, 1.0f, 1.0f));
                        const float tt19 = (camera.z_far - zl19) / (camera.z_far - camera.z_near);
                        const float3 wl19 = lerp(f4.xyz / f4.w, n4.xyz / n4.w, tt19);
                        riseLin = max(riseLin, dot(wl19 - surf.P, surf.N));
                    }
                }
            }
        }
        // 4 m above the terrain plane -> full bright; curvature noise stays dim.
        return float4(saturate(riseSnap / 4.0f), saturate(riseLin / 4.0f), 0.0f, 1.0);
    }

    // Sky ambient (skylight fill). Captured BEFORE TiledLighting so it can be restored as a
    // floor afterwards. Root cause of "pitch-black cast shadows on terrain while the building's
    // own self-shadow stays much lighter": with VXGI enabled, the opaque path in TiledLighting
    // (shadingHF.hlsli) REPLACES indirect.diffuse outright with the screen-space VXGI diffuse
    // buffer — and unlike Surfel GI there is NO cell-validity guard on it. For this terrain that
    // buffer is ~0: the CDLOD terrain is drawn fully custom while its ECS mesh is SetRenderable
    // (false), so it is never voxelized → the cone trace finds no injected radiance at the ground.
    // That left every cascade-shadowed terrain pixel with near-zero ambient → black, whereas
    // voxelized buildings keep their VXGI fill (hence the asymmetry the user saw). It also explains
    // why the AO slider did nothing here: AO only SCALES ambient in ApplyLighting, but ambient was
    // being REPLACED by ~0, not scaled.
    // Macro sky occlusion applies HERE at full weight: this term is literally "how much of the sky
    // dome reaches this point", which is what the bake measures. It also propagates into the
    // ambient FLOOR restored after TiledLighting below, so a GI pass cannot hand a shadowed valley
    // back its full open-sky fill.
    half3 skyAmbient = GetAmbient(surf.N) * (half)lerp(1.0f, skyOcc, saturate(terrainSkyOccAmbient));

    Lighting lighting;
    lighting.create(0, 0, skyAmbient, 0);

    // Full tiled lighting: directional + point + spot lights, environment probes.
    // terrainProfileFlags bit 2: skipped by the sweep to price direct lighting + shadow cascades.
    // (With it skipped, lighting.shadow_directional stays 1, so the cast-shadow lift below is a
    // no-op too — that is fine, the lift is measured as its own step.)
    // Finer sweep bits INSIDE TiledLighting: 32 env maps, 64 GI, 256 local lights (shadingHF hook),
    // 128 = the sun's cascade/VSM/cloud shadow (receiver flag off → light_directional skips it).
    g_terrainTiledLightingSkip = terrainProfileFlags;
    [branch]
    if ((terrainProfileFlags & 128u) != 0u)
        surf.SetReceiveShadow(false);
    [branch]
    if ((terrainProfileFlags & 4u) == 0u)
        TiledLighting(surf, lighting, GetFlatTileIndex(surf.pixel));

    // Sky-ambient floor: VXGI/GI may only ADD bounce to the terrain, never darken it below the
    // open-sky skylight. max() is a no-op when VXGI is off (indirect.diffuse already == skyAmbient)
    // and where VXGI legitimately returns more bounce; it only rescues the occluded/non-voxelized
    // case. AO/SSAO is still applied to this floor in ApplyLighting, so the AO slider works again.
    // NOT under Probe GI (RSIV v2): it traces the terrain itself, its darkening between buildings
    // is the real occlusion this floor would erase (and outside its window it returns skyAmbient).
    if (!rsiv_enabled())
        lighting.indirect.diffuse = max(lighting.indirect.diffuse, skyAmbient);

    // =========================================================================
    // CAST-SHADOW LIFT — make the sun's cast shadow on the ground PALER than a
    // building's self-shadow (artistic + physical fix).
    // TiledLighting already multiplied the sun by the cascade shadow, so a pixel
    // inside a building's cast shadow keeps ONLY skyAmbient. A building's own
    // shaded wall, however, also receives VXGI/SSGI/probe bounce (it is voxelized;
    // the CDLOD terrain is not) → the wall reads lighter than the ground shadow,
    // which looks wrong (real cast shadows are softer, lit by sky + bounce).
    // Re-sample the directional cascade ourselves (mirrors snowSurfacePS) and add
    // back a configurable fraction of the BLOCKED sun ONLY where the pixel is in
    // shadow (shadowTerm<1) and faces the sun. Lit ground (shadowTerm==1) is
    // untouched, so highlights never wash out; the building is never touched.
    // =========================================================================
    // Off under Probe GI: the lift is a stand-in for exactly the bounce light the probes now carry.
    [branch]
    if (terrainCastShadowLift > 0.001f && !rsiv_enabled())
    {
        half NdotL = (half)saturate(dot(surf.N, (float3)GetSunDirection()));
        [branch]
        if (NdotL > 0.0h)
        {
            // Shadow term comes from TiledLighting above (Lighting::shadow_directional), which
            // tracks exactly the attenuation light_directional applied to the sun. This block
            // used to re-run the whole cascade lookup with its own shadow_2D — a SECOND full
            // shadow sample on every terrain pixel, measured at ~0.62 ms of the terrain pass.
            // Reusing the value is free and also removes a subtle mismatch: the manual loop
            // took only cascade 0's hit and ignored the cascade-edge blend, so the lift could
            // disagree with the shadow actually shading the pixel near a cascade boundary.
            const float shadowTerm = (float)lighting.shadow_directional.x;
            // Add back the blocked sun fraction as fill (sun-tinted, like bounce would be).
            lighting.direct.diffuse += GetSunColor() * NdotL * (half)((1.0f - shadowTerm) * terrainCastShadowLift);
        }
    }

    // Diagnostic: zero lighting components for isolation modes
    [branch] if (terrainDiagMode == 9)
    { lighting.direct.diffuse = 0; lighting.direct.specular = 0; } // AMBIENT_ONLY
    [branch] if (terrainDiagMode == 10 || terrainDiagMode == 14)
    { lighting.indirect.diffuse = 0; lighting.indirect.specular = 0; } // DIRECT_ONLY / NO_AMBIENT

    // SSR — screen-space reflections into indirect specular
    // Skipped for DIRECT_ONLY / NO_AMBIENT modes (SSR is indirect)
    [branch]
    if (camera.texture_ssr_index >= 0 && terrainDiagMode != 10 && terrainDiagMode != 14)
    {
        half4 ssr = bindless_textures_half4[descriptor_index(camera.texture_ssr_index)]
            .SampleLevel(sampler_linear_clamp, surf.screenUV, 0);
        lighting.indirect.specular = lerp(lighting.indirect.specular, ssr.rgb * surf.F, ssr.a);
    }

    // SSGI — screen-space global illumination
    [branch]
    if (camera.texture_ssgi_index >= 0)
    {
        surf.ssgi = bindless_textures_half4[descriptor_index(camera.texture_ssgi_index)]
            .SampleLevel(sampler_linear_clamp, surf.screenUV, 0).rgb;
    }
    // DIRECT_ONLY / NO_AMBIENT: suppress SSGI (it is indirect)
    [branch] if (terrainDiagMode == 10 || terrainDiagMode == 14)
        surf.ssgi = 0;

    half4 color = half4(surf.albedo, 1.0h);
    ApplyLighting(surf, lighting, color);

    // OCEAN OCCLUSION — on the WHOLE lit result, not just ambient: the water column above the
    // sea floor attenuates the sun as much as the sky, and this is the term that keeps a shelf
    // seen through the water from being as bright as the beach beside it. Per pixel, per channel
    // (computed next to the sky occlusion above; three exp() on sea-floor pixels only).
    color.rgb *= (half3)oceanOcc;

    // Water layer: fake reflection + Fresnel gloss on top of lit surface.
    // Gated by wetSpec (not wetness) so a submerged seabed contributes no sky/sun
    // reflection — that mirror is the ocean surface above, not the wet ground below.
    if (wetSpec > 0.001f)
    {
        float3 waterN = normalize(lerp(worldN, input.normal, wetness * 0.6f));
        float3 waterR = reflect(-surf.V, waterN);

        // Schlick Fresnel (IOR ~1.33, F0 = 0.02)
        float cosT = saturate(dot(waterN, surf.V));
        float fresnel = 0.02f + 0.98f * pow(1.0f - cosT, 5.0f);

        half3 envColor = half3(0, 0, 0);
        if (GetScene().globalprobe >= 0)
        {
            TextureCube<half4> envmap = bindless_cubemaps_half4[
                descriptor_index(GetScene().globalprobe)];
            uint2 dim; uint mipcount;
            envmap.GetDimensions(0, dim.x, dim.y, mipcount);
            half wetMip = half(wetness * 2.0 + 0.5);
            envColor = envmap.SampleLevel(sampler_linear_clamp, waterR, wetMip).rgb;
        }
        else
        {
            envColor = half3(0.35h, 0.45h, 0.7h) * half(saturate(waterR.y * 0.5 + 0.5));
        }

        color.rgb += envColor * half(fresnel * wetSpec * 0.65);
    }

    // Fog — same as standard object pipeline
    float dist = length(input.worldPos - camera.position);
    ApplyFog(dist, surf.V, color);

    return float4(color);
}
