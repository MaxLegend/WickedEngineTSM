// ============================================================================
// ROAD-CLEARANCE FIELD — VERTEX SHADER  (socrep 2026-10-07)
// Pipeline stage: VERTEX SHADER of an off-screen raster pass into one clipmap level
// (R16_FLOAT, cleared to 1, MIN blend). No vertex buffer: 6 vertices per instance, one instance
// per road piece (StructuredBuffer t0), the piece's snow value from t1.
//
// The quad is the piece rectangle [−overlap, len+overlap] × [lat0, lat1] in the piece frame,
// grown by the REACH of its wall: (1 − snow) / wallK metres — where F climbs back to 1 — plus
// 1.5 texels so the bilinear tap at the trough rim sees the real transition.
// ============================================================================

#include "snowClearanceHF.hlsli"

StructuredBuffer<SnowRoadPiece> g_pieces : register(t0);
StructuredBuffer<float>         g_snow   : register(t1);

SnowClearanceVSOut main(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
    const SnowRoadPiece p = g_pieces[instanceID];
    const float s = saturate(g_snow[p.bin]);

    const float reach = (1.0 - s) / max(push.wallK, 1e-3) + 1.5 * push.texel;
    const float u0 = -push.overlap - reach;
    const float u1 = p.len + push.overlap + reach;
    const float v0 = p.lat0 - reach;
    const float v1 = p.lat1 + reach;

    // Two triangles: (0,0)(1,0)(0,1) and (0,1)(1,0)(1,1). Cull mode NONE — winding is irrelevant.
    const uint  vid = vertexID % 6u;
    const bool  cu  = (vid == 1u || vid == 4u || vid == 5u);
    const bool  cv  = (vid == 2u || vid == 3u || vid == 5u);
    const float u   = cu ? u1 : u0;
    const float v   = cv ? v1 : v0;

    // Right-hand perpendicular in XZ (left-handed world: looking along +Z, +X is to the right).
    const float2 right = float2(p.dir.y, -p.dir.x);
    const float2 xz    = p.a + p.dir * u + right * v;
    const float2 uv    = (xz - push.levelMin) * push.levelInvSize;   // 0..1 over the level

    SnowClearanceVSOut o;
    // Texture row 0 = uv.y 0 = NDC y +1 (the sampler side uses the same uv, so the two agree).
    o.pos   = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.5, 1.0);
    o.local = float2(u, v);
    o.piece = float4(p.len, p.lat0, p.lat1, s);
    return o;
}
