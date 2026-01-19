// =============================================================================
// roadSDF_generateCS.hlsl - FIXED JUNCTIONS VERSION
// Reduced "bulging" at road intersections, better SmoothMin formula
// =============================================================================

#include "globals.hlsli"
#include "ShaderInterop_RoadSDF.h"

PUSHCONSTANT(push, RoadSDFPushConstants);

// Slot-based binding for segment buffer
ByteAddressBuffer segmentBuffer : register(t0);
RWTexture2D<float4> outputSDF : register(u0);

// =============================================================================
// Helper functions
// =============================================================================

// Returns: x = distance to segment, y = t parameter (0-1 along segment)
float2 DistanceToLineSegment2D_WithT(float2 p, float2 a, float2 b)
{
    float2 ab = b - a;
    float2 ap = p - a;
    float abLenSq = dot(ab, ab);

    [branch]
    if (abLenSq < 0.0001f)
        return float2(length(p - a), 0.0f);

    float t = saturate(dot(ap, ab) / abLenSq);
    float2 closest = a + t * ab;
    return float2(length(p - closest), t);
}

// IMPROVED SmoothMin - less "bulging" at junctions
// Uses polynomial smooth min with adjustable sharpness
float SmoothMinPoly(float a, float b, float k)
{
    // Smaller k = sharper transitions, less bulging
    // k should be proportional to road width for best results
    float h = max(k - abs(a - b), 0.0f) / k;
    return min(a, b) - h * h * h * k * (1.0f / 6.0f);  // Cubic falloff instead of quadratic
}

// Alternative: Exponential smooth min - even less bulging
float SmoothMinExp(float a, float b, float k)
{
    float res = exp2(-k * a) + exp2(-k * b);
    return -log2(res) / k;
}

// Power-based smooth min - good for road junctions
float SmoothMinPower(float a, float b, float k)
{
    a = pow(max(0.0001f, a), k);
    b = pow(max(0.0001f, b), k);
    return pow((a * b) / (a + b), 1.0f / k);
}

// Returns: x = distance, y = t parameter, z = closest Y height
float3 DistanceToBezierCurve2D_WithHeight(
    float2 p,
    float2 p0, float2 p1, float2 p2, float2 p3,
    float y0, float y1, float y2, float y3,
    float halfWidth)
{
    const int BEZIER_SAMPLES = 16;
    float minDist = 10000.0f;
    float bestT = 0.0f;
    float2 prevPt = p0;

    for (int i = 1; i <= BEZIER_SAMPLES; ++i)
    {
        float t = float(i) / float(BEZIER_SAMPLES);
        float oneMinusT = 1.0f - t;

        float w0 = oneMinusT * oneMinusT * oneMinusT;
        float w1 = 3.0f * oneMinusT * oneMinusT * t;
        float w2 = 3.0f * oneMinusT * t * t;
        float w3 = t * t * t;

        float2 currentPt = w0 * p0 + w1 * p1 + w2 * p2 + w3 * p3;

        float2 result = DistanceToLineSegment2D_WithT(p, prevPt, currentPt);

        if (result.x < minDist)
        {
            minDist = result.x;
            float segT = float(i - 1) / float(BEZIER_SAMPLES);
            float segTNext = float(i) / float(BEZIER_SAMPLES);
            bestT = lerp(segT, segTNext, result.y);
        }

        prevPt = currentPt;
    }

    // Compute final Y at bestT
    float oneMinusBestT = 1.0f - bestT;
    float w0 = oneMinusBestT * oneMinusBestT * oneMinusBestT;
    float w1 = 3.0f * oneMinusBestT * oneMinusBestT * bestT;
    float w2 = 3.0f * oneMinusBestT * bestT * bestT;
    float w3 = bestT * bestT * bestT;
    float finalY = w0 * y0 + w1 * y1 + w2 * y2 + w3 * y3;

    return float3(minDist - halfWidth, bestT, finalY);
}

// =============================================================================
// Main entry point
// =============================================================================

[numthreads(ROAD_SDF_GROUPSIZE, ROAD_SDF_GROUPSIZE, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    [branch]
    if (DTid.x >= push.resolution || DTid.y >= push.resolution)
        return;

    [branch]
    if (push.segmentCount == 0)
    {
        outputSDF[DTid.xy] = float4(1000.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    // Calculate world position for this pixel
    float2 uv = (float2(DTid.xy) + 0.5f) * push.resolution_rcp;
    float2 worldXZ = push.worldOrigin + uv * push.worldScale;

    float minDist = 10000.0f;
    float closestY = 0.0f;
    float closestType = 0.0f;

    // FIXED: Use much smaller sminK for less bulging
    // sminK should be roughly equal to road half-width for natural junctions
    float sminK = push.sminK;

    // Iterate all segments
    for (uint i = 0; i < push.segmentCount; ++i)
    {
        uint offset = i * 64;
        float4 data0 = asfloat(segmentBuffer.Load4(offset + 0));
        float4 data1 = asfloat(segmentBuffer.Load4(offset + 16));
        float4 data2 = asfloat(segmentBuffer.Load4(offset + 32));
        float4 data3 = asfloat(segmentBuffer.Load4(offset + 48));

        float2 segP0 = data0.xy;
        float2 segP1 = data0.zw;
        float2 ctrl1 = data1.xy;
        float2 ctrl2 = data1.zw;

        float startY = data3.x;
        float endY = data3.y;
        float ctrl1Y = data3.z;
        float ctrl2Y = data3.w;

        float halfWidth = data2.x * 0.5f;
        float curveStrength = data2.y;
        float roadType = data2.z;

        float segDist;
        float segY;
        float segT;

        [branch]
        if (curveStrength < 0.01f)
        {
            float2 result = DistanceToLineSegment2D_WithT(worldXZ, segP0, segP1);
            segDist = result.x - halfWidth;
            segT = result.y;
            segY = lerp(startY, endY, segT);
        }
        else
        {
            float3 result = DistanceToBezierCurve2D_WithHeight(
                worldXZ, segP0, ctrl1, ctrl2, segP1,
                startY, ctrl1Y, ctrl2Y, endY,
                halfWidth);
            segDist = result.x;
            segT = result.y;
            segY = result.z;
        }

        // Blend Y based on distance (closer segment has more influence)
        if (segDist < minDist)
        {
            float weight = exp(-max(0.0f, segDist + halfWidth) * 0.5f);
            float prevWeight = exp(-max(0.0f, minDist + halfWidth) * 0.5f);
            float totalWeight = weight + prevWeight + 0.001f;

            closestY = (closestY * prevWeight + segY * weight) / totalWeight;
            closestType = roadType;
        }

        // FIXED: Use polynomial smooth min with road-width-proportional k
        // This reduces the "bulging" effect at intersections
        float localK = min(sminK, halfWidth * 2.0f);  // k не больше ширины дороги
        minDist = SmoothMinPoly(minDist, segDist, localK);
    }

    minDist = clamp(minDist, -1000.0f, 1000.0f);

    outputSDF[DTid.xy] = float4(minDist, closestY, closestType, 1.0f);
}
