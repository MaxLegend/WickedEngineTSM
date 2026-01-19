// =============================================================================
// roadSDF_renderPS.hlsl - SHARP EDGES VERSION
// Renders roads with crisp rectangular edges, no soft falloff
// =============================================================================

#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"
#include "ShaderInterop_RoadSDF.h"

// =============================================================================
// Helper functions
// =============================================================================

// Hash function for procedural noise
float Hash(float2 p)
{
    float3 p3 = frac(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return frac((p3.x + p3.y) * p3.z);
}

// Simple noise for road texture variation
float Noise(float2 uv)
{
    float2 i = floor(uv);
    float2 f = frac(uv);
    
    float a = Hash(i);
    float b = Hash(i + float2(1.0f, 0.0f));
    float c = Hash(i + float2(0.0f, 1.0f));
    float d = Hash(i + float2(1.0f, 1.0f));
    
    float2 u = f * f * (3.0f - 2.0f * f);
    return lerp(a, b, u.x) + (c - a) * u.y * (1.0f - u.x) + (d - b) * u.x * u.y;
}

// =============================================================================
// Main pixel shader
// =============================================================================

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    // Required: mipmap feedback for texture streaming
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();
    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    // Sample SDF texture
    float2 sdfUV = uvsets.xy;
    float4 sdfSample = float4(1000.0f, 0.0f, 0.0f, 0.0f);

    [branch]
    if (material.textures[BASECOLORMAP].IsValid())
    {
        sdfSample = material.textures[BASECOLORMAP].SampleLevel(sampler_objectshader, float4(sdfUV, 0, 0), 0);
    }

    float sdf = sdfSample.r;           // Distance to road edge
    float roadHeight = sdfSample.g;     // Road Y height (for future use)
    float roadType = sdfSample.b;       // Road type

    // =============================================================================
    // SHARP EDGE RENDERING
    // =============================================================================
    
    // CRITICAL: Use very small edge for sharp cutoff
    // fwidth gives screen-space derivative for anti-aliasing (typically 1-2 pixels)
    float edgeAA = fwidth(sdf) * 1.5f;  // Anti-aliasing width in world units
    
    // Sharp cutoff at SDF = 0 (road boundary)
    // smoothstep over tiny range gives crisp edge with minimal AA
    float roadMask = 1.0f - smoothstep(-edgeAA, edgeAA, sdf);
    
    // Hard discard outside road (with tiny margin for AA)
    [branch]
    if (sdf > edgeAA * 2.0f)
        discard;

    // =============================================================================
    // ROAD SURFACE COLORING
    // =============================================================================
    
    float3 worldPos = input.GetPos3D();
    
    // Base road color based on type
    float4 roadColor;
    
    uint roadTypeInt = (uint)round(roadType);
    
    switch (roadTypeInt)
    {
        case ROAD_TYPE_ASPHALT:
            roadColor = float4(0.15f, 0.15f, 0.17f, 1.0f);  // Dark gray asphalt
            break;
        case ROAD_TYPE_DIRT:
            roadColor = float4(0.45f, 0.35f, 0.22f, 1.0f);  // Brown dirt
            break;
        case ROAD_TYPE_COBBLESTONE:
            roadColor = float4(0.4f, 0.38f, 0.35f, 1.0f);   // Gray stone
            break;
        case ROAD_TYPE_RAILWAY:
            roadColor = float4(0.3f, 0.25f, 0.2f, 1.0f);    // Dark brown
            break;
        case ROAD_TYPE_FOOTPATH:
            roadColor = float4(0.6f, 0.55f, 0.45f, 1.0f);   // Light beige
            break;
        default:
            roadColor = float4(0.15f, 0.15f, 0.17f, 1.0f);  // Default asphalt
            break;
    }

    // =============================================================================
    // ASPHALT TEXTURE DETAIL
    // =============================================================================
    
    [branch]
    if (roadTypeInt == ROAD_TYPE_ASPHALT)
    {
        // Multi-octave noise for realistic asphalt look
        float2 texCoord = worldPos.xz * 0.5f;  // Texture scale
        
        float largeNoise = Noise(texCoord * 0.3f);       // Large patches
        float mediumNoise = Noise(texCoord * 1.2f);      // Medium detail
        float fineNoise = Noise(texCoord * 4.0f);        // Fine gravel texture
        
        float combinedNoise = largeNoise * 0.3f + mediumNoise * 0.4f + fineNoise * 0.3f;
        
        // Subtle color variation
        roadColor.rgb *= 0.85f + combinedNoise * 0.3f;
        
        // Occasional darker patches (oil stains, wear)
        float darkPatches = Noise(texCoord * 0.15f);
        roadColor.rgb *= lerp(1.0f, 0.8f, step(0.75f, darkPatches));
    }

    // =============================================================================
    // ROAD EDGE DETAIL (curb/border)
    // =============================================================================
    
    // Add subtle edge darkening (road meets terrain)
    float edgeDistance = abs(sdf);  // Distance from edge
    float edgeDarken = smoothstep(0.0f, 0.3f, edgeDistance);  // Darken at very edge
    roadColor.rgb *= 0.7f + edgeDarken * 0.3f;

    // =============================================================================
    // CENTER LINE MARKING
    // =============================================================================
    
    // Center line only for asphalt roads with marking flag
    [branch]
    if (roadTypeInt == ROAD_TYPE_ASPHALT && sdf < -0.3f)  // Well inside road
    {
        // Calculate distance from road center (sdf = 0 at edge, negative inside)
        // Road center is roughly at maximum negative SDF
        float distFromCenter = abs(sdf + 2.5f);  // Assuming ~5m wide road, center at -2.5
        
        // Dashed center line
        float dashPattern = step(0.5f, frac(worldPos.x * 0.2f + worldPos.z * 0.2f));
        float centerLine = step(distFromCenter, 0.08f) * dashPattern;  // 8cm wide line
        
        roadColor.rgb = lerp(roadColor.rgb, float3(1.0f, 1.0f, 0.9f), centerLine * 0.9f);
    }

    // =============================================================================
    // EDGE MARKINGS (side lines)
    // =============================================================================
    
    [branch]
    if (roadTypeInt == ROAD_TYPE_ASPHALT)
    {
        // Side line at road edge
        float sideLineWidth = 0.12f;  // 12cm wide
        float sideLineOffset = 0.2f;  // 20cm from edge
        
        float sideLineDist = abs(sdf + sideLineOffset);
        float sideLine = step(sideLineDist, sideLineWidth * 0.5f);
        
        roadColor.rgb = lerp(roadColor.rgb, float3(1.0f, 1.0f, 1.0f), sideLine * 0.8f);
    }

    // =============================================================================
    // FINAL OUTPUT
    // =============================================================================
    
    // Apply sharp edge mask
    roadColor.a = roadMask;
    
    // Ensure minimum alpha for proper blending
    [branch]
    if (roadColor.a < 0.01f)
        discard;

    return saturateMediump(roadColor);
}
