// =============================================================================
// roadSDF_generateCS.hlsl
// Compute Stage: SDF generation for road network
//
// Output textures:
//   u0 (outputSDF)  — primary road ARRAY: one slice per height band (structLayer).
//                     Slice 0 = ground; >0 = elevated bands. R=d1, G=packedHeightType1, B=U1, A=V1.
//                     A thread (texel, slice) only accumulates master segments whose band == slice,
//                     so a bridge over a ground road lands in a different slice → no merge.
//                     R = d2: SDF of the nearest road with a DIFFERENT roadID (ROAD_JUNCTION_FAR
//                         = none). The PS derives the repair ribbon (|d1-d2| small), the crossing
//                         area (d2 < 0) and the coverage crossfade from it.
//                     G/B = an AFFINE road-aligned coordinate in ROAD TILE units (U, V).
//                     A = jt1 + jt2*8, the nearest and crossing road types (POINT-sampled).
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
            outputSDF2[texelId] = float4(ROAD_JUNCTION_FAR, 0.0f, 0.0f, 0.0f); // no crossing road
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

    // Junction-shape analysis (slice-0 patch): the RAW nearest master distance and the nearest
    // one belonging to a DIFFERENT road. UV ownership in this shader is decided by comparing
    // segDist, so |jd1 - jd2| == 0 is EXACTLY the surface where the UV frame flips (the SDF
    // medial axis), and jd2 < 0 means "this texel is inside a second road too" = the real
    // intersection area. Both are used instead of a radius to shape the patch.
    float jd1 = 10000.0f, jd2 = 10000.0f;
    uint  jr1 = 0xFFFFFFFFu;              // roadID of the nearest (the only one compared against)
    float jt1 = 0.0f, jt2 = 0.0f;         // their road TYPES (jt2 = the crossing coverage)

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

            // Two-nearest tracking by ROAD (not by segment: consecutive segments of one road
            // meet at shared nodes and would otherwise register as a false "second road").
            uint segRoadID = (uint)(data4.x + 0.5f);
            if (segDist < jd1)
            {
                if (segRoadID != jr1) { jd2 = jd1; jt2 = jt1; }
                jd1 = segDist; jr1 = segRoadID; jt1 = roadType;
            }
            else if (segRoadID != jr1 && segDist < jd2)
            {
                jd2 = segDist; jt2 = roadType;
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
    //   |d1 - d2| ~ 0  → the SDF MEDIAL AXIS between two roads. Ownership is decided by comparing
    //                    those very distances, so this IS the discontinuity surface — a thin
    //                    organic ribbon that follows wherever the two distance functions meet.
    //   d2 < 0         → the texel is inside a SECOND road as well = the true intersection area
    //                    (an exact "blob" of the crossing outline, whatever the road widths).
    //
    // Rather than baking the two masks here, the RAW d2 is stored: the PS already has d1
    // (sdfSample.r), so it derives both masks itself — which frees a channel for the crossing
    // road's TYPE and, more importantly, makes the coverage boundary a smooth interpolated
    // isoline (d1 == d2) instead of a point-sampled texel staircase.
    //
    // Channels:
    //   R = d2, the crossing road's SDF in metres (ROAD_JUNCTION_FAR = none)  [linear]
    //   G/B = affine road-aligned coordinate in ROAD TILE units (never swirls) [linear]
    //   A = jt1 + jt2*8: types of the nearest and of the crossing road         [POINT sample only]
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

        // Fold the gate into the distance itself: outside the junction circles d2 is BIASED away,
        // so every mask the PS derives from it fades out with no extra channel. Additive (not a
        // lerp to FAR) so the fade is gradual instead of collapsing the moment the gate dips.
        const float kGateBias = 30.0f; // m of extra distance at gate = 0
        float d2Out = clamp(jd2 + (1.0f - gate) * kGateBias, -100.0f, ROAD_JUNCTION_FAR);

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

        // Both coverage types packed as jt1 + jt2*8 (each 0..6 → exact in fp16 up to 2048).
        // BOTH must come from this RAW two-nearest tracking, not from bestType: bestType goes
        // through the bridge tie-break (kTieEps + "prefer lower"), so within ~0.5 m of the medial
        // line it flips per texel while the blend weight (derived from d1/d2) does not. That
        // mismatch cancelled the blend in scattered texels = the mosaic at coverage changes.
        float typePack = jt1 + jt2 * 8.0f;
        outputSDF2[texelId] = float4(d2Out, uTiles, vTiles, typePack);
    }
}
