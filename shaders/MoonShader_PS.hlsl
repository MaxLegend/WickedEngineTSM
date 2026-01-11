// MoonShader_PS.hlsl

#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();

    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    // Базовый цвет из текстуры
    float4 color = float4(1, 1, 1, 1);
    [branch]
    if (material.textures[BASECOLORMAP].IsValid())
    {
        color = material.textures[BASECOLORMAP].Sample(sampler_objectshader, uvsets);
    }

    // Vertex color
    color *= input.color;

    // Расстояние от центра UV
    float2 centeredUV = uvsets.xy - 0.5;
    float distFromCenter = length(centeredUV) * 2.0;

    // Emissive
    float3 emissiveColor = material.GetEmissive();
    [branch]
    if (material.textures[EMISSIVEMAP].IsValid())
    {
        float4 emissiveMap = material.textures[EMISSIVEMAP].Sample(sampler_objectshader, uvsets);
        emissiveColor *= emissiveMap.rgb * emissiveMap.a;
    }

    // Glow (свечение от центра)
    float glow = exp(-distFromCenter * 2.5) * 0.4;
    emissiveColor += glow * float3(0.9, 0.95, 1.0);

    // Halo (внешний ореол)
    float halo = exp(-distFromCenter * 1.2) * 0.15;
    halo *= smoothstep(0.9, 0.4, distFromCenter);
    emissiveColor += halo * float3(0.8, 0.85, 0.95);

    color.rgb += emissiveColor;

    // Мягкие края
    float edge = smoothstep(1.0, 0.85, distFromCenter);
    color.a *= edge;
    color.a *= smoothstep(1.0, 0.7, distFromCenter);

    return saturateMediump(color);
}
