#ifndef WI_SNOW_CLEARANCE_HF
#define WI_SNOW_CLEARANCE_HF
// ============================================================================
// ROAD-CLEARANCE FIELD raster — shared by snowClearanceVS / snowClearancePS (socrep 2026-10-07).
// See ShaderInterop_SnowRendering.h (SnowRoadPiece / SnowClearancePush) for the contract and
// socrep::snow::SnowClearanceField for the CPU side.
// ============================================================================
#include "globals.hlsli"
#include "ShaderInterop_SnowRendering.h"

PUSHCONSTANT(push, SnowClearancePush);

struct SnowClearanceVSOut
{
    float4 pos   : SV_POSITION;
    float2 local : TEXCOORD0;                  // (along, lateral) metres in the piece frame — linear across the quad
    nointerpolation float4 piece : TEXCOORD1;  // x = len, y = lat0, z = lat1, w = snow value (coverage units)
};

#endif // WI_SNOW_CLEARANCE_HF
