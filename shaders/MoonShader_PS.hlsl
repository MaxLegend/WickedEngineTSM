#define OBJECTSHADER_LAYOUT_COMMON
#define OBJECTSHADER
#define TRANSPARENT
#include "objectHF.hlsli"

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();

    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    // moon texture
    float4 color = float4(1, 1, 1, 1);
    [branch]
    if (material.textures[BASECOLORMAP].IsValid())
    {
        color = material.textures[BASECOLORMAP].Sample(sampler_objectshader, uvsets);
    }

    // vertex color
    color *= input.color;

    // calc distance
    float2 centeredUV = uvsets.xy - 0.5;
    float distFromCenter = length(centeredUV) * 2.0;

    // emissive glow
    float3 emissiveColor = material.GetEmissive();
    [branch]
    if (material.textures[EMISSIVEMAP].IsValid())
    {
        float4 emissiveMap = material.textures[EMISSIVEMAP].Sample(sampler_objectshader, uvsets);
        emissiveColor *= emissiveMap.rgb * emissiveMap.a;
    }

    // inner glow - уменьшен радиус, увеличена интенсивность
    float glow = exp(-distFromCenter * 3.5) * 0.6; // Более резкое падение, но выше интенсивность
    emissiveColor += glow * float3(1.0, 1.05, 1.1); // Более яркое и насыщенное свечение

    // external halo - уменьшен радиус, увеличена яркость
    float halo = exp(-distFromCenter * 2.0) * 0.25; // Более резкое падение, но выше интенсивность
    halo *= smoothstep(0.8, 0.3, distFromCenter); // Суженная область действия
    emissiveColor += halo * float3(0.9, 0.95, 1.0); // Более яркий голубоватый ореол

    // Добавляем свечение к основному цвету, но не заменяем его полностью
    color.rgb = lerp(color.rgb, color.rgb + emissiveColor, saturate(distFromCenter * 0.5));

    // Сохраняем альфа-канал для прозрачности краев
    float edge = smoothstep(1.0, 0.85, distFromCenter);
    color.a *= edge;
    color.a *= smoothstep(1.0, 0.8, distFromCenter);

    return saturateMediump(color);
}
