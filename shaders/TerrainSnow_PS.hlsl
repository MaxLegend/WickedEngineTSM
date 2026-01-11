#define OBJECTSHADER_LAYOUT_COMMON
#define OBJECTSHADER
#include "objectHF.hlsli"

// Передаём snow_factor через push constant (или CB)
// В Wicked Engine это делается через ShaderInterop_Renderer.h
cbuffer TerrainSnowConstants : register(b0)
{
    float snow_factor;
}

// Вспомогательная функция: применение снега к весам
void ApplySnowToSurfaceWeights(
    inout float weight_base,
    inout float weight_slope,
    inout float weight_low,
    inout float weight_high,
    float snow_biome_weight
)
{
    if (snow_factor <= 0.001f || snow_biome_weight <= 0.01f)
        return;

    float snow = snow_factor * snow_biome_weight;
    weight_high = saturate(weight_high + snow);
    weight_base = saturate(weight_base * (1.0f - snow * 0.2f));
    weight_low = saturate(weight_low * (1.0f - snow * 0.3f));
    weight_slope = saturate(weight_slope * (1.0f - snow * 0.1f));

    float new_total = weight_base + weight_slope + weight_low + weight_high + 0.0001f;
    weight_base /= new_total;
    weight_slope /= new_total;
    weight_low /= new_total;
    weight_high /= new_total;
}

float4 main(PixelInput input) : SV_TARGET
{
    ShaderMaterial material = GetMaterial();
    float4 uvsets = input.GetUVSets();
    write_mipmap_feedback(push.materialIndex, ddx_coarse(uvsets), ddy_coarse(uvsets));

    // === 1. Получаем UV для террейна ===
    float2 uv = uvsets.xy;

    // === 2. Сэмплируем blendmap (предполагаем, что она привязана как material.textures[USERDATA0] или через глобальный доступ) ===
    // В Wicked Engine blendmap террейна обычно доступна через глобальный bindless массив или как material.userData
    // Для простоты предположим, что она передана как material.textures[USERDATA0]
    Texture2DArray blendmap = bindless_textures2DArray[descriptor_index(material.textures[wi::scene::MaterialComponent::USERDATA0].texture_descriptor)];

    // Читаем веса поверхности (слои 0-3)
    float weight_base   = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 0), 0).r;
    float weight_slope  = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 1), 0).r;
    float weight_low    = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 2), 0).r;
    float weight_high   = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 3), 0).r;

    // Нормализуем
    float surface_total = weight_base + weight_slope + weight_low + weight_high + 0.0001f;
    weight_base   /= surface_total;
    weight_slope  /= surface_total;
    weight_low    /= surface_total;
    weight_high   /= surface_total;

    // Читаем биомы (слои 4-7)
    float weight_equatorial = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 4), 0).r;
    float weight_tropical   = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 5), 0).r;
    float weight_temperate  = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 6), 0).r;
    float weight_polar      = blendmap.SampleLevel(sampler_linear_clamp, float3(uv, 7), 0).r;

    float biome_total = weight_equatorial + weight_tropical + weight_temperate + weight_polar + 0.0001f;
    weight_equatorial /= biome_total;
    weight_tropical   /= biome_total;
    weight_temperate  /= biome_total;
    weight_polar      /= biome_total;

    // Снежные биомы
    float snow_biome_weight = weight_temperate + weight_polar;

    // Применяем снег к весам поверхности
    ApplySnowToSurfaceWeights(weight_base, weight_slope, weight_low, weight_high, snow_biome_weight);

    // === 3. Смешиваем материалы ===
    float3 final_baseColor = 0;
    float3 final_normal = 0;
    float final_roughness = 0, final_metalness = 0, final_reflectance = 0;

    // Массивы весов
    float surface_weights[4] = { weight_base, weight_slope, weight_low, weight_high };
    float biome_weights[4]   = { weight_equatorial, weight_tropical, weight_temperate, weight_polar };

    // Предположим, что lookup-таблица материалов передана как буфер (например, через material.userData1)
    // Но проще: используем уже сформированные virtual texture (baseColorMap и т.д.)
    // Однако в pixel shader у нас нет доступа к virtual texture как в compute shader.
    // Поэтому альтернатива: использовать **уже сэмплированные текстуры из virtual texture**, но они уже записаны.

    // ⚠️ ВАЖНО: если ты используешь virtual texturing, то baseColorMap уже содержит смешанный цвет.
    // Значит, **нельзя просто пересмешивать материалы в пиксельном шейдере**, если virtual texture уже сгенерирована.

    // Поэтому: **вместо пересмешивания — модифицируем финальный цвет**:
    // 1. Сэмплируем базовую virtual texture (уже смешанную)
    // 2. Заменяем её на "снежную" версию, если snow_factor > 0 и биом снежный

    // === Альтернативный подход: модификация финального цвета ===
    float4 baseColorMap = material.textures[BASECOLORMAP].Sample(sampler_objectshader, uv);
    float3 baseColor = baseColorMap.rgb;

    // Если в этом пикселе есть вклад снежных биомов — добавляем снег
    if (snow_factor > 0.001f && snow_biome_weight > 0.01f)
    {
        // Белый снег с лёгким оттенком
        float3 snowColor = float3(0.95, 0.97, 1.0);

        // Сила снега зависит от snow_factor и высоты (weight_high = high-altitude)
        float snowBlend = snow_factor * snow_biome_weight * weight_high;

        // Плавное смешивание
        baseColor = lerp(baseColor, snowColor, saturate(snowBlend));
    }

    // === 4. Применяем остальные параметры материала ===
    float roughness = material.GetRoughness();
    float metalness = material.GetMetalness();
    float reflectance = material.GetReflectance();

    // Нормаль (если нужна модификация — можно добавить)
    float3 normal = input.GetNormal();

    // === 5. Возвращаем цвет через стандартный PBR-путь ===
    // Но так как это OBJECTSHADER, мы просто возвращаем baseColor + emissive
    float3 emissive = material.GetEmissive();
    [branch]
    if (material.textures[EMISSIVEMAP].IsValid())
    {
        float4 emissiveMap = material.textures[EMISSIVEMAP].Sample(sampler_objectshader, uv);
        emissive += emissiveMap.rgb * emissiveMap.a;
    }

    float4 finalColor = float4(baseColor + emissive, 1.0);
    return saturateMediump(finalColor);
}
