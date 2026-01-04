// SnowDecal_PS.hlsl
#define WI_ROOTSIG_DECAL "RootFlags(ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT | DENY_HULL_SHADER_ROOT_ACCESS | DENY_DOMAIN_SHADER_ROOT_ACCESS | DENY_GEOMETRY_SHADER_ROOT_ACCESS), " \
    "DescriptorTable(SRV(t0, numDescriptors = 1), SRV(t2, numDescriptors = 1)), " \
    "DescriptorTable(Sampler(s0, numDescriptors = 1), Sampler(s2, numDescriptors = 1)), " \
    "CBV(b0, visibility = SHADER_VISIBILITY_PIXEL)"

[RootSignature(WI_ROOTSIG_DECAL)]
// Текстуры
Texture2D decalAlbedo : register(t0);
Texture2DArray terrainVirtualTexture : register(t2); // Биомы в R-канале

// Сэмплеры — объявляем вручную в совместимом стиле
SamplerState sampler_linear : register(s0);
SamplerState sampler_point : register(s1);

// Константный буфер (автоматически биндится движком для декалей)
cbuffer cbDecal : register(b0)
{
    float4x4 VP;
    float4x4 world;
    float4 color; // .w = global snow intensity (0..1)
    float2 screenSize;
    float blendPower;
    float normalStrength;
    float2 uvScale;
    float2 uvOffset;
};

// Семантики — как в Wicked Engine для декалей
struct PS_INPUT
{
    float4 pos : SV_POSITION;
    float3 worldPos : TEXCOORD0;
    float3 viewRay : TEXCOORD1;
    float2 uv : TEXCOORD2;
};

// Биомы (из wiTerrain.h)
static const uint BIOME_EQUATORIAL = 0;
static const uint BIOME_TROPICAL   = 1;
static const uint BIOME_TEMPERATE  = 2;
static const uint BIOME_POLAR      = 3;

float4 main(PS_INPUT input) : SV_TARGET
{
    // === 1. Преобразуем мировую позицию в UV виртуальной текстуры ===
    // Размер мира: [-7000, +7000] → [0, 1]
    // biome_band_width = 3500 → полная длина = 14000
    float2 vtUV = (input.worldPos.xz + 7000.0f) / 14000.0f;

    // === 2. Читаем биом из R-канала VT (хранится как [0..1] → *255 → uint) ===
    float biomeValue = terrainVirtualTexture.SampleLevel(sampler_point, float3(vtUV, 0), 0).r;
    uint biome = asuint(biomeValue * 255.0f + 0.5f);

    // === 3. Маска: снег только в умеренном и полярном ===
    if (biome != BIOME_TEMPERATE && biome != BIOME_POLAR)
        return float4(0, 0, 0, 0); // прозрачно

    // === 4. Получаем цвет снега ===
    float4 albedo = decalAlbedo.Sample(sampler_linear, input.uv);

    // === 5. Применяем глобальную альфу (из decal->color.w) ===
    float alpha = color.w * albedo.a;
    return float4(albedo.rgb, alpha);
}
