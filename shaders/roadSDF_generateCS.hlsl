// =============================================================================
// roadSDF_generateCS.hlsl - SIMPLIFIED VERSION
// Pure SDF calculation from curved segments
// Junction processing DISABLED (preserved for future use)
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_RoadSDF.h"

PUSHCONSTANT(push, RoadSDFPushConstants);

// Slot-based binding
ByteAddressBuffer segmentBuffer : register(t0);
RWTexture2D<float4> outputSDF : register(u0);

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

// Cubic bezier evaluation
float2 EvaluateBezier2D(float2 p0, float2 p1, float2 p2, float2 p3, float t)
{
    float oneMinusT = 1.0f - t;
    float w0 = oneMinusT * oneMinusT * oneMinusT;
    float w1 = 3.0f * oneMinusT * oneMinusT * t;
    float w2 = 3.0f * oneMinusT * t * t;
    float w3 = t * t * t;
    return w0 * p0 + w1 * p1 + w2 * p2 + w3 * p3;
}

float EvaluateBezierY(float y0, float y1, float y2, float y3, float t)
{
    float oneMinusT = 1.0f - t;
    float w0 = oneMinusT * oneMinusT * oneMinusT;
    float w1 = 3.0f * oneMinusT * oneMinusT * t;
    float w2 = 3.0f * oneMinusT * t * t;
    float w3 = t * t * t;
    return w0 * y0 + w1 * y1 + w2 * y2 + w3 * y3;
}

// Improved cubic smooth min - less bulging
float SmoothMinCubic(float a, float b, float k)
{
    float h = max(k - abs(a - b), 0.0f) / k;
    return min(a, b) - h * h * h * k * (1.0f / 6.0f);
}

// =============================================================================
// Segment SDF calculation
// =============================================================================

float3 CalculateSegmentSDF(float2 worldXZ, float2 startXZ, float2 endXZ,
                           float2 ctrl1XZ, float2 ctrl2XZ,
                           float startY, float endY, float ctrl1Y, float ctrl2Y,
                           float halfWidth, float curveStrength)
{
    float minDist;
    float bestT;

    if (curveStrength < 0.01f)
    {
        // Straight segment
        float2 result = DistanceToLineSegment2D(worldXZ, startXZ, endXZ);
        minDist = result.x - halfWidth;
        bestT = result.y;
    }
    else
    {
        // Curved segment - sample bezier with more points for accuracy
        const int SAMPLES = 32;
        float bestDist = 10000.0f;
        bestT = 0.0f;

        float2 prevPt = startXZ;

        [unroll]
        for (int i = 1; i <= SAMPLES; ++i)
        {
            float t = float(i) / float(SAMPLES);
            float2 currentPt = EvaluateBezier2D(startXZ, ctrl1XZ, ctrl2XZ, endXZ, t);

            float2 result = DistanceToLineSegment2D(worldXZ, prevPt, currentPt);

            if (result.x < bestDist)
            {
                bestDist = result.x;
                float segT = float(i - 1) / float(SAMPLES);
                float segTNext = t;
                bestT = lerp(segT, segTNext, result.y);
            }

            prevPt = currentPt;
        }

        minDist = bestDist - halfWidth;
    }

    // Calculate height at bestT
    float height;
    if (curveStrength < 0.01f)
    {
        height = lerp(startY, endY, bestT);
    }
    else
    {
        height = EvaluateBezierY(startY, ctrl1Y, ctrl2Y, endY, bestT);
    }

    return float3(minDist, bestT, height);
}

// =============================================================================
// Main entry point
// =============================================================================

[numthreads(ROAD_SDF_GROUPSIZE, ROAD_SDF_GROUPSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    if (DTid.x >= push.resolution || DTid.y >= push.resolution)
        return;

    if (push.segmentCount == 0)
    {
        outputSDF[DTid.xy] = float4(1000.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    float pixelSize = push.worldScale.x / push.resolution;
    float2 safeWorldOrigin = push.worldOrigin - float2(pixelSize * 0.5f, pixelSize * 0.5f);
    float2 safeWorldScale = push.worldScale + float2(pixelSize, pixelSize);

    float2 uv = (float2(DTid.xy) + 0.5f) * push.resolution_rcp;
    float2 worldXZ = safeWorldOrigin + uv * safeWorldScale;

    float minDist = 10000.0f;
    float closestY = 0.0f;
    float closestType = 0.0f;

    float sminK = push.sminK;

    // Iterate all segments
    for (uint i = 0; i < push.segmentCount; ++i)
    {
        // Load segment data (64 bytes = 4 * float4)
        uint offset = i * 64;
        float4 data0 = asfloat(segmentBuffer.Load4(offset + 0));
        float4 data1 = asfloat(segmentBuffer.Load4(offset + 16));
        float4 data2 = asfloat(segmentBuffer.Load4(offset + 32));
        float4 data3 = asfloat(segmentBuffer.Load4(offset + 48));

        float2 startXZ = data0.xy;
        float2 endXZ = data0.zw;
        float2 ctrl1XZ = data1.xy;
        float2 ctrl2XZ = data1.zw;

        float halfWidth = data2.x * 0.5f;
        float curveStrength = data2.y;
        float roadType = data2.z;

        float startY = data3.x;
        float endY = data3.y;
        float ctrl1Y = data3.z;
        float ctrl2Y = data3.w;

        // Calculate SDF for this segment
        float3 result = CalculateSegmentSDF(
            worldXZ, startXZ, endXZ, ctrl1XZ, ctrl2XZ,
            startY, endY, ctrl1Y, ctrl2Y,
            halfWidth, curveStrength
        );

        float segDist = result.x;
        float segY = result.z;

        // Blend Y using distance weighting
        if (segDist < minDist)
        {
            float weight = exp(-max(0.0f, segDist + halfWidth) * 0.5f);
            float prevWeight = exp(-max(0.0f, minDist) * 0.5f);
            float totalWeight = weight + prevWeight + 0.001f;

            closestY = (closestY * prevWeight + segY * weight) / totalWeight;
            closestType = roadType;
        }

        // Apply smooth min with adaptive k
        float localK = min(sminK, halfWidth * 1.5f);
        minDist = SmoothMinCubic(minDist, segDist, localK);
    }

    // =============================================================================
    // JUNCTION PROCESSING - DISABLED FOR NOW
    // Preserved for future use with explicit intersection handling
    // =============================================================================

    /*
    // Second pass: apply node-specific modifications
    if (push.nodeCount > 0)
    {
        for (uint n = 0; n < push.nodeCount; ++n)
        {
            // ... junction processing code ...
            // T-junctions, crossroads, etc.
        }
    }
    */

    minDist = clamp(minDist, -1000.0f, 1000.0f);

    outputSDF[DTid.xy] = float4(minDist, closestY, closestType, 1.0f);
}
