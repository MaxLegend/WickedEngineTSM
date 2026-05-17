// =============================================================================
// roadSDF_generateCS.hlsl
// Compute Stage: SDF generation for road network
//
// Output textures:
//   u0 (outputSDF)  — primary road:   R=d1,  G=packedHeightType1, B=U1, A=V1
//   u1 (outputSDF2) — secondary road: R=d2,  G=packedHeightType2, B=U2, A=V2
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

ByteAddressBuffer segmentBuffer : register(t0);
RWTexture2D<float4> outputSDF   : register(u0);
RWTexture2D<float4> outputSDF2  : register(u1);  // secondary road (different roadID)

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

float4 CalculateSegmentSDF(float2 worldXZ,
                           float2 startXZ, float2 endXZ,
                           float2 ctrl1XZ, float2 ctrl2XZ,
                           float startY,   float endY,
                           float ctrl1Y,   float ctrl2Y,
                           float halfWidth, float curveStrength)
{
    float minDist;
    float bestT;
    float signedLateral = 0.0f;

    if (curveStrength < 0.01f)
    {
        float2 result    = DistanceToLineSegment2D(worldXZ, startXZ, endXZ);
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
        perpDir          = (tanLen > 0.001f) ? perpDir / tanLen : float2(0, 1);
        signedLateral    = dot(worldXZ - closestPt, perpDir);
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
    if (DTid.x >= push.resolution || DTid.y >= push.resolution)
        return;

    if (push.segmentCount == 0)
    {
        outputSDF[DTid.xy]  = float4(1000.0f, 0.0f, 0.0f, 10.5f);
        outputSDF2[DTid.xy] = float4(1000.0f, 0.0f, 0.0f, 10.5f);
        return;
    }

    // Map thread to world-space XZ (half-pixel offset prevents boundary sampling artifacts)
    float  pixelSize  = push.worldScale.x / push.resolution;
    float2 safeOrigin = push.worldOrigin - float2(pixelSize * 0.5f, pixelSize * 0.5f);
    float2 safeScale  = push.worldScale  + float2(pixelSize, pixelSize);

    float2 uv      = (float2(DTid.xy) + 0.5f) * push.resolution_rcp;
    float2 worldXZ = safeOrigin + uv * safeScale;

    // --- Primary road: absolute closest segment ---
    float bestDist       = 10000.0f;
    float bestHeight     = 0.0f;
    float bestU_raw      = 0.0f;   // raw arc length (normalised at output)
    float bestSignedLat  = 0.0f;   // raw signed lateral (combined with laneOffset at output)
    uint  bestLaneIdx    = 0u;
    uint  bestLaneCount  = 1u;
    float bestLaneWidth  = 3.0f;
    float bestType       = 0.0f;
    float bestRoadID1    = -1.0f;

    // --- Secondary road: closest segment with a DIFFERENT roadID ---
    float bestDist2      = 10000.0f;
    float bestHeight2    = 0.0f;
    float bestU_raw2     = 0.0f;
    float bestSignedLat2 = 0.0f;
    uint  bestLaneIdx2   = 0u;
    uint  bestLaneCount2 = 1u;
    float bestLaneWidth2 = 3.0f;
    float bestType2      = 0.0f;

    for (uint i = 0; i < push.segmentCount; ++i)
    {
        uint   offset = i * 80;
        float4 data0  = asfloat(segmentBuffer.Load4(offset +  0));
        float4 data1  = asfloat(segmentBuffer.Load4(offset + 16));
        float4 data2  = asfloat(segmentBuffer.Load4(offset + 32));
        float4 data3  = asfloat(segmentBuffer.Load4(offset + 48));
        float4 data4  = asfloat(segmentBuffer.Load4(offset + 64));

        float2 startXZ = data0.xy;
        float2 endXZ   = data0.zw;
        float2 ctrl1XZ = data1.xy;
        float2 ctrl2XZ = data1.zw;

        float halfWidth     = data2.x * 0.5f;
        float curveStrength = data2.y;
        float roadType      = data2.z;

        float startY = data3.x;
        float endY   = data3.y;
        float ctrl1Y = data3.z;
        float ctrl2Y = data3.w;

        float roadID         = data4.x;
        float segAccumLength = data4.y;
        float segLength      = max(data4.z, 0.001f);
        uint  packedLane     = (uint)data4.w;
        uint  laneIdx        = packedLane / 16u;
        uint  lnCount        = max(packedLane % 16u, 1u);
        float laneWidth      = data2.x;  // full lane width (halfWidth * 2)

        float4 result = CalculateSegmentSDF(
            worldXZ, startXZ, endXZ, ctrl1XZ, ctrl2XZ,
            startY, endY, ctrl1Y, ctrl2Y,
            halfWidth, curveStrength
        );

        float segDist   = result.x;
        float segT      = result.y;
        float segY      = result.z;
        float signedLat = result.w;

        // Arc-length within segment
        float arcLengthWithinSeg;
        if (curveStrength >= 0.01f)
        {
            const int ARC_SAMPLES = 16;
            float arcLen  = 0.0f;
            float2 prevPt = startXZ;
            for (int ai = 1; ai <= ARC_SAMPLES; ++ai)
            {
                float  ti     = (float(ai) / float(ARC_SAMPLES)) * segT;
                float2 currPt = EvaluateBezier2D(startXZ, ctrl1XZ, ctrl2XZ, endXZ, ti);
                arcLen       += length(currPt - prevPt);
                prevPt        = currPt;
            }
            arcLengthWithinSeg = arcLen;
        }
        else
        {
            arcLengthWithinSeg = segLength * segT;
        }
        float rawArcLength = segAccumLength + arcLengthWithinSeg;

        // --- Two-road tracking (raw values; global V/U computed at output) ---
        if (segDist < bestDist)
        {
            if (bestRoadID1 >= 0.0f && roadID != bestRoadID1 && bestDist < bestDist2)
            {
                bestDist2      = bestDist;
                bestHeight2    = bestHeight;
                bestU_raw2     = bestU_raw;
                bestSignedLat2 = bestSignedLat;
                bestLaneIdx2   = bestLaneIdx;
                bestLaneCount2 = bestLaneCount;
                bestLaneWidth2 = bestLaneWidth;
                bestType2      = bestType;
            }
            bestDist      = segDist;
            bestHeight    = segY;
            bestU_raw     = rawArcLength;
            bestSignedLat = signedLat;
            bestLaneIdx   = laneIdx;
            bestLaneCount = lnCount;
            bestLaneWidth = laneWidth;
            bestType      = roadType;
            bestRoadID1   = roadID;
        }
        else if (roadID != bestRoadID1 && segDist < bestDist2)
        {
            bestDist2      = segDist;
            bestHeight2    = segY;
            bestU_raw2     = rawArcLength;
            bestSignedLat2 = signedLat;
            bestLaneIdx2   = laneIdx;
            bestLaneCount2 = lnCount;
            bestLaneWidth2 = laneWidth;
            bestType2      = roadType;
        }
    }

    bestDist  = clamp(bestDist,  -1000.0f, 1000.0f);
    bestDist2 = clamp(bestDist2, -1000.0f, 1000.0f);

    // Compute global V across all lanes of the road, and U normalised by total road width.
    // laneOffset = centre of this lane relative to road centre (in road-perpendicular direction).
    // CS perpendicular convention: positive signedLat = LEFT, so globalV = (laneOffset - signedLat)/totalWidth + 0.5
    float totalWidth1  = (float)bestLaneCount * bestLaneWidth;
    float laneOffset1  = ((float)bestLaneIdx - ((float)(bestLaneCount - 1u)) * 0.5f) * bestLaneWidth;
    float finalV1      = (laneOffset1 - bestSignedLat) / max(totalWidth1, 0.001f) + 0.5f;
    float finalU1      = bestU_raw / max(totalWidth1, 0.001f);

    float totalWidth2  = (float)bestLaneCount2 * bestLaneWidth2;
    float laneOffset2  = ((float)bestLaneIdx2 - ((float)(bestLaneCount2 - 1u)) * 0.5f) * bestLaneWidth2;
    float finalV2      = (laneOffset2 - bestSignedLat2) / max(totalWidth2, 0.001f) + 0.5f;
    float finalU2      = bestU_raw2 / max(totalWidth2, 0.001f);

    // Primary:   R=dist, G=packedHeightType, B=U, A=V+laneCount*10
    outputSDF[DTid.xy] = float4(
        bestDist,
        PackHeightType(bestHeight, bestType),
        finalU1,
        finalV1 + (float)bestLaneCount * 10.0f
    );

    // Secondary: R=dist, G=packedHeightType, B=U, A=V+laneCount*10
    outputSDF2[DTid.xy] = float4(
        bestDist2,
        PackHeightType(bestHeight2, bestType2),
        finalU2,
        finalV2 + (float)bestLaneCount2 * 10.0f
    );
}
