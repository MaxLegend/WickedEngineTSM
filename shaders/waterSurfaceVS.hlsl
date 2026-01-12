// ============================================================================
// WATER SURFACE VERTEX SHADER
// Generates water surface geometry and samples water height from GPU buffer
// ============================================================================

#include "globals.hlsli"
#include "waterSurfaceHF.hlsli"

// Water height texture (contains simulation results)
Texture2D<float> texture_waterHeight : register(t0);

// Main vertex shader entry point
// Uses vertex ID to generate grid positions procedurally
WaterPSInput main(uint vertexID : SV_VertexID)
{
    WaterPSInput output;
    
    // Calculate grid coordinates from vertex ID
    uint gridX = vertexID % water.gridWidth;
    uint gridZ = vertexID / water.gridWidth;
    
    // Calculate UV coordinates [0, 1]
    float2 uv = float2(
        (float)gridX / (float)(water.gridWidth - 1),
        (float)gridZ / (float)(water.gridHeight - 1)
    );
    
    // Calculate world position on the XZ plane
    float3 worldPos;
    worldPos.x = water.gridOrigin.x + gridX * water.cellSize;
    worldPos.z = water.gridOrigin.z + gridZ * water.cellSize;
    worldPos.y = water.gridOrigin.y; // Base height (will be modified)
    
    // Sample water height from simulation texture
    float waterHeight = 0.0;
    
    [branch]
    if (water.waterHeightTextureIndex >= 0)
    {
        // Sample using bindless texture
        waterHeight = bindless_textures_float[descriptor_index(water.waterHeightTextureIndex)]
            .SampleLevel(sampler_linear_clamp, uv, 0);
    }
    else
    {
        // Fallback: sample from bound texture
        waterHeight = texture_waterHeight.SampleLevel(sampler_linear_clamp, uv, 0);
    }
    
    // Only render if there's water at this position
    // If no water, collapse vertex (will create degenerate triangles)
    float minWaterThreshold = 0.01;
    bool hasWater = waterHeight > minWaterThreshold;
    
    // Add animated wave displacement
    float3 waveDisplacement = float3(0, 0, 0);
    
    [branch]
    if (hasWater && water.waveAmplitude > 0.001)
    {
        waveDisplacement = calculateWaveDisplacement(
            worldPos.xz, 
            water.time * water.waveSpeed, 
            water.waveAmplitude,
            water.waveFrequency
        );
        
        // Scale wave amplitude based on water depth (less waves in shallow water)
        float depthFactor = saturate(waterHeight / 2.0);
        waveDisplacement *= depthFactor;
    }
    
    // Apply water height and wave displacement
    worldPos.y += waterHeight + waveDisplacement.y;
    worldPos.x += waveDisplacement.x * 0.1; // Subtle horizontal displacement
    worldPos.z += waveDisplacement.z * 0.1;
    
    // Calculate surface normal
    float3 normal = float3(0, 1, 0); // Default up
    
    [branch]
    if (hasWater && water.waveAmplitude > 0.001)
    {
        normal = calculateWaveNormal(
            worldPos.xz,
            water.time * water.waveSpeed,
            water.waveAmplitude,
            water.waveFrequency
        );
    }
    
    // Edge fading - vertices at grid edges should blend out
    float edgeFadeX = smoothstep(0.0, 0.05, uv.x) * smoothstep(1.0, 0.95, uv.x);
    float edgeFadeZ = smoothstep(0.0, 0.05, uv.y) * smoothstep(1.0, 0.95, uv.y);
    float edgeFade = edgeFadeX * edgeFadeZ;
    
    // If no water or at extreme edge, collapse vertex
    [branch]
    if (!hasWater || edgeFade < 0.01)
    {
        // Move vertex far away to create degenerate triangle
        worldPos = float3(0, -10000, 0);
    }
    
    // Transform to clip space
    output.pos = mul(GetCamera().view_projection, float4(worldPos, 1.0));
    
    // Pass data to pixel shader
    output.worldPos = worldPos;
    output.uv = uv;
    output.flowUV = uv * 4.0; // Tiled UV for flow effects
    output.waterDepth = waterHeight;
    output.normal = normal;
    
    return output;
}
