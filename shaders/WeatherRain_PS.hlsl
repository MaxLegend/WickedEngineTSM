#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();

    // Обязательный фидбек для стриминга текстур
    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    // === GPU Motion Blur для дождя ===
    float2 uv = uvsets.xy;

    // Смещаем центр к 0.5, масштабируем Y для эффекта вытягивания
    // (uv - 0.5) * scale + 0.5
    float2 stretchedUV = (uv - 0.5) * float2(1.0, 0.1) + 0.5;

    float4 color = float4(1, 1, 1, 1);

    [branch]
    if (material.textures[BASECOLORMAP].IsValid())
    {
        // ИСПРАВЛЕНИЕ:
        // Метод Sample в ShaderInterop_Renderer.h требует float4 (xy = uv0, zw = uv1).
        // Мы подменяем xy на наши растянутые координаты, а zw оставляем оригинальными.
        float4 distortedUVs = float4(stretchedUV, uvsets.zw);

        color = material.textures[BASECOLORMAP].Sample(sampler_objectshader, distortedUVs);
    }
    else
    {
        // Процедурная капля (резервный вариант)
        float drop = 1.0 - length((uv - 0.5) * float2(2.0, 0.5));
        color.a *= saturate(drop);
    }

    // Применяем vertex color
    color *= input.color;

    // Смягчение краев
    color.a *= smoothstep(0.0, 0.2, color.a);

    if (color.a < 0.05) discard;

    return saturateMediump(color);
}
