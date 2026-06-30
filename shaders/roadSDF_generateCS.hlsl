// =============================================================================
// roadSDF_generateCS.hlsl
// Compute Stage: SDF generation for road network
//
// Output textures:
//   u0 (outputSDF)  — primary road ARRAY: one slice per height band (structLayer).
//                     Slice 0 = ground; >0 = elevated bands. R=d1, G=packedHeightType1, B=U1, A=V1.
//                     A thread (texel, slice) only accumulates master segments whose band == slice,
//                     so a bridge over a ground road lands in a different slice → no merge.
//   u1 (outputSDF2) — junction field Texture2D (slice-0 thread only): R = surface distance
//                     to the nearest master road of a DIFFERENT roadID (1000 = none). The PS
//                     turns it into a thin asphalt thread along medial axes + a marking-free
//                     junction disk, hiding the per-segment UV seam at crossings.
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

// Junction nodes (degree >= 3 only) for the intersection blend. Matches RoadNodeGPU (32 bytes):
//   positionAndType: xyz = world pos, w = node type
//   connectionData : x = connection count, y = max connected road width, zw = reserved
struct RoadNodeData { float4 positionAndType; float4 connectionData; };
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
                           out float longitudinalExt,
                           out float2 tangentXZ)
{
    float minDist;
    float bestT;
    float signedLateral = 0.0f;
    longitudinalExt = 0.0f;
    tangentXZ = float2(1, 0); // unit road direction at the closest point (for junction blend)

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
        tangentXZ        = segDir;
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
        tangentXZ     = tanDir;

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
            outputSDF2[texelId] = float4(0.0f, 0.0f, 0.0f, 0.0f); // jb = 0 (no junction)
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
    float2 bestTangent  = float2(1, 0); // road direction of the attribute-owning segment (junction blend)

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
            float2 segTangent;
            float4 result = CalculateSegmentSDF(
                worldXZ, startXZ, endXZ, ctrl1XZ, ctrl2XZ,
                startY, endY, ctrl1Y, ctrl2Y,
                halfWidth, curveStrength, segLongExt, segTangent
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
                bestTangent   = segTangent;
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
    // Junction blend field (outputSDF2) — DIRECTIONAL patch baked in the SDF.
    //
    // A 0..1 disk around each real junction node (degree >= 3, from the road graph) marks
    // where the per-segment UV is incoherent (the swirl). Instead of a planar world-space
    // crossfade ("spots"), we also bake a ROAD-ALIGNED coordinate: the nearest road's
    // tangent (bestTangent) defines along/across axes, anchored at the nearest junction
    // node, so the PS can texture the disk with asphalt whose grain runs ALONG the road —
    // a directional patch through the crossing, with no CPU geometry. Anchoring at the node
    // (not absolute worldXZ) keeps the coordinate stable so it never amplifies into a swirl.
    //   R = jb (0..1) ; G = along-road metres ; B = across-road metres
    // Gated by bestMinDist < kMaxJunctionReach so off-road texels skip the node loop.
    // =========================================================================
    if (slice == 0u)
    {
        const float kMaxJunctionReach   = 90.0f; // m: cull texels far from any road
        const float kJunctionRadiusMul  = 2.20f; // disk radius = maxRoadWidth * this
        const float kJunctionFeatherMul = 0.80f; // feathered fade band (× maxRoadWidth)
        // → jb=1 within (1-0.5)*W of the node, fading to 0 at 1.0*W (W = widest road).

        float  jb         = 0.0f;
        float2 nearNodeXZ = worldXZ;  // anchor of the road-aligned coordinate (nearest junction)
        if (bestMinDist < kMaxJunctionReach)
        {
            float bestNodeDist = 1e9f;
            for (uint n = 0u; n < push.nodeCount; ++n)
            {
                RoadNodeData nd = nodeBuffer[n];
                float2 nodeXZ = nd.positionAndType.xz;
                float  maxW   = max(nd.connectionData.y, 1.0f);   // widest connected road
                float  R      = maxW * kJunctionRadiusMul;
                float  feath  = max(maxW * kJunctionFeatherMul, 0.5f);
                float  dNode  = distance(worldXZ, nodeXZ);
                jb = max(jb, 1.0f - smoothstep(R - feath, R, dNode));
                if (dNode < bestNodeDist) { bestNodeDist = dNode; nearNodeXZ = nodeXZ; }
            }
        }

        // Road-aligned local coordinate at the nearest junction (along = bestTangent).
        float2 dir   = bestTangent;
        float2 perp  = float2(-dir.y, dir.x);
        float2 rel   = worldXZ - nearNodeXZ;
        float  along = dot(rel, dir);
        float  acrs  = dot(rel, perp);
        outputSDF2[texelId] = float4(jb, along, acrs, 0.0f);
    }
}
