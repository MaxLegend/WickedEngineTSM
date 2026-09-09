// =============================================================================
// roadSDF_generateCS.hlsl
// Compute Stage: SDF generation for road network
//
// Output textures:
//   u0 (outputSDF)  — primary road ARRAY: one slice per height band (structLayer).
//                     Slice 0 = ground; >0 = elevated bands. R=d1, G=packedHeightType1, B=U1, A=V1.
//                     A thread (texel, slice) only accumulates master segments whose band == slice,
//                     so a bridge over a ground road lands in a different slice → no merge.
//                     R = UNSIGNED gap to the second nearest ROAD (ROAD_JUNCTION_FAR = none).
//                         The PS reconstructs d2 = d1 + R for the repair ribbon and the crossing
//                         area. Junction GEOMETRY only.
//                     G/B = an AFFINE road-aligned coordinate in ROAD TILE units (U, V).
//                     A = 1024 + (tLo + tHi*8) + gateQ*64, the SORTED pair of the two nearest
//                         coverage TYPES + the clustered-junction gate (POINT-sampled).
//   u2 (outputJoint) — RGBA16F. R = the SIGNED gap between the two nearest coverage TYPES, in the
//                     same canonical order as A's pair. MATERIAL joint only. Separate from u1.R
//                     because the nearest other ROAD and the nearest other SURFACE are different
//                     places (two asphalt streets crossing have no second surface at all).
//                     GB/A = the runner-up TYPE's OWN road frame: (cos,sin) of its wrapped arc
//                     length scaled by its carriageway width, and the lateral distance from its
//                     LEFT edge in metres. Lets the PS sample the crossing surface in the frame
//                     of the road it actually belongs to. Layout: ShaderInterop_RoadSDF.h.
//
// UV coordinate convention (square tiling, no stretching):
//   V = signedLateral / roadWidth + 0.5  →  [0..1] across road
//   U = arcLength / roadWidth            →  1 UV unit = 1 road-width along road
//
// With this convention texScale=1 in PS gives perfectly square tiles.
// Larger texScale = more tiles per road-width; smaller = fewer.
//
// Secondary road carries data for the closest road with a DIFFERENT roadID,
// consumed by the PS for seamless layered intersection blending.
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_RoadSDF.h"

PUSHCONSTANT(push, RoadSDFPushConstants);

ByteAddressBuffer        segmentBuffer : register(t0);
RWTexture2DArray<float4> outputSDF     : register(u0);  // primary road, one slice per height band
RWTexture2D<float4>      outputSDF2    : register(u1);  // junction blend field (slice-0 thread only)
// COVERAGE JOINT field (socrep 2026-09-07). One scalar: the SIGNED gap between the two nearest
// coverage TYPES, in canonical (sorted-by-type) order — > 0 means the LOWER type is nearer.
//
// It is a separate resource because it answers a different question than outputSDF2.R does.
// outputSDF2.R is the gap to the second nearest ROAD: that is what shapes the junction (kerbs
// suppressed inside the crossing, UV-repair ribbon on the medial line), and at a crossroads of
// two ASPHALT streets it is zero — correctly. The MATERIAL boundary, though, lives where two
// different SURFACES meet, which at that same texel may be metres away at the pavement. Deriving
// one from the other is what produced the dithered joint: the "type of the second road" is chosen
// by an argmin over roads and hops between neighbouring texels, taking the published sign with
// it, so a bilinear filter turned each hop into a one-texel ramp = a blocky staircase.
//
// (socrep 2026-09-08) It now carries THREE more channels: the runner-up type's OWN road frame
// (GB = (cos,sin) of the wrapped arc length, scaled by that road's width; A = metres from its
// LEFT edge). Full rationale for the encoding is in ShaderInterop_RoadSDF.h.
RWTexture2D<float4>      outputJoint   : register(u2);  // coverage joint: gap + runner-up frame

// Clustered intersections for the junction patch. Matches RoadNodeGPU (32 bytes):
//   positionAndType: xyz = junction CENTRE (world), w = node type (unused here)
//   junctionData   : x = gate radius (m, gate=1 inside)
//                    y = gate fade-out radius (m, gate=0 outside)
//                    z = patch orientation (rad) = atan2(dirZ, dirX) of the dominant road
//                    w = tile size (m)     = per-lane width of the dominant road
// The CPU (RoadGraph::UpdateGPUBuffer) merges every lane-crossing node of one crossroad into a
// single entry and keeps the circles disjoint. The circle is only an outer GATE plus the source
// of the patch's UV frame — the patch SHAPE comes from the SDF itself (see the main function).
struct RoadNodeData { float4 positionAndType; float4 junctionData; };
StructuredBuffer<RoadNodeData> nodeBuffer : register(t1);

// =============================================================================
// Distance functions
// =============================================================================

float2 DistanceToLineSegment2D(float2 p, float2 a, float2 b)
{
    float2 ab = b - a;
    float2 ap = p - a;
    float abLenSq = dot(ab, ab);

    if (abLenSq < 0.0001f)
        return float2(length(p - a), 0.0f);

    float t = saturate(dot(ap, ab) / abLenSq);
    float2 closest = a + t * ab;
    return float2(length(p - closest), t);
}

// Flat-end variant: no semicircular cap — returns large dist outside segment range
float2 DistanceToLineSegmentFlat2D(float2 p, float2 a, float2 b)
{
    float2 ab = b - a;
    float2 ap = p - a;
    float abLenSq = dot(ab, ab);

    if (abLenSq < 0.0001f)
        return float2(10000.0f, 0.0f);

    float t = dot(ap, ab) / abLenSq;
    if (t < 0.0f || t > 1.0f)
        return float2(10000.0f, saturate(t));

    float2 closest = a + t * ab;
    return float2(length(p - closest), t);
}

float2 EvaluateBezier2D(float2 p0, float2 p1, float2 p2, float2 p3, float t)
{
    float omt = 1.0f - t;
    float w0  = omt * omt * omt;
    float w1  = 3.0f * omt * omt * t;
    float w2  = 3.0f * omt * t * t;
    float w3  = t * t * t;
    return w0 * p0 + w1 * p1 + w2 * p2 + w3 * p3;
}

float EvaluateBezierY(float y0, float y1, float y2, float y3, float t)
{
    float omt = 1.0f - t;
    float w0  = omt * omt * omt;
    float w1  = 3.0f * omt * omt * t;
    float w2  = 3.0f * omt * t * t;
    float w3  = t * t * t;
    return w0 * y0 + w1 * y1 + w2 * y2 + w3 * y3;
}

// =============================================================================
// Segment SDF
// Returns float4(distanceSDF, bestT, heightAtClosestPoint, signedLateral)
// distanceSDF < 0 = inside road footprint
// =============================================================================

// longitudinalExt (out): signed world-space distance the query point lies BEYOND the
// segment endpoint, measured along the end tangent. 0 inside the segment body.
// It extends U past the rounded end-cap so the texture continues straight instead of
// collapsing to a constant-U singularity (the "swirl" at nodes / stretch at dead-ends).
float4 CalculateSegmentSDF(float2 worldXZ,
                           float2 startXZ, float2 endXZ,
                           float2 ctrl1XZ, float2 ctrl2XZ,
                           float startY,   float endY,
                           float ctrl1Y,   float ctrl2Y,
                           float halfWidth, float curveStrength,
                           out float longitudinalExt)
{
    float minDist;
    float bestT;
    float signedLateral = 0.0f;
    longitudinalExt = 0.0f;

    if (curveStrength < 0.01f)
    {
        float2 result    = DistanceToLineSegmentFlat2D(worldXZ, startXZ, endXZ);
        minDist          = result.x - halfWidth;
        bestT            = result.y;

        float2 closestPt = startXZ + bestT * (endXZ - startXZ);
        float2 segDir    = endXZ - startXZ;
        float  segLen    = length(segDir);
        segDir           = (segLen > 0.001f) ? segDir / segLen : float2(1, 0);
        float2 perpDir   = float2(-segDir.y, segDir.x);
        signedLateral    = dot(worldXZ - closestPt, perpDir);
    }
    else
    {
        // Curved segment: sample bezier into 32 chords and query each chord
        const int SAMPLES = 32;
        float bestRawDist = 10000.0f;
        bestT = 0.0f;

        float2 prevPt = startXZ;

        [unroll]
        for (int i = 1; i <= SAMPLES; ++i)
        {
            float  t         = float(i) / float(SAMPLES);
            float2 currentPt = EvaluateBezier2D(startXZ, ctrl1XZ, ctrl2XZ, endXZ, t);
            float2 result    = DistanceToLineSegment2D(worldXZ, prevPt, currentPt);

            if (result.x < bestRawDist)
            {
                bestRawDist    = result.x;
                float segT     = float(i - 1) / float(SAMPLES);
                float segTNext = t;
                bestT          = lerp(segT, segTNext, result.y);
            }
            prevPt = currentPt;
        }
        minDist = bestRawDist - halfWidth;

        // Signed lateral from bezier tangent at bestT
        float  omt     = 1.0f - bestT;
        float2 tangent = 3.0f * omt * omt * (ctrl1XZ - startXZ)
                       + 6.0f * omt * bestT * (ctrl2XZ - ctrl1XZ)
                       + 3.0f * bestT * bestT * (endXZ - ctrl2XZ);

        float2 closestPt = EvaluateBezier2D(startXZ, ctrl1XZ, ctrl2XZ, endXZ, bestT);
        float2 perpDir   = float2(-tangent.y, tangent.x);
        float  tanLen    = length(tangent);
        float2 tanDir    = (tanLen > 0.001f) ? tangent / tanLen   : float2(1, 0);
        perpDir          = (tanLen > 0.001f) ? perpDir / tanLen : float2(0, 1);

        float2 toP    = worldXZ - closestPt;
        signedLateral = dot(toP, perpDir);

        // End-cap region: bestT clamped to a true segment endpoint → the longitudinal
        // component of toP would otherwise be discarded (U pins to a constant, V fans out
        // radially = the swirl). Project it onto the end tangent so U continues straight
        // past the cap (forward at the end, backward before the start).
        if (bestT >= 0.9999f || bestT <= 0.0001f)
            longitudinalExt = dot(toP, tanDir);
    }

    float height = (curveStrength < 0.01f)
        ? lerp(startY, endY, bestT)
        : EvaluateBezierY(startY, ctrl1Y, ctrl2Y, endY, bestT);

    return float4(minDist, bestT, height, signedLateral);
}

// =============================================================================
// Pack roadType into fractional part of height for single-channel storage
// Encoding: intH + roadType * 0.01 + fracH * 0.001
// =============================================================================

float PackHeightType(float height, float roadType)
{
    float intH;
    float fracH = modf(height, intH);
    return intH + roadType * 0.01f + fracH * 0.001f;
}

// =============================================================================
// Main
// =============================================================================

[numthreads(ROAD_SDF_GROUPSIZE, ROAD_SDF_GROUPSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    // Dirty-region dispatch: groups start at the dirty rect's group boundary.
    // Recover absolute texel coords by adding the group offset derived from dirtyRectMin.
    uint2 dirtyMin   = uint2(push.dirtyRectMin & 0xFFFFu, push.dirtyRectMin >> 16u);
    uint2 dirtyMax   = uint2(push.dirtyRectMax & 0xFFFFu, push.dirtyRectMax >> 16u);
    uint2 groupOff   = (dirtyMin / ROAD_SDF_GROUPSIZE) * ROAD_SDF_GROUPSIZE;
    uint2 texelId    = DTid.xy + groupOff;

    // Array slice = height band. The dirty-rect group offset only shifts XY; Z passes through.
    uint  slice      = DTid.z;

    // Bounds checks — must use texelId from here on
    if (texelId.x >= push.resolution || texelId.y >= push.resolution)
        return;

    // Skip texels outside the dirty region (partial update: keep existing value)
    if (texelId.x < dirtyMin.x || texelId.y < dirtyMin.y ||
        texelId.x > dirtyMax.x || texelId.y > dirtyMax.y)
        return;

    if (push.segmentCount == 0)
    {
        outputSDF[uint3(texelId, slice)] = float4(1000.0f, 0.0f, 0.0f, 10.5f);
        if (slice == 0u)
        {
            outputSDF2[texelId] = float4(ROAD_JUNCTION_FAR, 0.0f, 0.0f, 0.0f); // no crossing road
            // No second coverage: a huge gap, and a DEGENERATE frame (zero radius). The PS reads
            // the radius as roadWidth2 and clamps it, so a zero here can never scale a texture.
            outputJoint[texelId] = float4(ROAD_JUNCTION_FAR, 0.0f, 0.0f, 0.0f);
        }
        return;
    }

    // Map texel to world-space XZ (half-pixel offset prevents boundary sampling artifacts)
    float  pixelSize  = push.worldScale.x / push.resolution;
    float2 safeOrigin = push.worldOrigin - float2(pixelSize * 0.5f, pixelSize * 0.5f);
    float2 safeScale  = push.worldScale  + float2(pixelSize, pixelSize);

    float2 uv      = (float2(texelId) + 0.5f) * push.resolution_rcp;
    float2 worldXZ = safeOrigin + uv * safeScale;

    // =========================================================================
    // MASTER LANE tracking → road SDF (outputSDF)
    // data2.x = total road width (all lanes); lnCount = total lane count
    // =========================================================================
    float bestDist      = 10000.0f;   // distance of the ATTRIBUTE-owning segment (tie-preferred)
    float bestMinDist   = 10000.0f;   // true minimum distance over all segments in this slice
    float bestHeight    = 0.0f;
    float bestU_raw     = 0.0f;
    float bestSignedLat = 0.0f;
    uint  bestLaneCount = 1u;
    float bestLaneWidth = 3.0f;   // total road width for best master segment
    float bestType      = 0.0f;

    // Junction-shape analysis (slice-0 patch): the nearest distance PER COVERAGE TYPE.
    //
    // WHY THE COVERAGE JOINT IS MEASURED PER TYPE AND NOT BETWEEN "the two nearest ROADS"
    // (socrep 2026-09-07, third pass at the dithered material joint).
    //
    // The magnitude jd2 - jd1 is fine: an order statistic of continuous functions is continuous,
    // so it does not jump when "which road is second" changes. What jumps is the SIGN. The sign
    // is the canonical order of the two TYPES involved, and those types come from whichever two
    // roads happen to be nearest — an argmin that alternates from texel to texel beside a
    // junction. Concretely, next to a crossroads with pavements: one texel's runner-up is the
    // other asphalt street, so the pair is (asphalt, asphalt), the types are equal and NOTHING
    // is blended; its neighbour's runner-up is the pavement 1 m further out, so the pair becomes
    // (asphalt, concrete) at a gap of ~1 m and it blends in ~38% pavement. Neighbouring texels
    // alternate between 0% and 38% of a light material on dark asphalt — the speckle of chips
    // scattered around every crossing, and the staircase along every joint. No encoding fix
    // downstream can repair that, because the QUANTITY being encoded depends on an argmin.
    //
    // A minimum over a FIXED set is continuous, so dType[t] = "distance to the nearest road of
    // type t" is a continuous field per type — it does not care WHICH road of that type is the
    // nearest one, so nothing alternates. The two smallest of those, their difference and its
    // sign are then continuous too, and the sign flips exactly where they are equal (gap == 0).
    // The joint is smooth by construction, everywhere, including where three or more arms meet.
    //
    // This table feeds the COVERAGE JOINT only (outputJoint / u2). Junction GEOMETRY keeps the
    // road-based pair below — see the jd1/jd2 note.
    //
    // Slot 7 = building apron (its type rides +8, see below): keeping it in the table means an
    // apron still WINS the nearest-type contest where it should, and the resulting pair encodes
    // to typePack > 54, which the PS already reads as "no junction data".
    float dType[8];
    // (socrep 2026-09-08) …and the FRAME of that same nearest road, so the PS can sample the
    // crossing surface in ITS OWN coordinates instead of re-tiling the own road's UV. Tracked
    // alongside the distance because "the runner-up type" is only known after the loop, and
    // re-running the segment loop for it would double the cost of the whole bake (the bezier
    // arc-length integration below is its most expensive part). 3 extra registers per slot.
    float uType[8];    // arc length along that road (m)
    float latType[8];  // metres from that road's LEFT edge
    float wType[8];    // that road's full carriageway width (m)
    [unroll] for (uint ti = 0u; ti < 8u; ++ti)
    {
        dType[ti]   = 10000.0f;
        uType[ti]   = 0.0f;
        latType[ti] = 0.0f;
        wType[ti]   = 3.0f;
    }

    // The two nearest ROADS (by roadID, not by segment — consecutive segments of one road meet at
    // shared nodes and would otherwise register as a false "second road"). This pair still drives
    // the JUNCTION GEOMETRY, and only that: |jd2 - jd1| = 0 is the SDF medial axis where the UV
    // frame flips (the repair ribbon), and jd2 < 0 means the texel is inside a second road too
    // (the crossing area, which suppresses kerb/pavement/markings). Both are about roads meeting,
    // regardless of what they are surfaced with, so they must NOT be derived from dType[]: at a
    // crossroads of two asphalt streets there is no second TYPE at all, and every such junction
    // would lose its kerb suppression and grow a kerb straight across the carriageway.
    float jd1 = 10000.0f, jd2 = 10000.0f;
    uint  jr1 = 0xFFFFFFFFu;              // roadID of the nearest (the only one compared against)

    for (uint i = 0; i < push.segmentCount; ++i)
    {
        uint   byteOff = i * 96u;
        float4 data0   = asfloat(segmentBuffer.Load4(byteOff +  0));
        float4 data1   = asfloat(segmentBuffer.Load4(byteOff + 16));
        float4 data2   = asfloat(segmentBuffer.Load4(byteOff + 32));
        float4 data3   = asfloat(segmentBuffer.Load4(byteOff + 48));
        float4 data4   = asfloat(segmentBuffer.Load4(byteOff + 64));
        float4 data5   = asfloat(segmentBuffer.Load4(byteOff + 80));

        // Height band (array slice) this segment is rasterised into. Skip segments
        // that belong to a different slice → spatial separation of overlapping roads.
        uint   segBand = (uint)(data5.x + 0.5f);

        float2 startXZ = data0.xy;
        float2 endXZ   = data0.zw;
        float2 ctrl1XZ = data1.xy;
        float2 ctrl2XZ = data1.zw;

        float curveStrength = data2.y;
        float roadType      = data2.z;
        uint  flags         = (uint)data2.w;  // numeric cast: C++ packs flags as static_cast<float>(uint32)

        bool isMaster  = (flags & ROAD_FLAG_IS_MASTER)  != 0u;

        // (socrep) APRON MARKER rides in the ROAD TYPE field. There is no spare channel — R/G/B/A
        // are distance / height+type / U / V+laneCount — but the type only ever uses 0..6, so
        // bit 3 of it is free. +8 flags the texel as a building apron; the PS masks it off before
        // using the type to pick per-type textures, so an apron still gets exactly the asphalt of
        // the road it copied its type from.
        if ((flags & ROAD_FLAG_IS_APRON) != 0u)
            roadType += 8.0f;

        float startY = data3.x;
        float endY   = data3.y;
        float ctrl1Y = data3.z;
        float ctrl2Y = data3.w;

        float segAccumLength = data4.y;
        float segLength      = max(data4.z, 0.001f);
        uint  packedLane     = (uint)data4.w;
        uint  lnCount        = max(packedLane % 16u, 1u);

        // ---- MASTER: road SDF (only segments in THIS slice's height band) ----
        if (isMaster && segBand == slice)
        {
            float halfWidth = data2.x * 0.5f;  // total road half-width
            float laneWidth = data2.x;          // total road width stored in data2.x for master

            float  segLongExt;
            float4 result = CalculateSegmentSDF(
                worldXZ, startXZ, endXZ, ctrl1XZ, ctrl2XZ,
                startY, endY, ctrl1Y, ctrl2Y,
                halfWidth, curveStrength, segLongExt
            );

            float segDist   = result.x;
            float segT      = result.y;
            float segY      = result.z;
            float signedLat = result.w;

            // (socrep) ROAD CONSTRUCTION — NO geometric cut here, by design.
            // There used to be a "paving front" (data5.y) that made a segment stop contributing
            // past a fraction of its length, so a road under construction physically grew out of
            // the ground. It was removed: everything downstream of this loop is decided by
            // "which segment is nearest" — the surface UV frame, the junction field written to
            // outputSDF2, the road-vs-road blend — so a road that is only PARTLY rasterised is a
            // different road to all of them. Texture continuity and crossings visibly broke while
            // the front moved. A road is now always rasterised WHOLE from the moment it is drawn
            // and construction shows only in the SURFACE (data2.z, roadType above: dirt -> gravel
            // -> the type the player ordered). data5.y is reserved and always 0.

            float arcLen = 0.0f;
            if (curveStrength >= 0.01f)
            {
                const int ARC_SAMPLES = 16;
                float2 prevPt = startXZ;
                [unroll]
                for (int ai = 1; ai <= ARC_SAMPLES; ++ai)
                {
                    float  ti     = (float(ai) / float(ARC_SAMPLES)) * segT;
                    float2 currPt = EvaluateBezier2D(startXZ, ctrl1XZ, ctrl2XZ, endXZ, ti);
                    arcLen       += length(currPt - prevPt);
                    prevPt        = currPt;
                }
            }
            else
            {
                arcLen = segLength * segT;
            }
            // segLongExt continues U straight through the end-cap (0 inside the body).
            float rawArcLength = segAccumLength + arcLen + segLongExt;

            // SDF footprint = TRUE minimum distance (smooth union). Decoupled from the
            // tie-preference below: consecutive segments of the SAME road meet at a shared
            // node with near-equal distance AND height, so the "prefer lower" tie rule used
            // to flip chaotically there and inflate the written distance by up to kTieEps,
            // gnawing the road edge. Always keeping the real minimum here removes that.
            bestMinDist = min(bestMinDist, segDist);

            // Nearest-distance-per-TYPE accumulation (replaces the old two-nearest-by-roadID
            // tracking — see the dType[] note above for why an argmin over roads made the
            // published field discontinuous). No roadID test is needed any more: consecutive
            // segments of one road can no longer masquerade as "a second road", because two
            // segments of the same type simply both feed the same slot's min().
            // An apron carries roadType + 8 (see the ROAD_FLAG_IS_APRON block above), so the
            // clamp parks every apron in slot 7 without a separate branch.
            uint segTypeSlot = min((uint)(roadType + 0.5f), 7u);
            // Lateral measured from the LEFT edge, in metres — the same quantity the PS gets as
            // V1 * roadWidth for the own surface (V1 = -signedLat / width + 0.5), so the own and
            // crossing frames are literally the same expression and the role swap at wHi = 0.5
            // evaluates identically on both sides.
            float segLatEdge = laneWidth * 0.5f - signedLat;
            [unroll] for (uint ts = 0u; ts < 8u; ++ts)
            {
                bool hit    = (ts == segTypeSlot) && (segDist < dType[ts]);
                dType[ts]   = hit ? segDist      : dType[ts];
                uType[ts]   = hit ? rawArcLength : uType[ts];
                latType[ts] = hit ? segLatEdge   : latType[ts];
                wType[ts]   = hit ? laneWidth    : wType[ts];
            }

            // Two-nearest tracking by ROAD — junction geometry only (see the jd1/jd2 note above).
            // Its TYPES are deliberately not recorded any more: the coverage pair now comes from
            // dType[], which cannot flip between texels the way "the second road" does.
            uint segRoadID = (uint)(data4.x + 0.5f);
            if (segDist < jd1)
            {
                if (segRoadID != jr1) { jd2 = jd1; }
                jd1 = segDist; jr1 = segRoadID;
            }
            else if (segRoadID != jr1 && segDist < jd2)
            {
                jd2 = segDist;
            }

            // Prefer the LOWER road on a near-tie. Where a bridge passes directly over a
            // ground road both centerlines project to ~the same texel (2-D distance ≈ equal);
            // keeping the ground (lower) road here preserves its SDF footprint so it is not
            // "cut" by the overpass. The elevated bridge deck samples the bridge elsewhere along
            // its span (where it is the sole road), and ground pixels hide any bridge via the
            // vertical discard in the PS. kTieEps (m) is the overlap tolerance.
            const float kTieEps = 0.5f;
            if (segDist < bestDist - kTieEps ||
                (segDist < bestDist + kTieEps && segY < bestHeight))
            {
                bestDist      = segDist;
                bestHeight    = segY;
                bestU_raw     = rawArcLength;
                bestSignedLat = signedLat;
                bestLaneCount = lnCount;
                bestLaneWidth = laneWidth;
                bestType      = roadType;
            }
        }

    }

    bestDist    = clamp(bestDist,    -1000.0f, 1000.0f);
    bestMinDist = clamp(bestMinDist, -1000.0f, 1000.0f);

    // =========================================================================
    // Road surface UV (master lane)
    // V: 0=left, 0.5=center, 1=right.  U: normalised by PER-LANE width so
    // texture density stays consistent regardless of total lane count.
    // =========================================================================
    float perLaneWidth = bestLaneWidth / max((float)bestLaneCount, 1.0f);
    // Clamp to [0,1]: negative V causes laneCount to decode as (laneCount-1) in PS,
    // which inflates V1 by 10 and produces bright triangular edge artifacts.
    float finalV1 = saturate((-bestSignedLat) / max(bestLaneWidth, 0.001f) + 0.5f);
    float finalU1 = bestU_raw        / max(perLaneWidth,  0.001f);

    // Primary: R=roadDist, G=packedHeightType, B=U, A=V+laneCount*10 — written to THIS slice.
    // R uses the true minimum distance (clean edge); G/B/A carry the tie-preferred attributes.
    outputSDF[uint3(texelId, slice)] = float4(
        bestMinDist,
        PackHeightType(bestHeight, bestType),
        finalU1,
        finalV1 + (float)bestLaneCount * 10.0f
    );

    // =========================================================================
    // Junction patch field (outputSDF2) — SHAPED BY THE SDF, not a disk.
    //
    // The per-segment UV (U = arc length of the nearest segment, V = its lateral) is only C0
    // WITHIN one road, so at a crossing the nearest-segment assignment flips between texels and
    // the tiling swirls (the classic SDF-junction artifact). A radius-based patch is a crude
    // over-approximation of "UV is bad around here": it also covers plenty of perfectly clean
    // road, which reads as a big stamp over the crossing. Two exact scalars replace it:
    //
    //   |gap| ~ 0      → the SDF MEDIAL AXIS between the two nearest coverage types. Ownership is
    //                    decided by comparing those very distances, so this IS the discontinuity
    //                    surface — a thin organic ribbon following wherever the two fields meet.
    //   d2 < 0         → the texel is inside a SECOND road as well = the true intersection area
    //                    (an exact "blob" of the crossing outline, whatever the road widths).
    //
    // Rather than baking the two masks here, the raw gap is stored: the PS already has d1
    // (sdfSample.r), so it derives both masks itself — which frees a channel for the type pair
    // and, more importantly, makes the coverage boundary a smooth interpolated isoline
    // (gap == 0) instead of a point-sampled texel staircase.
    //
    // Channels:
    //   R = UNSIGNED gap to the second nearest ROAD (junction geometry)        [linear]
    //   G/B = affine road-aligned coordinate in ROAD TILE units (never swirls) [linear]
    //   A = 1024 + (tLo + tHi*8) + gateQ*64: the SORTED type pair + gate       [POINT sample only]
    //   u2 = SIGNED gap between the two nearest coverage TYPES (material joint) [linear]
    //
    // The clustered junction circle from the CPU survives only as an outer GATE (so two roads
    // merely running side by side don't grow a ribbon along their whole length), never as shape;
    // it is folded into d2 so no separate channel is needed.
    // Gated by bestMinDist < kMaxJunctionReach so off-road texels skip the node loop.
    // =========================================================================
    if (slice == 0u)
    {
        const float kMaxJunctionReach = 90.0f; // m: cull texels far from any road

        float  gate      = 0.0f;       // outer limiter from the clustered junction circles
        float2 patchXZ   = worldXZ;    // centre of the owning junction
        float  patchAng  = 0.0f;       // its orientation (rad)
        float  patchTile = 3.0f;       // its tile size (m) = dominant road per-lane width

        if (bestMinDist < kMaxJunctionReach)
        {
            // Owner = the junction whose NORMALISED distance is smallest. The CPU keeps the
            // circles disjoint, so inside a circle this is unambiguous and the UV frame is stable.
            float bestScore = 1e9f;
            for (uint n = 0u; n < push.nodeCount; ++n)
            {
                RoadNodeData nd = nodeBuffer[n];
                float2 nodeXZ = nd.positionAndType.xz;
                float  rFull  = max(nd.junctionData.x, 0.01f);
                float  rFade  = max(nd.junctionData.y, rFull + 0.01f);
                float  dNode  = distance(worldXZ, nodeXZ);

                gate = max(gate, 1.0f - smoothstep(rFull, rFade, dNode));

                float score = dNode / rFade;
                if (score < bestScore)
                {
                    bestScore = score;
                    patchXZ   = nodeXZ;
                    patchAng  = nd.junctionData.z;
                    patchTile = max(nd.junctionData.w, 0.1f);
                }
            }
        }

        // =====================================================================
        // CANONICAL PAIR + SIGNED GAP (socrep 2026-09-07) — the fix for the DITHERED material
        // joint where two road types meet (asphalt against concrete).
        //
        // THE BUG. R used to be d2 (the crossing road's distance) and A used to be
        // jt1 + jt2*8 with jt1 = "the NEARER road's type". The PS then blended
        //     lerp(own(jt1), cross(jt2), w),  w = f(d2 - d1)
        // where the IDENTITY (jt1/jt2) is a POINT sample of this texel and the WEIGHT comes from
        // BILINEARLY filtered distances. Those two disagree about where the boundary is: the
        // identity flips at a texel-centre boundary, the w = 0.5 isoline sits wherever the
        // interpolated fields actually cross — up to half a texel (~0.5 m) apart. The gap changes
        // by ~2 m per metre of ground, so half a texel off the medial line the weight is already
        // ~0.13 instead of 0.5 — with the identity swapped, that texel shows 87% of the WRONG
        // material. Neighbouring texels swap back. That is the checkerboard, and it is loudest
        // between the two most different colours (dark asphalt vs light concrete).
        //
        // THE FIX. Publish something the PS can blend from a SINGLE smooth quantity:
        //   * the type pair is stored SORTED (tLo, tHi), so it is the SAME value on both sides of
        //     the medial line — nothing left to flip per texel;
        //   * R carries the SIGNED gap in that canonical order (> 0 = the low-type road is
        //     nearer), so the PS derives both the identity and the weight from one bilinear
        //     value and the two can no longer disagree.
        // The old d2 is not lost: |gap| = d2 - d1, so the PS reconstructs d2 = d1 + |R|.
        //
        // THE GATE DOES NOT TOUCH R ANY MORE. It used to be folded into the distance additively,
        // which was safe while R was unsigned. With a SIGNED R the same bias has to follow
        // sign(R) — and that puts a ±kGateBias JUMP across the zero crossing, which the bilinear
        // filter then spreads over ONE texel. The coverage boundary snapped to texel edges: a
        // blocky staircase along every material joint, and it showed up even between two PARALLEL
        // roads, where the gate is 0 along their whole length. R is therefore published UNGATED
        // (perfectly smooth through zero) and the gate rides in A, quantised — only the UV-repair
        // ribbon reads it, and there a point-sampled gate is harmless.
        //
        // THE JOINT MOVED TO ITS OWN FIELD, MEASURED BETWEEN TYPES (third pass, same day). The
        // two fixes above made the ENCODING consistent, but the quantity being encoded still
        // came from "the two nearest roads": its magnitude was fine (an order statistic is
        // continuous) while its SIGN — the canonical order of those two roads' types — flipped
        // wherever the runner-up road changed, which beside a junction is every other texel.
        // See the dType[] comment for the worked example. The material joint therefore now reads
        // a separate per-TYPE field (outputJoint), and R goes back to being the plain road gap
        // the junction geometry has always needed. Trying to serve both from one channel is what
        // made every previous attempt trade one artifact for another.
        // =====================================================================
        // The two nearest COVERAGE TYPES (not roads — see the dType[] note in the main loop).
        // Both dA and dB are minima over fixed sets, so both are continuous in world space, and
        // so is their difference; the identity swap lands exactly on dA == dB, where the gap is
        // zero. Nothing here can step between texels.
        uint  tA = 0u; float dA = 10000.0f;
        [unroll] for (uint ta = 0u; ta < 8u; ++ta)
            if (dType[ta] < dA) { dA = dType[ta]; tA = ta; }
        // Second nearest type. If there is only one type anywhere near, tB stays == tA: the pair
        // degenerates to (t, t), the PS sees jTypeLo == jTypeHi and does no blending at all.
        // (The old code left the missing partner at type 0 = DIRT, which falsely advertised a
        // dirt road next to every isolated asphalt one.)
        uint  tB = tA; float dB = 10000.0f;
        [unroll] for (uint tb = 0u; tb < 8u; ++tb)
            if (tb != tA && dType[tb] < dB) { dB = dType[tb]; tB = tb; }

        // (socrep 2026-09-08) THE RUNNER-UP TYPE'S OWN FRAME — pulled out with an unrolled select
        // so nothing indexes a register array dynamically (that would spill the whole table to
        // scratch memory). When tB == tA (only one surface anywhere near) this resolves to the own
        // road's own frame, which is harmless: jTypeLo == jTypeHi there and the PS blends nothing.
        float u2raw = 0.0f, lat2raw = 0.0f, w2raw = 3.0f;
        [unroll] for (uint tk = 0u; tk < 8u; ++tk)
        {
            bool sel = (tk == tB);
            u2raw    = sel ? uType[tk]   : u2raw;
            lat2raw  = sel ? latType[tk] : lat2raw;
            w2raw    = sel ? wType[tk]   : w2raw;
        }
        const float w2   = max(w2raw, 0.001f);
        const float lat2 = clamp(lat2raw, 0.0f, w2);
        // Longitudinal position as a point on a circle of radius w2 — see ShaderInterop_RoadSDF.h
        // for why an angle and not a length, and why the radius carries the width.
        const float phi2 = u2raw * (6.283185307f / ROAD_JOINT_U_WRAP);
        const float2 dir2 = float2(cos(phi2), sin(phi2)) * w2;

        float tLoOut = (float)min(tA, tB);
        float tHiOut = (float)max(tA, tB);
        // COVERAGE JOINT (u2): signed gap between the two nearest TYPES, canonical order.
        // Ties (tA == tB) take the first branch: the pair is one type, so the sign is unused and
        // the huge positive gap simply reads as "no second coverage anywhere near".
        float typeGap    = (tA <= tB) ? (dB - dA) : (dA - dB);
        float typeGapOut = clamp(typeGap, -ROAD_JUNCTION_FAR, ROAD_JUNCTION_FAR);

        // JUNCTION GEOMETRY (u1.R): unsigned gap to the second nearest ROAD, exactly as before the
        // coverage work started. The PS reconstructs the crossing road's SDF as d2 = d1 + R.
        float gapOut = clamp(jd2 - jd1, 0.0f, ROAD_JUNCTION_FAR);

        // Affine road-aligned frame of the owning junction, in TILE units (1 tile = one lane
        // width of the dominant road = exactly one texture repeat at texScale 1, matching the
        // road surface). Values stay small (a few tiles) → safe in the fp16 blend texture.
        float2 dir     = float2(cos(patchAng), sin(patchAng));
        float2 perp    = float2(-dir.y, dir.x);
        float2 rel     = worldXZ - patchXZ;
        float  invTile = 1.0f / patchTile;
        float  uTiles  = dot(rel, dir)  * invTile;
        // Negated to match the road's V convention (V = -signedLateral / width + 0.5).
        float  vTiles  = -dot(rel, perp) * invTile;

        // A = 1024 + typePack + gateQ*64.
        //   typePack = tLo + tHi*8, CANONICAL (sorted) order — see the note above. Both types come
        //     from the per-type distance table, not from bestType: bestType goes through the
        //     bridge tie-break (kTieEps + "prefer lower"), so within ~0.5 m of the medial line it
        //     flips per texel while the blend weight does not. An APRON lands in dType slot 7,
        //     which pushes typePack past 54 and the PS reads that as "no junction data".
        //   gateQ = the clustered-junction gate in 16 steps (ribbon only).
        //   +1024 is a VALIDITY WINDOW: everything the CS writes lands in [1024, 2048), where
        //     every integer is still exact in fp16 (the significand is 11 bits). The ClearUAV
        //     fill (ROAD_JUNCTION_FAR = 500) and the "no segments" write (0) fall outside it, so
        //     an untouched texel can never be mistaken for a type pair.
        float gateQ    = floor(saturate(gate) * 15.0f + 0.5f);
        float typePack = tLoOut + tHiOut * 8.0f;
        outputSDF2[texelId]  = float4(gapOut, uTiles, vTiles, 1024.0f + typePack + gateQ * 64.0f);
        outputJoint[texelId] = float4(typeGapOut, dir2.x, dir2.y, lat2);
    }
}
