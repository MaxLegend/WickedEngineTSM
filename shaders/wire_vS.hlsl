// =============================================================================
// wire_vS.hlsl — Procedural cross-billboard catenary wire VS
//
// One instance = one WireGpuSpan (two consecutive pole attachment points).
// Vertex layout per instance:
//   2 billboard strips × WIRE_GPU_SEGS quads × 6 verts = VERTS_PER_WIRE (120) total
//
// Strip 0 is oriented at +45°, strip 1 at -45° relative to camera-to-wire vector,
// so both faces are always visible from any viewing angle (cos 45° ≈ 0.707 coverage).
// Alpha is faded when the projected screen-space width drops below WIRE_FADE_PX.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_Wire.h"

static const float WIRE_FADE_PX   = 2.5;   // start fade below this screen width (px)
static const float WIRE_MIN_ALPHA = 0.05;   // minimum alpha at extreme distance

StructuredBuffer<WireGpuSpan> g_wires : register(t10);

struct WireVSOut
{
    float4 svPos  : SV_POSITION;
    float3 normal : TEXCOORD0;
    float  alpha  : TEXCOORD1;
};

WireVSOut main(uint vid : SV_VertexID, uint iid : SV_InstanceID)
{
    WireGpuSpan wire = g_wires[iid];

    // ---- Decode vertex index ------------------------------------------------
    // Layout: strip[0..1] × seg[0..WIRE_GPU_SEGS-1] × quadVert[0..5]
    int strip  = vid / (WIRE_GPU_SEGS * 6);   // 0 or 1
    int segVid = vid % (WIRE_GPU_SEGS * 6);
    int seg    = segVid / 6;                   // segment index [0..WIRE_GPU_SEGS)
    int qv     = segVid % 6;                   // vertex within quad [0..5]

    // Quad vertex → (t, side) mapping (two CCW triangles forming one quad):
    //  tri0: 0=(t0,-) 1=(t0,+) 2=(t1,+)
    //  tri1: 3=(t0,-) 4=(t1,+) 5=(t1,-)
    bool isT1   = (qv == 2 || qv == 4 || qv == 5);
    bool isPlus = (qv == 1 || qv == 2 || qv == 4);
    float t     = isT1 ? (float)(seg + 1) / (float)WIRE_GPU_SEGS
                       : (float)seg        / (float)WIRE_GPU_SEGS;
    float side  = isPlus ? 1.0 : -1.0;

    // ---- Catenary centre point ----------------------------------------------
    float3 from   = wire.from;
    float3 to     = wire.to;
    float3 dir    = to - from;
    float3 center = from + dir * t;
    // Parabolic catenary sag: max droop at t=0.5
    float sagOff  = wire.sag * 4.0 * t * (1.0 - t);
    center.y -= sagOff;

    // ---- Camera-facing billboard basis (±45° cross) ------------------------
    float3 wireDir  = normalize(dir);
    float3 camPos   = GetCamera().position;
    float3 midPt    = (from + to) * 0.5;

    // Camera-to-wire vector projected out of the wire axis
    float3 cam2Wire = midPt - camPos;
    float3 projAlong = dot(cam2Wire, wireDir) * wireDir;
    float3 camPerp   = cam2Wire - projAlong;
    float  cpLen     = length(camPerp);

    if (cpLen < 0.001)
    {
        // Camera sits on the wire axis — fall back to world-up projected off wire
        float3 worldUp = float3(0.0, 1.0, 0.0);
        float3 pu      = worldUp - dot(worldUp, wireDir) * wireDir;
        float  puLen   = length(pu);
        camPerp = (puLen > 0.001) ? pu / puLen : float3(0.0, 0.0, 1.0);
    }
    else
    {
        camPerp /= cpLen; // normalize
    }

    // sideways is perpendicular to both wire axis and camera direction
    float3 sideways = normalize(cross(wireDir, camPerp));

    // Two strip directions: +45° and -45° relative to camera perpendicular
    float3 d1 = normalize(sideways + camPerp);    // strip 0: +45°
    float3 d2 = normalize(sideways - camPerp);    // strip 1: -45°
    float3 d  = (strip == 0) ? d1 : d2;
    float3 n  = normalize(cross(wireDir, d));      // face normal (sign is arbitrary here)

    // ---- World position of this vertex -------------------------------------
    float3 worldPos = center + d * (side * wire.radius);

    // The strips are drawn with cull NONE, so the only thing "inside-out" can mean for a
    // wire is its LIGHTING: cross(wireDir, d) points away from the viewer for one of the
    // two ±45° strips (and for the whole cable when seen from the other side), which
    // shaded that strip as if lit from behind. Orient the normal toward the camera so the
    // visible side is always the lit side (2026-09-22).
    if (dot(n, camPos - worldPos) < 0.0)
        n = -n;

    // ---- Alpha fade (screen-space projected width) -------------------------
    float dist       = max(0.001, length(camPos - midPt));
    float screenH    = GetCamera().internal_resolution.y;
    // projection[1][1] = cot(fovY/2) = 1/tan(fovY/2)
    float tanHalfFov = 1.0 / GetCamera().projection[1][1];
    float screenWidPx = (2.0 * wire.radius * screenH * 0.5) / (dist * tanHalfFov);
    float alpha = (screenWidPx < WIRE_FADE_PX)
                ? max(WIRE_MIN_ALPHA, screenWidPx / WIRE_FADE_PX)
                : 1.0;

    WireVSOut o;
    o.svPos  = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    o.normal = n;
    o.alpha  = alpha;
    return o;
}
