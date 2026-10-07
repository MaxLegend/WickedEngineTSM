// ============================================================================
// ROAD-CLEARANCE FIELD — PIXEL SHADER  (socrep 2026-10-07)
// Pipeline stage: PIXEL SHADER of the off-screen field raster (R16_FLOAT target, MIN blend).
//
//   F = snow + distance_outside_the_piece_rectangle * wallK          (coverage units)
//
// Inside the piece F is the snow lying on that piece; outside it climbs at wallK per metre, so
// with the MIN blend over every piece the target ends up holding the TROUGH PROFILE of the whole
// road network: flat floors on the roads, walls of tan(angle) slope around them, untouched snow
// (1) everywhere else. Two halves of one road share the centreline, so a ploughed lane next to a
// snowed one leaves a ridge right down the middle — the windrow a single pass really leaves.
// ============================================================================

#include "snowClearanceHF.hlsli"

float main(SnowClearanceVSOut input) : SV_TARGET
{
    const float len  = input.piece.x;
    const float lat0 = input.piece.y;
    const float lat1 = input.piece.z;
    const float s    = input.piece.w;

    const float u  = input.local.x;
    const float v  = input.local.y;
    const float du = max(max(-push.overlap - u, u - (len + push.overlap)), 0.0);
    const float dv = max(max(lat0 - v, v - lat1), 0.0);
    const float d  = length(float2(du, dv));
    return saturate(s + d * push.wallK);
}
