#ifndef WI_TEXEL_CHECKER_HLSLI
#define WI_TEXEL_CHECKER_HLSLI
// =============================================================================
// TEXEL-DENSITY CHECKER — shared by every surface that draws its albedo procedurally
// (terrainCDLOD_PS, roadSDF_renderPS). Meshes get the CPU-side equivalent instead:
// socrep::debug::TexelDebug swaps their BASECOLORMAP for a generated checkerboard with
// the same cell size in TEXELS, so one cell always stands for the same amount of texture
// and comparing on-screen cell sizes compares texel densities directly.
//
// Pipeline stage: Pixel Shader.
//
// The pattern is ANALYTICALLY BOX FILTERED (Inigo Quilez's checkersGradBox). A plain
// step() checker over a surface this large aliases into moire the instant a cell drops
// below a pixel; integrating over the pixel footprint instead fades it to flat 0.5 grey
// there — the same thing a mip chain does to the mesh-side checker, which is what keeps
// the two halves comparable at any distance.
//
// Both halves also agree on the SHADING inputs (albedo values below, AO=1, roughness=0.9,
// metalness=0, geometric normal), so nothing but the geometry modulates the pattern.
// =============================================================================

// Antiderivative of the unit triangle wave — the integral the box filter needs.
float2 CheckerTriIntegral(float2 x)
{
    float2 h = frac(x * 0.5f) - 0.5f;
    return x * 0.5f + h * (1.0f - 2.0f * abs(h));
}

// `p` is the position in CELLS (1 unit = 1 checker square).
// Returns 0 for a dark cell, 1 for a light cell, and 0.5 once the pattern is finer than
// the pixel (i.e. "the screen can no longer resolve these texels").
float CheckerFiltered(float2 p)
{
    float2 w = max(abs(ddx(p)), abs(ddy(p))) + 1e-5f;   // pixel footprint measured in cells
    float2 i = (CheckerTriIntegral(p + 0.5f * w) - CheckerTriIntegral(p - 0.5f * w)) / w;
    return 0.5f - 0.5f * i.x * i.y;
}

// LINEAR albedo of the two checker fields. The mesh-side texture stores bytes 20/235 in an
// SRGB view, which the sampler decodes to these values — procedural surfaces must write the
// decoded numbers, not the raw bytes, or they would read as a brighter, different checker.
#define TEXEL_CHECKER_DARK  0.007f
#define TEXEL_CHECKER_LIGHT 0.823f

float3 CheckerAlbedo(float2 cellPos)
{
    return (float3)lerp(TEXEL_CHECKER_DARK, TEXEL_CHECKER_LIGHT, CheckerFiltered(cellPos));
}

// Same colours from an ALREADY evaluated checker value — for surfaces that blend two texel
// grids (the terrain crossfades its virtual-texture grid into the detail-layer grid).
float3 CheckerAlbedo2(float checkerValue)
{
    return (float3)lerp(TEXEL_CHECKER_DARK, TEXEL_CHECKER_LIGHT, checkerValue);
}

// NB: the road side encodes its checker cell size in the debug-mode id itself
// (ROAD_DEBUG_CHECKER_BASE, declared in ShaderInterop_RoadSDF.h so C++ and HLSL share it).

#endif // WI_TEXEL_CHECKER_HLSLI
