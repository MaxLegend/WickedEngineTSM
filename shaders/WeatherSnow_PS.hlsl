#define OBJECTSHADER_LAYOUT_COMMON
#include "objectHF.hlsli"

[earlydepthstencil]
float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();

    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    // === Процедурное смягчение снега ===
    float2 uv = uvsets.xy;
    float dist = length(uv - 0.5);

    // Мягкий круг (Soft Circle)
    // smoothstep(radius, hardness, dist)
    // 0.5 - радиус, 0.0 - край (очень мягкий спад)
    float softCircle = 1.0 - smoothstep(0.0, 0.5, dist);

    // Добавляем "шум" внутри для текстуры снежинки, если есть текстура
    float4 texColor = float4(1, 1, 1, 1);
    [branch]
    if (material.textures[BASECOLORMAP].IsValid())
    {
        texColor = material.textures[BASECOLORMAP].Sample(sampler_objectshader, uvsets);
    }

    float4 color = input.color;

    // Комбинируем текстуру и процедурную мягкость
    // Это убирает жесткие края полигонов (quads)
    color.a *= softCircle * texColor.a;

    // Делаем центр более ярким (ядро снежинки)
    color.rgb += float3(0.1, 0.1, 0.1) * softCircle;

    if (color.a < 0.01) discard;

    return saturateMediump(color);
}
