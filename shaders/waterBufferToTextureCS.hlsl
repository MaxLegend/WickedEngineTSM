// ============================================================================
// WATER BUFFER TO TEXTURE COPY SHADER
// Copies water simulation data from structured buffer to render textures
// ============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Water.h"

// Push constants
PUSHCONSTANT(params, WaterSimulationPushConstants);

// Input: Water state buffer (structured)
StructuredBuffer<WaterCell> waterBuffer : register(t0);

// ADDED: Terrain heights buffer for accurate surface calculation
StructuredBuffer<float> terrainHeights : register(t1);
StructuredBuffer<WaterCell> waterBufferPrev : register(t2);
#define DEPTH_TEMPORAL_BLEND 0.65f

// Outputs: Render textures
// R32_FLOAT - surface height (terrain + water) in world space
RWTexture2D<float> outputHeightTexture : register(u0);
// R16G16B16A16_FLOAT - .x=depth, .y=velMag, .z=velocityX, .w=velocityZ
RWTexture2D<float4> outputFlowTexture : register(u1);

// Thread group size: 8x8 threads
[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    // Check bounds
    if (DTid.x >= params.gridWidth || DTid.y >= params.gridHeight)
        return;

    // Calculate buffer index
    uint bufferIndex = DTid.x + DTid.y * params.gridWidth;

    // Read from structured buffer
    WaterCell cell = waterBuffer[bufferIndex];

    // FIXED: Read terrain height from separate buffer (consistent with simulation)
    float terrainHeight = terrainHeights[bufferIndex];

    // Calculate water depth - STRICT zero check
    float waterDepth = cell.waterHeight;

 // Hard-zero dry cells immediately (no smoothing for absent water)
    if (waterDepth <= 0.0)
    {
        waterDepth = 0.0;
    }

    // Temporal smoothing: blend with previous frame depth to kill flickering
    // during active spreading (rapid depth oscillation between neighbor cells)
    {
        float prevDepth = max(waterBufferPrev[bufferIndex].waterHeight, 0.0f);
        if (waterDepth > 0.0f)
        {
            // Blend toward new value; if prev was 0 - start from 0 (no phantom water)
            waterDepth = lerp(prevDepth, waterDepth, DEPTH_TEMPORAL_BLEND);
        }
        // If waterDepth == 0 - stays 0, no blending (ensures dry cells stay dry)
    }
	static const float VISUAL_TERRAIN_OFFSET = 0.25;
    // FIXED: Calculate absolute surface height using terrain from buffer
    float surfaceHeight = (terrainHeight- VISUAL_TERRAIN_OFFSET) + waterDepth;

    // =========================================================================
    // DRY CELLS PUBLISH THE NEIGHBOURING WATER LEVEL, NOT THEIR TERRAIN HEIGHT
    //
    // This is what used to make water climb the shore as a triangular wedge.
    // A dry vertex used to be placed at its own terrain height, so the water quad
    // between a wet cell (at the water level) and a dry cell up the slope was a RAMP
    // rising along the bank. The per-pixel shoreline in the PS only discards where the
    // interpolated surface is BELOW the terrain, and on a slope that ramp stays above
    // the ground for most of the cell: with a lake at 100 m, a bank going 99 -> 108 m
    // and a cell-size of several metres, water = lerp(100, 107.75) vs terrain =
    // lerp(99, 108) keeps water on top for ~80% of the cell — one visible triangle of
    // water lying on the slope, and the same thing on walls.
    //
    // Publishing the neighbour's WATER LEVEL instead makes the surface continue
    // HORIZONTALLY past the last wet cell. The PS then cuts it exactly where that level
    // meets the real relief — a true waterline that follows the contour, per pixel.
    //
    // CONTRACT: the 4-neighbourhood used here must match the dilation in waterSurfaceVS
    // (`neighborDepthMax`), otherwise a vertex would carry an extrapolated level while
    // its triangle is culled (or the reverse).
    //
    // ---------------------------------------------------------------------------------
    // CLAMPED to the donor's own DEPTH (the "terraces on a slope" fix)
    // ---------------------------------------------------------------------------------
    // A purely horizontal continuation is right for a LAKE (a level water table meeting a
    // bank) and badly wrong for a THIN FILM RUNNING DOWN A SLOPE, which is what a river or
    // a spreading flood actually is. A film cell holds ~centimetres: its level is basically
    // its own ground. The dry cell below it on the slope used to inherit that level
    // unchanged, so with 4 m cells and a 8 m drop the quad between them was a HORIZONTAL
    // shelf hanging metres above the ground. Consequences, all visible at once:
    //   * the outer (downhill) corner reads as DEEP water — dark, opaque, "deep colour
    //     sticking out" — because ppDepth there is the whole terrain drop;
    //   * the foam band, which keys on shallow ppDepth, ends up INSIDE the patch instead of
    //     along its edge;
    //   * the surface becomes a staircase of horizontal shelves — "the water flows in steps".
    //
    // The fix is one min(): continue the neighbour's surface, but never let the extrapolated
    // column be deeper than the DONOR's column. Equivalently, sit the donor's depth on
    // whichever of the two grounds is LOWER:
    //     level = min(terrain_neighbour, terrain_me) - OFFSET + depth_neighbour
    //   - dry cell UPHILL of a lake: my ground is higher  -> min() picks the donor's ground
    //     -> the level continues HORIZONTALLY, exactly as before, and the per-pixel shoreline
    //        still cuts it where it meets the bank (the old ramp artifact stays fixed);
    //   - dry cell DOWNHILL of a film: my ground is lower -> the surface FOLLOWS the ground
    //     one cell further at the film's own depth: no shelf, no fake deep corner, foam back
    //     on the outside;
    //   - lake spilling over a cliff lip: instead of a block as deep as the cliff is tall,
    //     one cell of skirt as deep as the lake edge — which is what a lip looks like.
    [branch]
    if (waterDepth <= 0.0)
    {
        float extrapolated = -3.402823466e+38; // -FLT_MAX

        // Right / Left / Down / Up — same order as the VS dilation.
        if (DTid.x + 1 < params.gridWidth)
        {
            uint n = bufferIndex + 1;
            float dn = waterBuffer[n].waterHeight;
            if (dn > 0.0)
                extrapolated = max(extrapolated, min(terrainHeights[n], terrainHeight) - VISUAL_TERRAIN_OFFSET + dn);
        }
        if (DTid.x > 0)
        {
            uint n = bufferIndex - 1;
            float dn = waterBuffer[n].waterHeight;
            if (dn > 0.0)
                extrapolated = max(extrapolated, min(terrainHeights[n], terrainHeight) - VISUAL_TERRAIN_OFFSET + dn);
        }
        if (DTid.y + 1 < params.gridHeight)
        {
            uint n = bufferIndex + params.gridWidth;
            float dn = waterBuffer[n].waterHeight;
            if (dn > 0.0)
                extrapolated = max(extrapolated, min(terrainHeights[n], terrainHeight) - VISUAL_TERRAIN_OFFSET + dn);
        }
        if (DTid.y > 0)
        {
            uint n = bufferIndex - params.gridWidth;
            float dn = waterBuffer[n].waterHeight;
            if (dn > 0.0)
                extrapolated = max(extrapolated, min(terrainHeights[n], terrainHeight) - VISUAL_TERRAIN_OFFSET + dn);
        }

        // No wet neighbour → nothing is drawn here anyway (the VS culls the vertex to the
        // far plane), so the terrain height stays as the harmless default.
        if (extrapolated > -3.402823466e+37)
            surfaceHeight = extrapolated;
    }

    // Always output actual surface height for correct linear interpolation
    outputHeightTexture[DTid.xy] = surfaceHeight;

    // Flow texture stores:
    // .x = water depth (exactly 0.0 if no water)
    // .y = FREEZE state [0..1] (cooled) — sampled by the render PS to blend water<->ice
    //      (was velocity magnitude, which nothing read)
    // .z = velocityX (world-space, for flow direction in PS)
    // .w = velocityZ (world-space, for flow direction in PS)
    outputFlowTexture[DTid.xy] = float4(waterDepth, cell.freeze, cell.velocityX, cell.velocityZ);
}
