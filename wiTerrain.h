#pragma once
#include "CommonInclude.h"
#include "wiScene_Decl.h"
#include "wiScene_Components.h"
#include "wiNoise.h"
#include "wiECS.h"
#include "wiColor.h"
#include "wiHairParticle.h"
#include "wiVector.h"

#include <memory>

#include "wiBacklog.h"

namespace wi::terrain
{
	struct Chunk
	{
		union
		{
			struct
			{
				int32_t x, z;
			};
			uint64_t raw = 0;
		};
		constexpr bool operator==(const Chunk& other) const
		{
			return raw == other.raw;
		}
		constexpr uint64_t compute_hash() const
		{
			return raw;
		}
	};
}

namespace std
{
	template <>
	struct hash<wi::terrain::Chunk>
	{
		constexpr uint64_t operator()(const wi::terrain::Chunk& chunk) const
		{
			return chunk.compute_hash();
		}
	};
}

namespace wi::terrain
{
	static constexpr int chunk_width = 64 + 3; // + 3: filler vertices for lod apron and grid perimeter
	static constexpr float chunk_half_width = (chunk_width - 1) * 0.5f;
	static constexpr float chunk_width_rcp = 1.0f / (chunk_width - 1);
	static constexpr uint32_t vertexCount = chunk_width * chunk_width;

	enum
	{
		MATERIAL_BASE,
		MATERIAL_BASE_VARIANT1,
		MATERIAL_SLOPE,
		MATERIAL_SLOPE_VARIANT1,
		MATERIAL_LOW_ALTITUDE,
		MATERIAL_LOW_VARIANT1,
		MATERIAL_HIGH_ALTITUDE,
		MATERIAL_HIGH_VARIANT1,
		MATERIAL_COUNT
	};

	enum BIOME_TYPE
	{
		BIOME_EQUATORIAL = 0,
		BIOME_TROPICAL = 1,
		BIOME_TEMPERATE = 2,
		BIOME_POLAR = 3,
		BIOME_COUNT = 4
	};

	static constexpr int TOTAL_MATERIAL_COUNT = MATERIAL_COUNT * BIOME_COUNT;

	enum NOISE_CHANNEL
	{
		NOISE_MOISTURE = 0,      // Влажность
		NOISE_ROUGHNESS = 1,     // Каменистость/шероховатость
		NOISE_VARIATION = 2,     // Общая вариация
		NOISE_DETAIL = 3,        // Детализация
		NOISE_CHANNEL_COUNT
	};

class NoiseGenerator
{
public:
    wi::noise::Perlin perlin_moisture;
    wi::noise::Perlin perlin_roughness;
    wi::noise::Perlin perlin_variation;
    wi::noise::Perlin perlin_detail;

    struct ChannelParams
    {
        float frequency = 0.001f;
        float amplitude = 1.0f;
        int octaves = 4;
        float persistence = 0.5f;

        void Serialize(wi::Archive& archive)
        {
            if (archive.IsReadMode())
            {
                archive >> frequency;
                archive >> amplitude;
                archive >> octaves;
                archive >> persistence;
            }
            else
            {
                archive << frequency;
                archive << amplitude;
                archive << octaves;
                archive << persistence;
            }
        }
    };

    ChannelParams channels[NOISE_CHANNEL_COUNT];
    bool enabled = true;

    NoiseGenerator()
    {
        // ===== ИСПРАВЛЕННЫЕ ЧАСТОТЫ =====
        // Для карты ~4096 единиц нужны более высокие частоты
        // чтобы пятна были заметны внутри биомов

        // Влажность - крупные пятна (период ~500 единиц = ~8 пятен на карту)
        channels[NOISE_MOISTURE].frequency = 0.002f;  // Было 0.0005
        channels[NOISE_MOISTURE].octaves = 3;
        channels[NOISE_MOISTURE].amplitude = 1.0f;
        channels[NOISE_MOISTURE].persistence = 0.5f;

        // Каменистость - средние пятна (период ~250 единиц)
        channels[NOISE_ROUGHNESS].frequency = 0.004f;  // Было 0.002
        channels[NOISE_ROUGHNESS].octaves = 4;
        channels[NOISE_ROUGHNESS].amplitude = 1.0f;
        channels[NOISE_ROUGHNESS].persistence = 0.5f;

        // Вариация - мелкие пятна (период ~100 единиц)
        channels[NOISE_VARIATION].frequency = 0.01f;   // Было 0.005
        channels[NOISE_VARIATION].octaves = 4;
        channels[NOISE_VARIATION].amplitude = 1.0f;
        channels[NOISE_VARIATION].persistence = 0.5f;

        // Детализация - очень мелкие (период ~50 единиц)
        channels[NOISE_DETAIL].frequency = 0.02f;      // Было 0.01
        channels[NOISE_DETAIL].octaves = 5;
        channels[NOISE_DETAIL].amplitude = 1.0f;
        channels[NOISE_DETAIL].persistence = 0.5f;
    }

    void Seed(uint32_t base_seed)
    {
        wi::backlog::post("[NoiseGenerator::Seed] Initializing with base seed: " + std::to_string(base_seed));

        perlin_moisture.init(base_seed);
        perlin_roughness.init(base_seed + 1000);
        perlin_variation.init(base_seed + 2000);
        perlin_detail.init(base_seed + 3000);

        wi::backlog::post("[NoiseGenerator::Seed] Frequencies: moisture=" +
            std::to_string(channels[NOISE_MOISTURE].frequency) +
            " roughness=" + std::to_string(channels[NOISE_ROUGHNESS].frequency) +
            " variation=" + std::to_string(channels[NOISE_VARIATION].frequency) +
            " detail=" + std::to_string(channels[NOISE_DETAIL].frequency));
    }
	static float ApplySharpness(float noise, float sharpness)
    {
    	if (sharpness <= 1.0f)
    		return noise;

    	// Ð¦ÐµÐ½Ñ‚Ñ€Ð¸Ñ€ÑƒÐµÐ¼ Ð²Ð¾ÐºÑ€ÑƒÐ³ 0.5, Ð¿Ñ€Ð¸Ð¼ÐµÐ½ÑÐµÐ¼ Ñ€ÐµÐ·ÐºÐ¾ÑÑ‚ÑŒ, Ð²Ð¾Ð·Ð²Ñ€Ð°Ñ‰Ð°ÐµÐ¼ Ð² [0, 1]
    	float centered = noise - 0.5f;
    	float sharpened = centered * sharpness;
    	return saturate(sharpened + 0.5f);
    }
    // Получить значение шума [0, 1]
    float GetNoise(NOISE_CHANNEL channel, const XMFLOAT3& world_pos) const
    {
        if (!enabled)
            return 0.5f;

        const ChannelParams& params = channels[channel];
        const wi::noise::Perlin* noise_gen = nullptr;

        switch (channel)
        {
        case NOISE_MOISTURE:
            noise_gen = &perlin_moisture;
            break;
        case NOISE_ROUGHNESS:
            noise_gen = &perlin_roughness;
            break;
        case NOISE_VARIATION:
            noise_gen = &perlin_variation;
            break;
        case NOISE_DETAIL:
            noise_gen = &perlin_detail;
            break;
        default:
            return 0.5f;
        }

        // Вычисляем шум (используем только X и Z для горизонтального распределения)
        float value = noise_gen->compute(
            world_pos.x * params.frequency,
            world_pos.z * params.frequency,  // Используем Z вместо Y для горизонтали
            0,  // Фиксированный seed-offset
            params.octaves,
            params.persistence
        );

        // Нормализуем из [-1, 1] в [0, 1]
        float normalized = (value * 0.5f + 0.5f) * params.amplitude;
        return saturate(normalized);
    }

    // Метод GetSplatMask больше НЕ НУЖЕН для расчёта весов!
    // Оставляем для обратной совместимости, но не используем

    void Serialize(wi::Archive& archive)
    {
        if (archive.IsReadMode())
        {
            archive >> enabled;
            for (int i = 0; i < NOISE_CHANNEL_COUNT; ++i)
            {
                channels[i].Serialize(archive);
            }
            perlin_moisture.Serialize(archive);
            perlin_roughness.Serialize(archive);
            perlin_variation.Serialize(archive);
            perlin_detail.Serialize(archive);
        }
        else
        {
            archive << enabled;
            for (int i = 0; i < NOISE_CHANNEL_COUNT; ++i)
            {
                channels[i].Serialize(archive);
            }
            perlin_moisture.Serialize(archive);
            perlin_roughness.Serialize(archive);
            perlin_variation.Serialize(archive);
            perlin_detail.Serialize(archive);
        }
    }
};

	class BiomeSystem
	{
	public:
		float biome_band_width = 1000.0f;
		float transition_width = 0.1f;
		float latitude_offset = 0.0f;

		float splat_blend_sharpness = 2.0f;
		float splat_noise_influence = 0.5f;


		float boundary_period1 = 2500.0f;   // wide wave Крупная волна
		float boundary_period2 = 900.0f;    // mid wave Средняя волна
		float boundary_period3 = 350.0f;    // short wave Мелкая волна (детализация)

		// Амплитуды (в нормализованном пространстве, где 0.125 = один сегмент биома)
		float boundary_amplitude1 = 0.045f; // wide wave Крупная волна
		float boundary_amplitude2 = 0.025f; //mid wave Средняя волна
		float boundary_amplitude3 = 0.012f; // short waveМелкая волна

		// Диагональные коэффициенты (влияние Z на фазу синуса)
		float boundary_diagonal2 = 0.0f;    // Для средней волны
		float boundary_diagonal3 = 0.0f;    // Для мелкой волны

		// individual biome width
		float biome_width_equatorial = 1.0f;
		float biome_width_tropical = 2.0f;
		float biome_width_temperate = 2.0f;
		float biome_width_polar = 1.0f;
		BiomeSystem() = default;

		// Определяет основной биом для заданной позиции (без переходов)
		// (Этот метод больше не используется напрямую — GetBiomeWeights делает всё)
		BIOME_TYPE GetPrimaryBiomeForPosition(const XMFLOAT3& world_pos) const
		{
			float deformed_lat = DeformLatitude(world_pos);
			float normalized_lat = std::abs(std::fmod(deformed_lat, 1.0f));
			if (normalized_lat < 0.125f) return BIOME_EQUATORIAL;
			if (normalized_lat < 0.25f) return BIOME_TROPICAL;
			if (normalized_lat < 0.375f) return BIOME_TEMPERATE;
			if (normalized_lat < 0.5f) return BIOME_POLAR;
			if (normalized_lat < 0.625f) return BIOME_POLAR;
			if (normalized_lat < 0.75f) return BIOME_TEMPERATE;
			if (normalized_lat < 0.875f) return BIOME_TROPICAL;
			return BIOME_TROPICAL;
		}

		// Вычисляет веса всех биомов с изогнутой границей и плавным переходом
 void GetBiomeWeights(const XMFLOAT3& world_pos, float weights[BIOME_COUNT]) const
    {
        // Инициализация весов
        for (int i = 0; i < BIOME_COUNT; ++i)
        {
            weights[i] = 0.0f;
        }

        // Получаем искажённую координату
        float deformed_lat = DeformLatitude(world_pos);

        float total_weighted_length = 0.0f;

        // Сегменты: Eq, Trop, Temp, Polar, Polar, Temp, Trop, Eq
        const BIOME_TYPE segment_biomes[8] = {
            BIOME_EQUATORIAL, BIOME_TROPICAL, BIOME_TEMPERATE, BIOME_POLAR,
            BIOME_POLAR, BIOME_TEMPERATE, BIOME_TROPICAL, BIOME_EQUATORIAL
        };

        float segment_widths[8];
        for (int i = 0; i < 8; ++i)
        {
            segment_widths[i] = GetBiomeWidthMultiplier(segment_biomes[i]);
            total_weighted_length += segment_widths[i];
        }

        // Нормализуем ширины, чтобы сумма = 1.0
        float segment_starts[9]; // 8 сегментов + конечная граница
        segment_starts[0] = 0.0f;
        for (int i = 0; i < 8; ++i)
        {
            segment_starts[i + 1] = segment_starts[i] + segment_widths[i] / total_weighted_length;
        }

        // Приводим к диапазону [0, 1) для циклического повторения
        float band_pos = std::fmod(std::abs(deformed_lat), 1.0f);

        // Находим текущий сегмент
        int current_segment_idx = 0;
        for (int i = 0; i < 8; ++i)
        {
            if (band_pos >= segment_starts[i] && band_pos < segment_starts[i + 1])
            {
                current_segment_idx = i;
                break;
            }
        }

        // Позиция внутри сегмента [0, 1]
        float segment_start = segment_starts[current_segment_idx];
        float segment_end = segment_starts[current_segment_idx + 1];
        float segment_progress = (band_pos - segment_start) / (segment_end - segment_start);

        // Определяем типы биомов
        BIOME_TYPE current_biome = segment_biomes[current_segment_idx];
        BIOME_TYPE next_biome = segment_biomes[(current_segment_idx + 1) % 8];

        // Если биомы одинаковые (например, Polar -> Polar), перехода нет
        if (current_biome == next_biome)
        {
            weights[current_biome] = 1.0f;
        }
        else
        {
            // Расчёт зоны перехода
            float safe_transition = std::max(0.001f, std::min(0.5f, transition_width));
            float transition_start = 1.0f - safe_transition;

            if (segment_progress > transition_start)
            {
                // Мы находимся в зоне перехода
                float t = (segment_progress - transition_start) / safe_transition;
                float smooth_t = t * t * (3.0f - 2.0f * t); // Smoothstep

                weights[current_biome] = 1.0f - smooth_t;
                weights[next_biome] = smooth_t;
            }
            else
            {
                weights[current_biome] = 1.0f;
            }
        }

    }
		
	private:

		float DeformLatitude(const XMFLOAT3& world_pos) const
		{
			float base_lat = (world_pos.z / biome_band_width) + latitude_offset;


			float distortion = 0.0f;

			const float pi2 = 2.0f * 3.14159265f;
			float freq1 = (boundary_period1 > 0.0f) ? (pi2 / boundary_period1) : 0.0f;
			float freq2 = (boundary_period2 > 0.0f) ? (pi2 / boundary_period2) : 0.0f;
			float freq3 = (boundary_period3 > 0.0f) ? (pi2 / boundary_period3) : 0.0f;

			if (freq1 > 0.0f && boundary_amplitude1 > 0.0f)
			{
				distortion += std::sin(world_pos.x * freq1) * boundary_amplitude1;
			}

			if (freq2 > 0.0f && boundary_amplitude2 > 0.0f)
			{
				distortion += std::sin((world_pos.x + world_pos.z * boundary_diagonal2) * freq2) * boundary_amplitude2;
			}

			if (freq3 > 0.0f && boundary_amplitude3 > 0.0f)
			{
				distortion += std::sin(world_pos.x * freq3 + world_pos.z * boundary_diagonal3) * boundary_amplitude3;
			}

			float result = base_lat + distortion;


			return result;
		}
		float GetBiomeWidthMultiplier(BIOME_TYPE biome) const
		{
			switch (biome)
			{
				case BIOME_EQUATORIAL: return biome_width_equatorial;
				case BIOME_TROPICAL:   return biome_width_tropical;
				case BIOME_TEMPERATE:  return biome_width_temperate;
				case BIOME_POLAR:      return biome_width_polar;
				default:               return 1.0f;
			}
		}
		BIOME_TYPE GetBiomeForSegment(int segment) const
		{
			int normalized_segment = segment % 8;
			if (normalized_segment < 0) normalized_segment += 8;

			switch (normalized_segment) {
			case 0: return BIOME_EQUATORIAL;    // 0.000 - 0.125
			case 1: return BIOME_TROPICAL;      // 0.125 - 0.250
			case 2: return BIOME_TEMPERATE;     // 0.250 - 0.375
			case 3: return BIOME_POLAR;         // 0.375 - 0.500
			case 4: return BIOME_POLAR;     // 0.500 - 0.625
			case 5: return BIOME_TEMPERATE;      // 0.625 - 0.750
			case 6: return BIOME_TROPICAL;    // 0.750 - 0.875
			case 7: return BIOME_EQUATORIAL;      // 0.875 - 1.000
			default: return BIOME_TEMPERATE;
			}
		}

	public:

		static const char* GetBiomeName(BIOME_TYPE biome)
		{
			switch (biome) {
			case BIOME_EQUATORIAL: return "Equatorial";
			case BIOME_TROPICAL: return "Tropical";
			case BIOME_TEMPERATE: return "Temperate";
			case BIOME_POLAR: return "Polar";
			default: return "Unknown";
			}
		}

		void Serialize(wi::Archive& archive)
		{
			if (archive.IsReadMode())
			{
				archive >> biome_band_width;
				archive >> transition_width;
				archive >> splat_blend_sharpness;
				archive >> splat_noise_influence;
				archive >> boundary_period1;
				archive >> boundary_period2;
				archive >> boundary_period3;
				archive >> boundary_amplitude1;
				archive >> boundary_amplitude2;
				archive >> boundary_amplitude3;
				archive >> boundary_diagonal2;
				archive >> boundary_diagonal3;

				// Множители ширины биомов
				archive >> biome_width_equatorial;
				archive >> biome_width_tropical;
				archive >> biome_width_temperate;
				archive >> biome_width_polar;

				archive >> latitude_offset;
			}
			else
			{
				archive << biome_band_width;
				archive << transition_width;
				archive << splat_blend_sharpness;
				archive << splat_noise_influence;
				archive << boundary_period1;
				archive << boundary_period2;
				archive << boundary_period3;
				archive << boundary_amplitude1;
				archive << boundary_amplitude2;
				archive << boundary_amplitude3;
				archive << boundary_diagonal2;
				archive << boundary_diagonal3;

				// Множители ширины биомов
				archive << biome_width_equatorial;
				archive << biome_width_tropical;
				archive << biome_width_temperate;
				archive << biome_width_polar;

				archive << latitude_offset;
			}
		}
	};

	struct VirtualTextureAtlas
	{
		struct Map
		{
			wi::graphics::Texture texture;
			wi::graphics::Texture texture_raw_block;
		};
		Map maps[4];
		wi::graphics::GPUBuffer tile_pool;

		uint8_t physical_tile_count_x = 0;
		uint8_t physical_tile_count_y = 0;

		struct Tile
		{
			uint8_t x = 0xFF;
			uint8_t y = 0xFF;
			constexpr bool IsValid() const
			{
				return x != 0xFF && y != 0xFF;
			}
			constexpr operator uint16_t() const { return uint16_t(uint16_t(x) | (uint16_t(y) << 8u)); }
		};
		wi::vector<Tile> free_tiles;

		struct PhysicalTile
		{
			const Tile* last_used = nullptr;
			uint64_t free_frames = 0;
		};
		wi::vector<PhysicalTile> physical_tiles;

		struct Residency
		{
			wi::graphics::Texture feedbackMap;
			wi::graphics::Texture residencyMap;
			wi::graphics::GPUBuffer requestBuffer;
			wi::graphics::GPUBuffer allocationBuffer;
			wi::graphics::GPUBuffer allocationBuffer_CPU_readback[wi::graphics::GraphicsDevice::GetBufferCount()];
			wi::graphics::GPUBuffer pageBuffer;
			wi::graphics::GPUBuffer pageBuffer_CPU_upload[wi::graphics::GraphicsDevice::GetBufferCount()];
			bool data_available_CPU[wi::graphics::GraphicsDevice::GetBufferCount()] = {};
			int16_t cpu_resource_id = 0;
			uint32_t resolution = 0;

			void init(uint32_t resolution);
			void reset();
		};
		wi::unordered_map<uint32_t, wi::vector<std::shared_ptr<Residency>>> free_residencies; // per resolution residencies

		bool allocate_tile(Tile& tile)
		{
			if (free_tiles.empty())
				return false;
			tile = free_tiles.back();
			free_tiles.pop_back();
			PhysicalTile& physical_tile = physical_tiles[tile.x + tile.y * physical_tile_count_x];
			physical_tile.last_used = &tile;
			physical_tile.free_frames = 0;
			return true;
		}
		bool request_residency(const Tile& tile)
		{
			if (check_tile_resident(tile))
			{
				physical_tiles[tile.x + tile.y * physical_tile_count_x].free_frames = 0;
				return true;
			}
			return false;
		}
		bool check_tile_resident(const Tile& tile) const
		{
			if (!tile.IsValid())
				return false;
			return physical_tiles[tile.x + tile.y * physical_tile_count_x].last_used == &tile;
		}
		uint64_t get_tile_frames(const Tile& tile) const
		{
			if (!tile.IsValid())
				return ~0ull;
			return physical_tiles[tile.x + tile.y * physical_tile_count_x].free_frames;
		}
		std::shared_ptr<Residency> allocate_residency(uint32_t resolution)
		{
			if (free_residencies[resolution].empty())
			{
				std::shared_ptr<Residency> residency = std::make_shared<Residency>();
				residency->init(resolution);
				free_residencies[resolution].push_back(residency);
			}
			std::shared_ptr<Residency> residency = free_residencies[resolution].back();
			free_residencies[resolution].pop_back();
			residency->reset();
			return residency;
		}
		void free_residency(std::shared_ptr<Residency>& residency)
		{
			if (residency == nullptr)
				return;
			free_residencies[residency->resolution].push_back(residency);
			residency = {};
		}
		inline bool IsValid() const
		{
			return tile_pool.IsValid();
		}
	};

	struct VirtualTexture
	{
		std::shared_ptr<VirtualTextureAtlas::Residency> residency;
		wi::vector<VirtualTextureAtlas::Tile> tiles;
		uint32_t lod_count = 0;
		uint32_t resolution = 0;

		void init(VirtualTextureAtlas& atlas, uint resolution);

		void free(VirtualTextureAtlas& atlas)
		{
			tiles.clear();
			atlas.free_residency(residency);
		}

		void invalidate()
		{
			resolution = 0;
		}

		struct AllocationRequest
		{
			uint32_t x = 0;
			uint32_t y = 0;
			uint32_t lod = 0;
			uint32_t tile_index = 0;
		};
		wi::vector<AllocationRequest> allocation_requests;

		// Attach this data to Virtual Texture because we will record these by separate CPU thread:
		struct UpdateRequest
		{
			uint16_t x = 0;
			uint16_t y = 0;
			uint16_t lod = 0;
			uint8_t tile_x = 0;
			uint8_t tile_y = 0;
		};
		mutable wi::vector<UpdateRequest> update_requests;
		wi::graphics::Texture blendmap;
	};

	struct BlendmapLayer
	{
		wi::vector<uint8_t> pixels;
	};

	struct ChunkData
	{
		wi::ecs::Entity entity = wi::ecs::INVALID_ENTITY;
		wi::ecs::Entity grass_entity = wi::ecs::INVALID_ENTITY;
		wi::ecs::Entity props_entity = wi::ecs::INVALID_ENTITY;
		float prop_density_current = 1;
		float grass_density_current = 1;
		const XMFLOAT3* mesh_vertex_positions = nullptr;
		wi::HairParticleSystem grass;
		wi::vector<BlendmapLayer> blendmap_layers;
		wi::vector<BlendmapLayer> biome_blendmap_layers;
		wi::vector<BlendmapLayer> spline_blendmap_layers;
		wi::vector<BlendmapLayer> blendmap_variant_layers;


		wi::graphics::Texture blendmap;
		wi::primitive::Sphere sphere;
		XMFLOAT3 position = XMFLOAT3(0, 0, 0);
		bool visible = true;

		std::shared_ptr<VirtualTexture> vt;
		wi::vector<uint16_t> heightmap_data;
		wi::graphics::Texture heightmap;
		bool dirty = false;
		void enable_blendmap_layer(size_t materialIndex)
		{
			while (blendmap_layers.size() < materialIndex + 1)
			{
				blendmap_layers.emplace_back().pixels.resize(vertexCount);
			}
		}
		void enable_variant_layer(size_t materialIndex)
		{
			while (blendmap_variant_layers.size() < materialIndex + 1)
			{
				blendmap_variant_layers.emplace_back().pixels.resize(vertexCount);
			}
		}
	};

	struct Prop
	{
		wi::vector<uint8_t> data; // serialized component data storage
		int min_count_per_chunk = 0; // a chunk will try to generate min this many props of this type
		int max_count_per_chunk = 10; // a chunk will try to generate max this many props of this type
		int region = 0; // region selection in range [0,3] (0: base/grass, 1: slopes, 2: low altitude (bottom level-0), 3: high altitude (0-top level))
		float region_power = 1; // region weight affection power factor
		float noise_frequency = 1; // perlin noise's frequency for placement factor
		float noise_power = 1; // perlin noise's power
		float threshold = 0.5f; // the chance of placement (higher is less chance)
		float min_size = 1; // scaling randomization range min
		float max_size = 1; // scaling randomization range max
		float min_y_offset = 0; // min randomized offset on Y axis
		float max_y_offset = 0; // max randomized offset on Y axis
	};

	struct Modifier;
	struct Generator;

// Thread-safe cache for terrain chunks in fixed heightmap mode
struct TerrainChunkCache
{
    // Cache for all generated chunks (never deleted in fixed mode)
    wi::unordered_map<Chunk, ChunkData> chunks;

    // Set of currently active (visible) chunks
    wi::unordered_set<Chunk> active_chunks;

    // Progress tracking
    uint32_t chunks_generated = 0;
    uint32_t total_chunks = 0;
    bool generation_complete = false;

    // Thread safety
    mutable std::mutex mutex;

    // Thread-safe operations
    void AddChunk(const Chunk& chunk, ChunkData&& data)
    {
        std::lock_guard<std::mutex> lock(mutex);
        chunks[chunk] = std::move(data);
        chunks_generated++;
    }

    bool HasChunk(const Chunk& chunk) const
    {
        std::lock_guard<std::mutex> lock(mutex);
        return chunks.find(chunk) != chunks.end();
    }

    ChunkData* GetChunk(const Chunk& chunk)
    {
        std::lock_guard<std::mutex> lock(mutex);
        auto it = chunks.find(chunk);
        return (it != chunks.end()) ? &it->second : nullptr;
    }

    bool IsActive(const Chunk& chunk) const
    {
        std::lock_guard<std::mutex> lock(mutex);
        return active_chunks.find(chunk) != active_chunks.end();
    }

    void SetActive(const Chunk& chunk, bool active)
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (active)
            active_chunks.insert(chunk);
        else
            active_chunks.erase(chunk);
    }

    size_t GetCacheSize() const
    {
        std::lock_guard<std::mutex> lock(mutex);
        return chunks.size();
    }

    float GetProgress() const
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (total_chunks == 0)
            return 1.0f;
        return static_cast<float>(chunks_generated) / static_cast<float>(total_chunks);
    }

    void Clear()
    {
        std::lock_guard<std::mutex> lock(mutex);
        chunks.clear();
        active_chunks.clear();
        chunks_generated = 0;
        total_chunks = 0;
        generation_complete = false;
    }
};
	struct Terrain
	{
		enum FLAGS
		{
			EMPTY = 0,
			CENTER_TO_CAM = 1 << 0,
			REMOVAL = 1 << 1,
			GRASS = 1 << 2,
			GENERATION_STARTED = 1 << 4,
			PHYSICS = 1 << 5,
			TESSELLATION = 1 << 6,
		};
		uint32_t _flags = CENTER_TO_CAM | REMOVAL | GRASS;

		wi::ecs::Entity terrainEntity = wi::ecs::INVALID_ENTITY;
		std::function<void(wi::scene::MeshComponent&)> mesh_postprocess_callback;
		wi::ecs::Entity chunkGroupEntity = wi::ecs::INVALID_ENTITY;
		wi::scene::Scene* scene = nullptr;
		BiomeSystem biomeSystem; // MODIFY
		NoiseGenerator noiseGenerator; // MODIFY
		float snow_factor = 0.0f; 
		void SetSnowFactor(float factor) { snow_factor = wi::math::Clamp(factor, 0.0f, 1.0f); }

		wi::vector<wi::ecs::Entity> materialEntities;
		wi::vector<wi::ecs::Entity> splineMaterialEntities;
		wi::ecs::Entity grassEntity = wi::ecs::INVALID_ENTITY;
		wi::scene::WeatherComponent weather;
		wi::HairParticleSystem grass_properties;
		wi::scene::MaterialComponent grass_material;
		wi::unordered_map<Chunk, ChunkData> chunks;
		Chunk center_chunk;
		wi::noise::Perlin perlin_noise;
		wi::vector<Prop> props;
		int grass_chunk_dist = 1;

		bool use_heightmap_bounds = false;
		bool needs_generation_update = true;

		XMFLOAT2 heightmap_world_min = XMFLOAT2(-FLT_MAX, -FLT_MAX);

		XMFLOAT2 heightmap_world_max = XMFLOAT2(FLT_MAX, FLT_MAX);

		// For generating scene on a background thread:
		float generation_time_budget_milliseconds = 8; // after this much time, the generation thread will start to exit. This can help avoid a very long running, resource consuming and slow cancellation generation
		std::shared_ptr<Generator> generator;

		wi::vector<VirtualTexture*> virtual_textures_in_use;
		wi::graphics::Sampler sampler;
		VirtualTextureAtlas atlas;

		wi::graphics::GPUBuffer chunk_buffer;
		int chunk_buffer_range = 3; // how many chunks to upload to GPU in X and Z directions

		bool IsGenerating() const;

		constexpr bool IsCenterToCamEnabled() const { return _flags & CENTER_TO_CAM; }
		constexpr bool IsRemovalEnabled() const { return _flags & REMOVAL; }
		constexpr bool IsGrassEnabled() const { return _flags & GRASS; }
		constexpr bool IsGenerationStarted() const { return _flags & GENERATION_STARTED; }
		constexpr bool IsPhysicsEnabled() const { return _flags & PHYSICS; }
		constexpr bool IsTessellationEnabled() const { return _flags & TESSELLATION; }

		constexpr void SetCenterToCamEnabled(bool value) { if (value) { _flags |= CENTER_TO_CAM; } else { _flags &= ~CENTER_TO_CAM; } }
		constexpr void SetRemovalEnabled(bool value) { if (value) { _flags |= REMOVAL; } else { _flags &= ~REMOVAL; } }
		constexpr void SetGrassEnabled(bool value) { if (value) { _flags |= GRASS; } else { _flags &= ~GRASS; } }
		constexpr void SetGenerationStarted(bool value) { if (value) { _flags |= GENERATION_STARTED; } else { _flags &= ~GENERATION_STARTED; } }
		constexpr void SetPhysicsEnabled(bool value) { if (value) { _flags |= PHYSICS; } else { _flags &= ~PHYSICS; } }
		constexpr void SetTessellationEnabled(bool value) { if (value) { _flags |= TESSELLATION; } else { _flags &= ~TESSELLATION; } }

		float lod_bias = 0;
		int generation = 12;
		int prop_generation = 10;
		int physics_generation = 3;
		float prop_density = 1;
		float grass_density = 1;
		float chunk_scale = 1;
		uint32_t seed = 3926;
		float bottomLevel = -55;
		float topLevel = 380;
		float region1 = 1;
		float region2 = 2;
		float region3 = 8;

		wi::vector<std::shared_ptr<Modifier>> modifiers;
		wi::vector<Modifier*> modifiers_to_remove;

		// When enabled, all chunks are pre-generated once and cached in memory
	//	bool cached_chunks_mode = false; // MODIFY

		// Cache system (owned by pointer to avoid copy  issues with ECS)
	//	std::shared_ptr<TerrainChunkCache> chunk_cache_ptr; // MODIFY

		Terrain();
		~Terrain();


		// Restarts the terrain generation from scratch
		//	This will remove previously existing terrain
		void Generation_Restart();
		// This will run the actual generation tasks, call it once per frame
		void Generation_Update(const wi::scene::CameraComponent& camera);
		// Tells the generation thread that it should be cancelled and blocks until that is confirmed
		void Generation_Cancel();

		// Pre-generates all chunks within heightmap bounds (called once at startup)
		// void PreGenerateAllChunks(); // MODIFY
		// // Shows a cached chunk (makes entity visible)
		// void ShowChunk(const Chunk& chunk);// MODIFY
		// // Hides a cached chunk (makes entity invisible, but keeps in cache)
		// void HideChunk(const Chunk& chunk);// MODIFY
		// // Checks if chunk is currently active (visible)
		// bool IsChunkActive(const Chunk& chunk) const;// MODIFY
		// // Gets progress of initial chunk generation (0.0 to 1.0)
		// float GetGenerationProgress() const;// MODIFY
		// Creates the textures for a chunk data
		void CreateChunkRegionTexture(ChunkData& chunk_data);

		void UpdateVirtualTexturesCPU();
		void UpdateVirtualTexturesGPU(wi::graphics::CommandList cmd) const;
		void CopyVirtualTexturePageStatusGPU(wi::graphics::CommandList cmd) const;
		void AllocateVirtualTextureTileRequestsGPU(wi::graphics::CommandList cmd) const;
		void WritebackTileRequestsGPU(wi::graphics::CommandList cmd) const;

		ShaderTerrain GetShaderTerrain() const;

		void InvalidateProps();

		void Serialize(wi::Archive& archive, wi::ecs::EntitySerializer& seri);

	private:
		wi::vector<wi::scene::MaterialComponent> materials; // temp storage allocation
	};

	struct Modifier
	{
		virtual ~Modifier() = default;

		enum class Type
		{
			Perlin,
			Voronoi,
			Heightmap,
		} type = Type::Perlin;

		enum class BlendMode
		{
			Normal,
			Additive,
			Multiply,
		} blend = BlendMode::Normal;

		float weight = 0.5f;
		float frequency = 0.0008f;

		// helpers for more user friendly setup with scaling in world space:
		constexpr void SetScale(float scale) { frequency = 1.0f / scale; }
		constexpr float GetScale() const { return 1.0f / frequency; }

		virtual void Seed(uint32_t seed) {}
		virtual void Apply(const XMFLOAT2& world_pos, float& height) = 0;
		constexpr void Blend(float& height, float value)
		{
			switch (blend)
			{
			default:
			case BlendMode::Normal:
				height = wi::math::Lerp(height, value, weight);
				break;
			case BlendMode::Multiply:
				height *= value * weight;
				break;
			case BlendMode::Additive:
				height += value * weight;
				break;
			}
		}
	};
	struct PerlinModifier : public Modifier
	{
		int octaves = 6;
		uint32_t seed = 0;
		wi::noise::Perlin perlin_noise;

		PerlinModifier() { type = Type::Perlin; }
		void Seed(uint32_t seed) override
		{
			this->seed = seed;
			perlin_noise.init(seed);
		}
		void Apply(const XMFLOAT2& world_pos, float& height) override
		{
			XMFLOAT2 p = world_pos;
			p.x *= frequency;
			p.y *= frequency;
			Blend(height, perlin_noise.compute(p.x, p.y, 0, octaves) * 0.5f + 0.5f);
		}
	};
	struct VoronoiModifier : public Modifier
	{
		float fade = 2.59f;
		float shape = 0.7f;
		float falloff = 6;
		float perturbation = 0.1f;
		uint32_t seed = 0;
		wi::noise::Perlin perlin_noise;

		VoronoiModifier() { type = Type::Voronoi; }
		void Seed(uint32_t seed) override
		{
			this->seed = seed;
			perlin_noise.init(seed);
		}
		void Apply(const XMFLOAT2& world_pos, float& height) override
		{
			XMFLOAT2 p = world_pos;
			p.x *= frequency;
			p.y *= frequency;
			if (perturbation > 0)
			{
				const float angle = perlin_noise.compute(p.x, p.y, 0, 6) * XM_2PI;
				p.x += std::sin(angle) * perturbation;
				p.y += std::cos(angle) * perturbation;
			}
			wi::noise::voronoi::Result res = wi::noise::voronoi::compute(p.x, p.y, (float)seed);
			float weight = std::pow(1 - saturate((res.distance - shape) * fade), std::max(0.0001f, falloff));
			Blend(height, weight);
		}
	};
	struct HeightmapModifier : public Modifier
	{
		float amount = 0.1f; // multiplier for height values

		wi::vector<uint8_t> data;
		int width = 0;
		int height = 0;

		HeightmapModifier() { type = Type::Heightmap; SetScale(1.0f); }
		void Apply(const XMFLOAT2& world_pos, float& height) override
		{
			XMFLOAT2 p = world_pos;
			p.x *= frequency;
			p.y *= frequency;
			XMFLOAT2 pixel = XMFLOAT2(p.x + this->width * 0.5f, p.y + this->height * 0.5f);
			if (pixel.x >= 0 && pixel.x < this->width && pixel.y >= 0 && pixel.y < this->height)
			{
				const int idx = int(pixel.x) + int(pixel.y) * this->width;
				float value = 0;
				if (data.size() == this->width * this->height * sizeof(uint8_t))
				{
					value = ((float)data[idx] / 255.0f);
				}
				else if (data.size() == this->width * this->height * sizeof(uint16_t))
				{
					value = ((float)((uint16_t*)data.data())[idx] / 65535.0f);
				}
				Blend(height, value * amount);
			}
		}
	};

}
