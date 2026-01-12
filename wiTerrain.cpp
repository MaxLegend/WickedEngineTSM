
#include "wiTerrain.h"
#include "wiProfiler.h"
#include "wiTimer.h"
#include "wiRenderer.h"
#include "wiHelper.h"
#include "wiScene.h"
#include "wiPhysics.h"
#include "wiImage.h"
#include "wiFont.h"
#include "wiTextureHelper.h"
#include "wiBacklog.h"
#include "wiGlobalDebug.h"
#include <mutex>
#include <string>
#include <atomic>

using namespace wi::ecs;
using namespace wi::scene;
using namespace wi::graphics;

namespace wi::terrain
{


	struct ChunkIndices
	{
		wi::vector<uint32_t> indices;
		struct LOD
		{
			uint32_t indexOffset = 0;
			uint32_t indexCount = 0;
		};
		wi::vector<LOD> lods;

		ChunkIndices()
		{
			const int max_lod = (int)std::log2(chunk_width - 3) + 1;
			lods.resize(max_lod);
			for (int lod = 0; lod < max_lod; ++lod)
			{
				lods[lod].indexOffset = (uint32_t)indices.size();

				if (lod == 0)
				{
					for (int x = 0; x < chunk_width - 1; x++)
					{
						for (int z = 0; z < chunk_width - 1; z++)
						{
							int lowerLeft = x + z * chunk_width;
							int lowerRight = (x + 1) + z * chunk_width;
							int topLeft = x + (z + 1) * chunk_width;
							int topRight = (x + 1) + (z + 1) * chunk_width;

							indices.push_back(topLeft);
							indices.push_back(lowerLeft);
							indices.push_back(lowerRight);

							indices.push_back(topLeft);
							indices.push_back(lowerRight);
							indices.push_back(topRight);
						}
					}
				}
				else
				{
					const int step = 1 << lod;
					// inner grid:
					for (int x = 1; x < chunk_width - 2; x += step)
					{
						for (int z = 1; z < chunk_width - 2; z += step)
						{
							int lowerLeft = x + z * chunk_width;
							int lowerRight = (x + step) + z * chunk_width;
							int topLeft = x + (z + step) * chunk_width;
							int topRight = (x + step) + (z + step) * chunk_width;

							indices.push_back(topLeft);
							indices.push_back(lowerLeft);
							indices.push_back(lowerRight);

							indices.push_back(topLeft);
							indices.push_back(lowerRight);
							indices.push_back(topRight);
						}
					}
					// bottom border:
					for (int x = 0; x < chunk_width - 1; ++x)
					{
						const int z = 0;
						int current = x + z * chunk_width;
						int neighbor = x + 1 + z * chunk_width;
						int connection = 1 + ((x + (step + 1) / 2 - 1) / step) * step + (z + 1) * chunk_width;

						indices.push_back(current);
						indices.push_back(neighbor);
						indices.push_back(connection);

						if (((x - 1) % (step)) == step / 2) // halfway fill triangle
						{
							int connection1 = 1 + (((x - 1) + (step + 1) / 2 - 1) / step) * step + (z + 1) * chunk_width;

							indices.push_back(current);
							indices.push_back(connection);
							indices.push_back(connection1);
						}
					}
					// top border:
					for (int x = 0; x < chunk_width - 1; ++x)
					{
						const int z = chunk_width - 1;
						int current = x + z * chunk_width;
						int neighbor = x + 1 + z * chunk_width;
						int connection = 1 + ((x + (step + 1) / 2 - 1) / step) * step + (z - 1) * chunk_width;

						indices.push_back(current);
						indices.push_back(connection);
						indices.push_back(neighbor);

						if (((x - 1) % (step)) == step / 2) // halfway fill triangle
						{
							int connection1 = 1 + (((x - 1) + (step + 1) / 2 - 1) / step) * step + (z - 1) * chunk_width;

							indices.push_back(current);
							indices.push_back(connection1);
							indices.push_back(connection);
						}
					}
					// left border:
					for (int z = 0; z < chunk_width - 1; ++z)
					{
						const int x = 0;
						int current = x + z * chunk_width;
						int neighbor = x + (z + 1) * chunk_width;
						int connection = x + 1 + (((z + (step + 1) / 2 - 1) / step) * step + 1) * chunk_width;

						indices.push_back(current);
						indices.push_back(connection);
						indices.push_back(neighbor);

						if (((z - 1) % (step)) == step / 2) // halfway fill triangle
						{
							int connection1 = x + 1 + ((((z - 1) + (step + 1) / 2 - 1) / step) * step + 1) * chunk_width;

							indices.push_back(current);
							indices.push_back(connection1);
							indices.push_back(connection);
						}
					}
					// right border:
					for (int z = 0; z < chunk_width - 1; ++z)
					{
						const int x = chunk_width - 1;
						int current = x + z * chunk_width;
						int neighbor = x + (z + 1) * chunk_width;
						int connection = x - 1 + (((z + (step + 1) / 2 - 1) / step) * step + 1) * chunk_width;

						indices.push_back(current);
						indices.push_back(neighbor);
						indices.push_back(connection);

						if (((z - 1) % (step)) == step / 2) // halfway fill triangle
						{
							int connection1 = x - 1 + ((((z - 1) + (step + 1) / 2 - 1) / step) * step + 1) * chunk_width;

							indices.push_back(current);
							indices.push_back(connection);
							indices.push_back(connection1);
						}
					}
				}

				lods[lod].indexCount = (uint32_t)indices.size() - lods[lod].indexOffset;
			}
		}
	};
	inline ChunkIndices& chunk_indices()
	{
		static ChunkIndices state;
		return state;
	}

	struct Generator
	{
		wi::scene::Scene scene; // The background generation thread can safely add things to this, it will be merged into the main scene when it is safe to do so
		wi::jobsystem::context workload;
		std::atomic_bool cancelled{ false };
		wi::vector<SplineComponent> splines;
		wi::vector<Chunk> removable_chunks; // chunks that were invalidated are regenerated on the generator thread. Before merging them with the scene, the previous version of them will need to be removed from the destination scene
		std::deque<Chunk> priority_invalidation; // to not let invalidation stuck at same chunks every frame while editing splines, for more appealing visual feedback
	};

	wi::jobsystem::context virtual_texture_ctx;

	static std::mutex locker;

	constexpr void weight_norm(XMFLOAT4& weights)
	{
		const float norm = 1.0f / (weights.x + weights.y + weights.z + weights.w);
		weights.x *= norm;
		weights.y *= norm;
		weights.z *= norm;
		weights.w *= norm;
	};


	void VirtualTextureAtlas::Residency::init(uint32_t resolution)
	{
		this->resolution = resolution;
		GraphicsDevice* device = GetDevice();

		uint32_t lod_count = 0;
		uint32_t tile_count = 0;
		uint32_t side = resolution;
		while (side >= SVT_TILE_SIZE)
		{
			tile_count += (side / SVT_TILE_SIZE) * (side / SVT_TILE_SIZE);
			side /= 2;
			lod_count++;
		}
		tile_count += 1; // packed mips

		if (resolution > SVT_TILE_SIZE)
		{
			uint32_t granularity = resolution / SVT_TILE_SIZE;

			TextureDesc td;
			td.width = granularity;
			td.height = granularity;

			td.format = Format::R8G8B8A8_UINT;
			td.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			td.usage = Usage::DEFAULT;
			td.layout = ResourceState::UNORDERED_ACCESS;
			td.mip_levels = lod_count;
			wi::vector<uint32_t> default_data(td.width * td.height);
			wi::vector<SubresourceData> initdata(lod_count);
			for (uint32_t lod = 0; lod < lod_count; ++lod)
			{
				initdata[lod].data_ptr = default_data.data();
				initdata[lod].row_pitch = sizeof(uint32_t) * std::max(1u, td.width >> lod);
			}
			bool success = device->CreateTexture(&td, initdata.data(), &residencyMap);
			assert(success);
			device->SetName(&residencyMap, "VirtualTexture::residencyMap");

			for (uint32_t i = 0; i < lod_count; ++i)
			{
				int subresource_index = device->CreateSubresource(&residencyMap, SubresourceType::UAV, 0, 1, i, 1);
				assert(subresource_index == i);
			}

			td.format = Format::R32_UINT; // shader atomic support needed
			td.bind_flags = BindFlag::UNORDERED_ACCESS | BindFlag::SHADER_RESOURCE;
			td.usage = Usage::DEFAULT;
			td.layout = ResourceState::UNORDERED_ACCESS;
			td.mip_levels = 1;
			std::fill(default_data.begin(), default_data.end(), 0xFF);
			success = device->CreateTexture(&td, initdata.data(), &feedbackMap);
			assert(success);
			device->SetName(&feedbackMap, "VirtualTexture::feedbackMap");

			{
				GPUBufferDesc bd;
				bd.misc_flags = ResourceMiscFlag::BUFFER_RAW;
				bd.usage = Usage::DEFAULT;
				bd.bind_flags = BindFlag::UNORDERED_ACCESS;
				bd.size = sizeof(uint32_t) * tile_count;
				wi::vector<uint32_t> data(tile_count);
				std::fill(data.begin(), data.end(), 0xFF);
				success = device->CreateBuffer(&bd, data.data(), &requestBuffer);
				assert(success);
				device->SetName(&requestBuffer, "VirtualTexture::requestBuffer");
			}
			{
				GPUBufferDesc bd;
				bd.misc_flags = ResourceMiscFlag::BUFFER_RAW;
				bd.usage = Usage::DEFAULT;
				bd.bind_flags = BindFlag::UNORDERED_ACCESS;
				bd.size = sizeof(uint32_t) * (tile_count + 1); // +1: atomic global counter
				wi::vector<uint32_t> data(tile_count + 1);
				success = device->CreateBuffer(&bd, data.data(), &allocationBuffer);
				assert(success);
				device->SetName(&allocationBuffer, "VirtualTexture::allocationBuffer");

				bd.misc_flags = {};
				bd.bind_flags = BindFlag::NONE;
				bd.usage = Usage::READBACK;
				for (int i = 0; i < arraysize(allocationBuffer_CPU_readback); ++i)
				{
					success = device->CreateBuffer(&bd, nullptr, &allocationBuffer_CPU_readback[i]);
					assert(success);
					device->SetName(&allocationBuffer_CPU_readback[i], "VirtualTexture::allocationBuffer_CPU_readback[i]");
				}
			}
			{
				GPUBufferDesc bd;
				bd.format = Format::R16_UINT;
				bd.usage = Usage::DEFAULT;
				bd.bind_flags = BindFlag::SHADER_RESOURCE;
				bd.size = GetFormatStride(bd.format) * tile_count;
				success = device->CreateBuffer(&bd, nullptr, &pageBuffer);
				assert(success);
				device->SetName(&pageBuffer, "VirtualTexture::pageBuffer");

				bd.misc_flags = {};
				bd.usage = Usage::UPLOAD;
				bd.bind_flags = {};
				for (int i = 0; i < arraysize(pageBuffer_CPU_upload); ++i)
				{
					success = device->CreateBuffer(&bd, nullptr, &pageBuffer_CPU_upload[i]);
					assert(success);
					device->SetName(&pageBuffer_CPU_upload[i], "VirtualTexture::pageBuffer_CPU_upload[i]");
				}
			}
		}
	}
	void VirtualTextureAtlas::Residency::reset()
	{
		for (int i = 0; i < arraysize(data_available_CPU); ++i)
		{
			data_available_CPU[i] = false;
		}
		cpu_resource_id = 0;
	}

	void VirtualTexture::init(VirtualTextureAtlas& atlas, uint resolution)
	{
		this->resolution = resolution;

		lod_count = 0;
		uint32_t tile_count = 0;
		uint32_t side = resolution;
		while (side >= SVT_TILE_SIZE)
		{
			tile_count += (side / SVT_TILE_SIZE) * (side / SVT_TILE_SIZE);
			side /= 2;
			lod_count++;
		}

		std::scoped_lock lck(locker);
		free(atlas);
		if (tile_count > 1)
		{
			// close by chunks have residency and packed mips
			residency = atlas.allocate_residency(resolution);
			tile_count += 1; // packed mip chain
			lod_count += 1; // packed mip chain
			tiles.resize(tile_count);
			if (atlas.allocate_tile(tiles[tile_count - 1]))
			{
				// packed mip tail update:
				UpdateRequest& request = update_requests.emplace_back();
				request.lod = lod_count - 1;
				request.tile_x = tiles[tile_count - 1].x;
				request.tile_y = tiles[tile_count - 1].y;
				request.x = 0;
				request.y = 0;
			}
			if (atlas.allocate_tile(tiles[tile_count - 2]))
			{
				// last nonpacked mip update:
				UpdateRequest& request = update_requests.emplace_back();
				request.lod = lod_count - 2;
				request.tile_x = tiles[tile_count - 2].x;
				request.tile_y = tiles[tile_count - 2].y;
				request.x = 0;
				request.y = 0;
			}
		}
		else
		{
			// far away chunks only have 1 tile
			tiles.resize(tile_count);
			if (atlas.allocate_tile(tiles.back()))
			{
				// update the only tile there is:
				UpdateRequest& request = update_requests.emplace_back();
				request.lod = lod_count - 1;
				request.tile_x = tiles.back().x;
				request.tile_y = tiles.back().y;
				request.x = 0;
				request.y = 0;
			}
		}
	}

	Terrain::Terrain()
	{
		weather.ambient = XMFLOAT3(0.4f, 0.4f, 0.4f);
		weather.SetRealisticSky(true);
		weather.SetRealisticSkyAerialPerspective(true);
		weather.SetVolumetricClouds(true);
		weather.volumetricCloudParameters.layerFirst.extinctionCoefficient = XMFLOAT3(0.71f * 0.05f, 0.86f * 0.05f, 1.0f * 0.05f);
		weather.volumetricCloudParameters.layerFirst.totalNoiseScale = 0.0009f;
		weather.volumetricCloudParameters.layerFirst.curlScale = 0.15f;
		weather.volumetricCloudParameters.layerFirst.detailNoiseModifier = 0.5;
		weather.volumetricCloudParameters.layerFirst.weatherScale = 0.000035f;
		weather.volumetricCloudParameters.layerFirst.coverageMinimum = 0.25f;
		weather.volumetricCloudParameters.layerFirst.typeAmount = 0.0f;
		weather.volumetricCloudParameters.layerFirst.typeMinimum = 0.0f;
		weather.volumetricCloudParameters.layerFirst.rainAmount = 0.9f;
		weather.volumetricCloudParameters.layerFirst.rainMinimum = 0.0f;
		weather.volumetricCloudParameters.layerFirst.gradientSmall = XMFLOAT4(0.01f, 0.07f, 0.08f, 0.14f);
		weather.volumetricCloudParameters.layerFirst.windSpeed = 20.0f;
		weather.volumetricCloudParameters.layerFirst.coverageWindSpeed = 35.0f;
		weather.volumetricCloudParameters.layerSecond.coverageAmount = 0.0f;
		weather.oceanParameters.waterHeight = -10;
		weather.oceanParameters.wave_amplitude = 1000;
		weather.oceanParameters.patch_length = 20;
		weather.fogStart = 0;
		weather.fogDensity = 0.001f;
		weather.SetHeightFog(true);
		weather.fogHeightStart = 0;
		weather.fogHeightEnd = 500;
		weather.windDirection = XMFLOAT3(0.05f, 0.05f, 0.05f);
		weather.windSpeed = 4;
		weather.stars = 0.6f;

	//	chunk_cache_ptr = std::make_shared<TerrainChunkCache>();

		grass_properties.viewDistance = chunk_width;

		generator = std::make_shared<Generator>();

		//materialEntities.resize(MATERIAL_COUNT);
		materialEntities.resize(MATERIAL_COUNT * BIOME_COUNT); // MODIFY
	}
	Terrain::~Terrain()
	{
		Generation_Cancel();
		wi::jobsystem::Wait(virtual_texture_ctx);
	}
	bool Terrain::IsGenerating() const {
		return generator != nullptr && wi::jobsystem::IsBusy(generator->workload);
	}
void Terrain::Generation_Restart()
{
	wi::backlog::post("[Terrain::Generation_Restart] ===== Starting terrain generation restart =====");

	SetGenerationStarted(true);
	Generation_Cancel();
	generator->scene.Clear();

		wi::backlog::post("[Terrain::Generation_Restart] Generator scene cleared");


	// Save material parameters
	materials.resize(materialEntities.size());
	int saved_materials = 0;
	for (int i = 0; i < materialEntities.size(); ++i)
	{
		MaterialComponent* material = scene->materials.GetComponent(materialEntities[i]);
		if (material == nullptr)
			continue;
		materials[i] = *material;
		materials[i].SetDirty(false);
		saved_materials++;
	}

	wi::backlog::post("[Terrain::Generation_Restart] Saved " + std::to_string(saved_materials) +
		" materials out of " + std::to_string(materialEntities.size()) + " total slots");

	// Save grass parameters
	if (scene->hairs.Contains(grassEntity))
	{
		grass_properties = *scene->hairs.GetComponent(grassEntity);
		grass_properties.SetDirty(false);

			wi::backlog::post("[Terrain::Generation_Restart] Saved grass properties");

	}
	if (scene->materials.Contains(grassEntity))
	{
		grass_material = *scene->materials.GetComponent(grassEntity);
		grass_material.SetDirty(false);

			wi::backlog::post("[Terrain::Generation_Restart] Saved grass material");

	}

	// Clear chunks and free virtual textures
	int freed_vt_count = 0;
	for (auto it = chunks.begin(); it != chunks.end(); it++)
	{
		ChunkData& chunk_data = it->second;
		if (chunk_data.vt != nullptr)
		{
			chunk_data.vt->free(atlas);
			freed_vt_count++;
		}
	}
	chunks.clear();

	wi::backlog::post("[Terrain::Generation_Restart] Cleared " + std::to_string(freed_vt_count) + " virtual textures");

	if (chunkGroupEntity != INVALID_ENTITY)
	{
		scene->Entity_Remove(chunkGroupEntity);

			wi::backlog::post("[Terrain::Generation_Restart] Removed chunk group entity");

	}

	// Initialize noise generators
	perlin_noise.init(seed);
	noiseGenerator.Seed(seed);

	//wi::backlog::post("[Terrain::Generation_Restart] Initialized all noise generators with seed: " + std::to_string(seed));
		wi::backlog::post("[Terrain::Generation_Restart] NoiseGenerator initialized:");
		wi::backlog::post("[Terrain::Generation_Restart]   enabled=" + std::to_string(noiseGenerator.enabled));
		wi::backlog::post("[Terrain::Generation_Restart]   moisture: freq=" +
			std::to_string(noiseGenerator.channels[NOISE_MOISTURE].frequency) +
			" oct=" + std::to_string(noiseGenerator.channels[NOISE_MOISTURE].octaves));
		wi::backlog::post("[Terrain::Generation_Restart]   splat_noise_influence=" +
			std::to_string(biomeSystem.splat_noise_influence));
		wi::backlog::post("[Terrain::Generation_Restart]   splat_blend_sharpness=" +
			std::to_string(biomeSystem.splat_blend_sharpness));

	for (auto& modifier : modifiers)
	{
		modifier->Seed(seed);
	}


		wi::backlog::post("[Terrain::Generation_Restart] Seeded " + std::to_string(modifiers.size()) + " modifiers");


	// Add weather if needed
	bool created_terrain_weather = false;
	if (scene->weathers.GetCount() == 0)
	{
		if (!scene->weathers.Contains(terrainEntity))
		{
			scene->weathers.Create(terrainEntity);
			created_terrain_weather = true;
		}
	}
	if (created_terrain_weather)
	{
		*scene->weathers.GetComponent(terrainEntity) = weather;
		wi::backlog::post("[Terrain::Generation_Restart] Created terrain weather component");
	}
	if (!weather.IsOceanEnabled())
	{
		scene->ocean = {};
	}

	// Restore surface source materials WITH VARIANTS
	{
		for (size_t i = 0; i < materialEntities.size(); ++i)
		{
			if (materialEntities[i] == INVALID_ENTITY)
			{
				materialEntities[i] = CreateEntity();
			}
			scene->Component_Attach(materialEntities[i], terrainEntity);
			if (!scene->materials.Contains(materialEntities[i]))
			{
				scene->materials.Create(materialEntities[i]);
			}
			if (i < materials.size())
			{
				*scene->materials.GetComponent(materialEntities[i]) = materials[i];
			}

			// Создаем имена для материалов с вариантами
			if (!scene->names.Contains(materialEntities[i]))
			{
				std::string name;
				int biome_idx = i / MATERIAL_COUNT;
				int mat_type = i % MATERIAL_COUNT;

				const char* biome_name = BiomeSystem::GetBiomeName((BIOME_TYPE)biome_idx);

				switch (mat_type)
				{
				case MATERIAL_BASE:
					name = std::string(biome_name) + "_base";
					break;
				case MATERIAL_BASE_VARIANT1:
					name = std::string(biome_name) + "_base_variant1";
					break;
				case MATERIAL_SLOPE:
					name = std::string(biome_name) + "_slope";
					break;
				case MATERIAL_SLOPE_VARIANT1:
					name = std::string(biome_name) + "_slope_variant1";
					break;
				case MATERIAL_LOW_ALTITUDE:
					name = std::string(biome_name) + "_low";
					break;
				case MATERIAL_LOW_VARIANT1:
					name = std::string(biome_name) + "_low_variant1";
					break;
				case MATERIAL_HIGH_ALTITUDE:
					name = std::string(biome_name) + "_high";
					break;
				case MATERIAL_HIGH_VARIANT1:
					name = std::string(biome_name) + "_high_variant1";
					break;
				default:
					name = std::string(biome_name) + "_unknown";
					break;
				}

				scene->names.Create(materialEntities[i]) = name;
			}
		}


	}

	// Restore grass parameters
	{
		if (grassEntity == INVALID_ENTITY)
		{
			grassEntity = CreateEntity();
		}
		if (!scene->hairs.Contains(grassEntity))
		{
			scene->hairs.Create(grassEntity);
		}
		if (!scene->materials.Contains(grassEntity))
		{
			scene->materials.Create(grassEntity);
		}
		if (!scene->names.Contains(grassEntity))
		{
			scene->names.Create(grassEntity) = "grass";
		}
		*scene->hairs.GetComponent(grassEntity) = grass_properties;
		*scene->materials.GetComponent(grassEntity) = grass_material;

			wi::backlog::post("[Terrain::Generation_Restart] Restored grass entity");

	}

	if (chunkGroupEntity == INVALID_ENTITY)
	{
		chunkGroupEntity = CreateEntity();
	}
	scene->Component_Attach(chunkGroupEntity, terrainEntity);
	if (!scene->names.Contains(chunkGroupEntity))
	{
		scene->names.Create(chunkGroupEntity) = "chunks";
	}

	wi::backlog::post("[Terrain::Generation_Restart] ===== Generation restart complete =====");
}
void Terrain::Generation_Update(const CameraComponent& camera)
{
		if (!needs_generation_update && !wi::jobsystem::IsBusy(generator->workload))
		{
			// ATTENTION найти причину загружать чанк только ОДИН РАЗ - при ините?
			return;
		}

	if (wi::jobsystem::IsBusy(generator->workload)) return;
	//	if (!needs_generation_update) return;

	bool restart_generation = false;
	if (!IsGenerationStarted())
	{
		restart_generation = true;
	}

	if (!modifiers_to_remove.empty())
	{
		for (auto& modifier : modifiers_to_remove)
		{
			for (auto it = modifiers.begin(); it != modifiers.end(); ++it)
			{
				if (it->get() == modifier)
				{
					modifiers.erase(it);
					break;
				}
			}
		}
		restart_generation = true;
		modifiers_to_remove.clear();
	}

	for (wi::ecs::Entity entity : materialEntities)
	{
		MaterialComponent* material = scene->materials.GetComponent(entity);
		if (material == nullptr)
			continue;
		if (material->IsDirty())
		{
			restart_generation = true;
			break;
		}
	}

	splineMaterialEntities.clear();
	for (size_t i = 0; i < scene->splines.GetCount(); ++i)
	{
		const SplineComponent& spline = scene->splines[i];
		if (spline.terrain_modifier_amount > 0 || spline.prev_terrain_modifier_amount > 0)
		{
			restart_generation |= spline.dirty_terrain;
			if (restart_generation)
			{
				spline.dirty_terrain = false;
				spline.prev_terrain_modifier_amount = spline.terrain_modifier_amount;
				spline.prev_terrain_pushdown = spline.terrain_pushdown;
				spline.prev_terrain_texture_falloff = spline.terrain_texture_falloff;
				spline.prev_terrain_generation_nodes = (int)spline.spline_node_entities.size();
			}
			restart_generation |= spline.materialEntity != spline.materialEntity_terrainPrev;
			const MaterialComponent* splineMaterial = scene->materials.GetComponent(spline.materialEntity);
			if (splineMaterial != nullptr)
			{
				restart_generation |= splineMaterial->IsDirty();
				splineMaterialEntities.push_back(spline.materialEntity);
			}
			spline.materialEntity_terrainPrev = spline.materialEntity;
		}
	}

	if (restart_generation)
	{
		Generation_Restart();
	}

	if (terrainEntity == INVALID_ENTITY)
	{
		for (auto it = chunks.begin(); it != chunks.end(); it++)
		{
			ChunkData& chunk_data = it->second;
			if (chunk_data.vt != nullptr)
			{
				chunk_data.vt->free(atlas);
			}
		}
		chunks.clear();
		return;
	}

	if (chunkGroupEntity == INVALID_ENTITY)
	{
		chunkGroupEntity = terrainEntity;
	}

	WeatherComponent* weather_component = scene->weathers.GetComponent(terrainEntity);
	if (weather_component != nullptr)
	{
		weather = *weather_component;
	}

	for (Chunk chunk : generator->removable_chunks)
	{
		auto it = chunks.find(chunk);
		if (it != chunks.end())
		{
			if (g_isDebugEnabled) wi::backlog::post("removable_chunks: [Terrain::Generation_Update] Removing chunk (" +
				std::to_string(chunk.x) + ", " + std::to_string(chunk.z) +
				") from async removable list (generator->removable_chunks).");

			ChunkData& chunk_data = it->second;
			scene->Entity_Remove(chunk_data.entity);
			chunk_data.props_entity = INVALID_ENTITY;
			if (chunk_data.vt != nullptr)
			{
				chunk_data.vt->invalidate();
			}
		}
	}
	generator->removable_chunks.clear();

	scene->MergeFastInternal(generator->scene);

	const float chunk_scale_rcp = 1.0f / chunk_scale;
	if (IsCenterToCamEnabled())
	{
		center_chunk.x = (int)std::floor((camera.Eye.x + chunk_half_width) * chunk_width_rcp * chunk_scale_rcp);
		center_chunk.z = (int)std::floor((camera.Eye.z + chunk_half_width) * chunk_width_rcp * chunk_scale_rcp);
	}

	const int removal_threshold = generation + 2;
	GraphicsDevice* device = GetDevice();

	bool virtual_texture_any = false;
	if (scene->materials.GetCount() > 0)
	{
		for (wi::ecs::Entity entity : materialEntities)
		{
			MaterialComponent* material = scene->materials.GetComponent(entity);
			if (material == nullptr)
				continue;
			for (int i = 0; i < TEXTURESLOT_COUNT && !virtual_texture_any; ++i)
			{
				switch (i)
				{
				case MaterialComponent::BASECOLORMAP:
				case MaterialComponent::NORMALMAP:
				case MaterialComponent::SURFACEMAP:
				case MaterialComponent::EMISSIVEMAP:
					if (material->textures[i].resource.IsValid())
					{
						virtual_texture_any = true;
					}
					break;
				default:
					break;
				}
			}
			if (virtual_texture_any)
				break;
		}

		if (grassEntity != INVALID_ENTITY)
		{
			MaterialComponent* material_grassparticle_in_scene = scene->materials.GetComponent(grassEntity);
			if (material_grassparticle_in_scene != nullptr)
			{
				grass_material = *material_grassparticle_in_scene;
			}
			HairParticleSystem* hair = scene->hairs.GetComponent(grassEntity);
			if (hair != nullptr)
			{
				grass_properties = *hair;
			}
		}
	}

	grass_chunk_dist = int(grass_properties.viewDistance / chunk_width + 0.5f);

	for (auto it = chunks.begin(); it != chunks.end();)
	{
		const Chunk& chunk = it->first;
		ChunkData& chunk_data = it->second;
		chunk_data.visible = camera.frustum.CheckSphere(chunk_data.sphere.center, chunk_data.sphere.radius);
		const int dist = std::max(std::abs(center_chunk.x - chunk.x), std::abs(center_chunk.z - chunk.z));

		if (wi::renderer::GetOcclusionCullingEnabled())
		{
			size_t object_index = scene->objects.GetIndex(chunk_data.entity);
			if (object_index < scene->occlusion_results_objects.size())
			{
				if (scene->occlusion_results_objects[object_index].IsOccluded())
				{
					chunk_data.visible = false;
				}
			}
		}

		MeshComponent* chunk_mesh = scene->meshes.GetComponent(chunk_data.entity);
		if (chunk_mesh != nullptr)
		{
			chunk_data.mesh_vertex_positions = chunk_mesh->vertex_positions.data();
			if (IsTessellationEnabled())
			{
				chunk_mesh->tessellationFactor = 32;
			}
			else
			{
				chunk_mesh->tessellationFactor = 0;
			}
			if (!chunk_mesh->bvh.IsValid())
			{
				chunk_mesh->SetBVHEnabled(true);
			}
		}
		else
		{
			chunk_data.mesh_vertex_positions = nullptr;
		}

		ObjectComponent* chunk_object = scene->objects.GetComponent(chunk_data.entity);
		if (chunk_object != nullptr)
		{
			chunk_object->SetWetmapEnabled(scene->IsWetmapProcessingRequired());
			chunk_object->emissiveColor.w = virtual_texture_any ? 1.0f : 0.0f;
		}

	if (IsRemovalEnabled())
{
    if (dist > removal_threshold)
    {
        if (g_isDebugEnabled)
        {
            wi::backlog::post("[Terrain::Generation_Update] Removing distant chunk (" +
                std::to_string(chunk.x) + ", " + std::to_string(chunk.z) +
                ") – distance " + std::to_string(dist) +
                " exceeds removal threshold " + std::to_string(removal_threshold));
        }

        // CRITICAL FIX: Validate entity before removal
        if (chunk_data.entity == wi::ecs::INVALID_ENTITY)
        {
            wi::backlog::post("[Terrain::Generation_Update] WARNING: Chunk (" +
                std::to_string(chunk.x) + ", " + std::to_string(chunk.z) +
                ") has invalid entity, skipping removal", wi::backlog::LogLevel::Warning);

            it = chunks.erase(it);
            continue;
        }

        // IMPORTANT: Get ObjectComponent before any removal to check mesh_index
        ObjectComponent* chunk_object = scene->objects.GetComponent(chunk_data.entity);
        if (chunk_object != nullptr)
        {
            // if (g_debugLoggingEnabled)
            // {
            //     wi::backlog::post("[Terrain::Generation_Update] Chunk entity has ObjectComponent with mesh_index " +
            //         std::to_string(chunk_object->mesh_index));
            // }

            // CRITICAL: Invalidate mesh_index BEFORE entity removal
            // This prevents renderer from trying to access the mesh during removal
            chunk_object->mesh_index = ~0u; // Set to invalid index

            // if (g_debugLoggingEnabled)
            // {
            //     wi::backlog::post("[Terrain::Generation_Update] Invalidated mesh_index for chunk object");
            // }
        }
        else
        {
            // if (g_debugLoggingEnabled)
            // {
            //     wi::backlog::post("[Terrain::Generation_Update] WARNING: Chunk entity has no ObjectComponent");
            // }
        }

        // Free virtual texture before entity removal
        if (chunk_data.vt != nullptr)
        {
            chunk_data.vt->free(atlas);

            // if (g_debugLoggingEnabled)
            // {
            //     wi::backlog::post("[Terrain::Generation_Update] Freed virtual texture for chunk");
            // }
        }

        // Now safe to remove entity - mesh_index is already invalidated
        scene->Entity_Remove(chunk_data.entity);

        // if (g_debugLoggingEnabled)
        // {
        //     wi::backlog::post("[Terrain::Generation_Update] Entity removed, erasing from chunks map");
        // }

        // Erase from chunks map
        it = chunks.erase(it);
        continue;
    }
			else
			{
				if (chunk_data.grass_entity != INVALID_ENTITY && (dist > grass_chunk_dist || !IsGrassEnabled()))
				{
					if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Removing grass from chunk (" +
						std::to_string(chunk.x) + ", " + std::to_string(chunk.z) +
						") – either out of grass distance (" + std::to_string(dist) + " > " + std::to_string(grass_chunk_dist) +
						") or grass disabled");

					scene->Entity_Remove(chunk_data.grass_entity);
					chunk_data.grass_entity = INVALID_ENTITY;
				}
				if (chunk_data.props_entity != INVALID_ENTITY && (dist > prop_generation || std::abs(chunk_data.prop_density_current - prop_density) > std::numeric_limits<float>::epsilon()))
				{
					if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Removing props from chunk (" +
						std::to_string(chunk.x) + ", " + std::to_string(chunk.z) +
						") – either out of prop distance (" + std::to_string(dist) + " > " + std::to_string(prop_generation) +
						") or prop density changed (" + std::to_string(chunk_data.prop_density_current) + " → " + std::to_string(prop_density) + ")");

					scene->Entity_Remove(chunk_data.props_entity);
					chunk_data.props_entity = INVALID_ENTITY;
				}
			}
		}

		if (chunk_data.visible && chunk_data.grass_entity != INVALID_ENTITY)
		{
			wi::HairParticleSystem* grass = scene->hairs.GetComponent(chunk_data.grass_entity);
			if (grass != nullptr)
			{
				chunk_data.grass_density_current = grass_density;
				grass->strandCount = uint32_t(chunk_data.grass.strandCount * chunk_data.grass_density_current);
				grass->length = grass_properties.length;
				grass->randomness = grass_properties.randomness;
				grass->randomSeed = grass_properties.randomSeed;
				grass->stiffness = grass_properties.stiffness;
				grass->viewDistance = grass_properties.viewDistance;
				grass->width = grass_properties.width;
				grass->uniformity = grass_properties.uniformity;
				grass->atlas_rects = grass_properties.atlas_rects;
				grass->segmentCount = grass_properties.segmentCount;
				grass->billboardCount = grass_properties.billboardCount;
				grass->drag = grass_properties.drag;
				grass->gravityPower = grass_properties.gravityPower;
			}
			MaterialComponent* chunkGrassMaterial = scene->materials.GetComponent(chunk_data.grass_entity);
			if (chunkGrassMaterial != nullptr)
			{
				*chunkGrassMaterial = grass_material;
			}
		}

		RigidBodyPhysicsComponent* rigidbody = scene->rigidbodies.GetComponent(chunk_data.entity);
		if (IsPhysicsEnabled())
		{
			const ObjectComponent* object = scene->objects.GetComponent(chunk_data.entity);
			if (dist < physics_generation)
			{
				if (rigidbody == nullptr)
				{
					RigidBodyPhysicsComponent& newrigidbody = scene->rigidbodies.Create(chunk_data.entity);
					newrigidbody.shape = RigidBodyPhysicsComponent::HEIGHTFIELD;
					newrigidbody.mass = 0;
					newrigidbody.friction = 0.8f;
				}
				else
				{
					rigidbody->shape = RigidBodyPhysicsComponent::HEIGHTFIELD;
				}
			}
			else if (rigidbody != nullptr)
			{
				scene->rigidbodies.Remove(chunk_data.entity);
			}
		}
		else
		{
			if (rigidbody != nullptr)
			{
				scene->rigidbodies.Remove(chunk_data.entity);
			}
		}
		it++;
	}

	if (virtual_texture_any)
	{
		UpdateVirtualTexturesCPU();
	}

	const uint64_t required_chunk_buffer_size = sizeof(ShaderTerrainChunk) * (chunk_buffer_range * 2 + 1) * (chunk_buffer_range * 2 + 1);
	if (chunk_buffer.desc.size < required_chunk_buffer_size)
	{
		GPUBufferDesc desc;
		desc.usage = Usage::DEFAULT;
		desc.size = required_chunk_buffer_size;
		desc.bind_flags = BindFlag::SHADER_RESOURCE;
		desc.misc_flags = ResourceMiscFlag::BUFFER_STRUCTURED;
		desc.stride = sizeof(ShaderTerrainChunk);
		bool success = device->CreateBuffer(&desc, nullptr, &chunk_buffer);
		assert(success);
		device->SetName(&chunk_buffer, "wi::terrain::Terrain::chunk_buffer");
	}

	generator->cancelled.store(false);
	generator->workload.priority = wi::jobsystem::Priority::Low;
	generator->splines.clear();
	for (size_t i = 0; i < scene->splines.GetCount(); ++i)
	{
		const SplineComponent& spline = scene->splines[i];
		if (spline.terrain_modifier_amount > 0)
		{
			generator->splines.push_back(spline);
			generator->splines.back().aabb._min.y = -FLT_MAX;
			generator->splines.back().aabb._max.y = FLT_MAX;
		}
	}

	wi::jobsystem::Execute(generator->workload, [=](wi::jobsystem::JobArgs a) {
		if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Starting terrain chunk generation cycle...");

		wi::Timer timer;
		bool generated_something = false;

		auto request_chunk = [&](int offset_x, int offset_z)
		{
			Chunk chunk = center_chunk;
			chunk.x += offset_x;
			chunk.z += offset_z;

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Requesting chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");

			if (use_heightmap_bounds)
			{
				float chunkCenterX = float(chunk.x * (chunk_width - 1)) * chunk_scale;
				float chunkCenterZ = float(chunk.z * (chunk_width - 1)) * chunk_scale;
				float halfChunkSize = (chunk_width - 1) * chunk_scale * 0.5f;
				float chunkMinX = chunkCenterX - halfChunkSize;
				float chunkMaxX = chunkCenterX + halfChunkSize;
				float chunkMinZ = chunkCenterZ - halfChunkSize;
				float chunkMaxZ = chunkCenterZ + halfChunkSize;

				if (chunkMaxX < heightmap_world_min.x || chunkMinX > heightmap_world_max.x ||
					chunkMaxZ < heightmap_world_min.y || chunkMinZ > heightmap_world_max.y)
				{
					return;
				}
			}

			auto it = chunks.find(chunk);
			if (it != chunks.end() && it->second.entity != INVALID_ENTITY)
			{
				if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) +
					") already exists – skipping generation.");
				return;
			}

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Starting generation of chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");

			ChunkData& chunk_data = chunks[chunk];
			chunk_data.entity = generator->scene.Entity_CreateObject("chunk_" + std::to_string(chunk.x) + "_" + std::to_string(chunk.z));
			ObjectComponent& object = *generator->scene.objects.GetComponent(chunk_data.entity);
			object.lod_bias = lod_bias;
			object.filterMask |= wi::enums::FILTER_NAVIGATION_MESH;
			object.filterMask |= wi::enums::FILTER_TERRAIN;
			generator->scene.Component_Attach(chunk_data.entity, chunkGroupEntity);
			TransformComponent& transform = *generator->scene.transforms.GetComponent(chunk_data.entity);
			transform.ClearTransform();
			chunk_data.position = XMFLOAT3(float(chunk.x * (chunk_width - 1)) * chunk_scale, 0, float(chunk.z * (chunk_width - 1)) * chunk_scale);
			transform.Translate(chunk_data.position);
			transform.UpdateTransform();
			MaterialComponent& material = generator->scene.materials.Create(chunk_data.entity);
			material.SetRoughness(1);
			material.SetMetalness(1);
			material.SetReflectance(1);
			material.SetEmissiveStrength(100);
			MeshComponent& mesh = generator->scene.meshes.Create(chunk_data.entity);
			mesh.SetQuantizedPositionsDisabled(true);
			object.meshID = chunk_data.entity;
			mesh.indices = chunk_indices().indices;
			for (auto& lod : chunk_indices().lods)
			{
				mesh.subsets.emplace_back();
				mesh.subsets.back().materialID = chunk_data.entity;
				mesh.subsets.back().indexCount = lod.indexCount;
				mesh.subsets.back().indexOffset = lod.indexOffset;
			}
			mesh.subsets_per_lod = 1;
			mesh.vertex_positions.resize(vertexCount);
			mesh.vertex_normals.resize(vertexCount);
			mesh.vertex_tangents.resize(vertexCount);
			mesh.vertex_uvset_0.resize(vertexCount);
			chunk_data.blendmap_layers.resize(4);
			for (auto& x : chunk_data.blendmap_layers)
			{
				x.pixels.resize(vertexCount);
			}
			chunk_data.blendmap_variant_layers.resize(4);
			for (auto& x : chunk_data.blendmap_variant_layers)
			{
				x.pixels.resize(vertexCount);
			}
			chunk_data.biome_blendmap_layers.resize(BIOME_COUNT);
			for (auto& x : chunk_data.biome_blendmap_layers)
			{
				x.pixels.resize(vertexCount);
			}
			chunk_data.spline_blendmap_layers.resize(splineMaterialEntities.size());
			for (auto& x : chunk_data.spline_blendmap_layers)
			{
				x.pixels.resize(vertexCount);
			}
			chunk_data.mesh_vertex_positions = mesh.vertex_positions.data();
			chunk_data.heightmap_data.resize(vertexCount);
			wi::HairParticleSystem grass = grass_properties;
			grass.vertex_lengths.resize(vertexCount);
			std::atomic<uint32_t> grass_valid_vertex_count{ 0 };
			std::atomic_bool slope_cast_shadow;
			slope_cast_shadow.store(false);

			wi::jobsystem::context ctx;
			ctx.priority = wi::jobsystem::Priority::Low;

			constexpr int chunk_width_padded = chunk_width + 1;
			constexpr uint32_t vertexCount_padded = chunk_width_padded * chunk_width_padded;
			float heights_padded[chunk_width_padded][chunk_width_padded];
			const XMVECTOR UP = XMVectorSet(0, 1, 0, 0);

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Computing heightfield for chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
			wi::jobsystem::Dispatch(ctx, vertexCount_padded, chunk_width_padded * 4, [&](wi::jobsystem::JobArgs args) {
				const uint32_t index = args.jobIndex;
				const XMUINT2 coord = XMUINT2(index % chunk_width_padded, index / chunk_width_padded);
				const float x = (float(coord.x) - chunk_half_width) * chunk_scale;
				const float z = (float(coord.y) - chunk_half_width) * chunk_scale;
				float height = 0;
				const XMFLOAT2 world_pos = XMFLOAT2(chunk_data.position.x + x, chunk_data.position.z + z);
				for (auto& modifier : modifiers)
				{
					modifier->Apply(world_pos, height);
				}
				height = lerp(bottomLevel, topLevel, height);
				const bool is_real_vertex = coord.x < chunk_width && coord.y < chunk_width;
				const uint32_t real_index = coord.x + coord.y * chunk_width;
				const XMVECTOR P = XMVectorSet(world_pos.x, -100000, world_pos.y, 0);
				int splinematerialcnt = -1;
				for (size_t j = 0; j < generator->splines.size(); ++j)
				{
					const SplineComponent& spline = generator->splines[j];
					if (spline.materialEntity != INVALID_ENTITY)
						splinematerialcnt++;
					if (!spline.aabb.intersects(P))
						continue;
					XMVECTOR S = spline.TraceSplinePlane(P, UP, 4);
					S = spline.ClosestPointOnSpline(S, 4);
					const float splineheight = XMVectorGetY(S);
					const float splinedist = wi::math::Distance(XMVectorSetY(P, splineheight), S);
					const float splinefactor = 1.0f - smoothstep(0.0f, 1.0f, saturate(splinedist * sqr(spline.terrain_modifier_amount)));
					if (is_real_vertex && spline.materialEntity != INVALID_ENTITY)
					{
						chunk_data.spline_blendmap_layers[splinematerialcnt].pixels[real_index] =
							uint8_t(smoothstep(clamp(spline.terrain_texture_falloff, 0.0f, 0.999f), 1.0f, splinefactor) * 255);
					}
					height = lerp(height, splineheight - spline.terrain_pushdown, splinefactor);
				}
				heights_padded[coord.x][coord.y] = height;
			});
			wi::jobsystem::Wait(ctx);

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Computing normals, materials, biomes, and grass for chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
			wi::jobsystem::Dispatch(ctx, vertexCount, chunk_width * 4, [&](wi::jobsystem::JobArgs args) {
				const uint32_t index = args.jobIndex;
				const XMUINT2 coord = XMUINT2(index % chunk_width, index / chunk_width);
				const float x = (float(coord.x) - chunk_half_width) * chunk_scale;
				const float z = (float(coord.y) - chunk_half_width) * chunk_scale;
				const float height = heights_padded[coord.x][coord.y];
				const XMVECTOR corners[3] = {
					XMVectorSet(chunk_data.position.x + x, height, chunk_data.position.z + z, 0),
					XMVectorSet(chunk_data.position.x + x + 1, heights_padded[coord.x + 1][coord.y], chunk_data.position.z + z, 0),
					XMVectorSet(chunk_data.position.x + x, heights_padded[coord.x][coord.y + 1], chunk_data.position.z + z + 1, 0),
				};
				const XMVECTOR T = XMVectorSubtract(corners[1], corners[2]);
				const XMVECTOR B = XMVectorSubtract(corners[0], corners[1]);
				const XMVECTOR N = XMVector3Normalize(XMVector3Cross(T, B));
				XMFLOAT3 normal;
				XMStoreFloat3(&normal, N);
				const float slope_amount = 1.0f - saturate(normal.y);
				if (slope_amount > 0.1f)
					slope_cast_shadow.store(true);

				const float SLOPE_START_THRESHOLD = 0.2f;
				const float SLOPE_FULL_THRESHOLD = 0.5f;
				const float SLOPE_END_THRESHOLD = 0.8f;
				float slope_ramp_up = smoothstep(SLOPE_START_THRESHOLD, SLOPE_FULL_THRESHOLD, slope_amount);
				float slope_ramp_down = 1.0f - smoothstep(SLOPE_FULL_THRESHOLD, SLOPE_END_THRESHOLD, slope_amount);
				float region_slope = slope_ramp_up * slope_ramp_down;
				float region_base = 1.0f - region_slope;
				region_base = std::max(region_base, 0.0f);
				float region_low_altitude = region2 == 0 ? 1 : smoothstep(0.0f, region2,
					wi::math::InverseLerp(0, bottomLevel, height));
				float region_high_altitude = region3 == 0 ? 1 : smoothstep(0.0f, region3,
					wi::math::InverseLerp(0, topLevel, height));
				float steep_cliff_factor = smoothstep(SLOPE_END_THRESHOLD, 0.9f, slope_amount);
				region_high_altitude = saturate(region_high_altitude + steep_cliff_factor);
				region_low_altitude = saturate(region_low_altitude - region_slope);
				region_high_altitude = saturate(region_high_altitude - region_slope * (1.0f - steep_cliff_factor));

				XMFLOAT3 world_vertex_pos(chunk_data.position.x + x, height, chunk_data.position.z + z);
				float influence = biomeSystem.splat_noise_influence;
				float sharpness = biomeSystem.splat_blend_sharpness;
				float noise_moisture = noiseGenerator.GetNoise(NOISE_MOISTURE, world_vertex_pos);
				float noise_roughness = noiseGenerator.GetNoise(NOISE_ROUGHNESS, world_vertex_pos);
				float noise_variation = noiseGenerator.GetNoise(NOISE_VARIATION, world_vertex_pos);
				float noise_detail = noiseGenerator.GetNoise(NOISE_DETAIL, world_vertex_pos);
				if (sharpness > 1.0f)
				{
					noise_moisture = NoiseGenerator::ApplySharpness(noise_moisture, sharpness);
					noise_roughness = NoiseGenerator::ApplySharpness(noise_roughness, sharpness);
					noise_variation = NoiseGenerator::ApplySharpness(noise_variation, sharpness);
					noise_detail = NoiseGenerator::ApplySharpness(noise_detail, sharpness);
				}
				float base_blend = noise_moisture * influence;
				float slope_blend = noise_roughness * influence;
				float low_blend = noise_variation * influence;
				float high_blend = noise_detail * influence;

				float final_base = region_base * (1.0f - base_blend);
				float final_base_var = region_base * base_blend;
				float final_slope = region_slope * (1.0f - slope_blend);
				float final_slope_var = region_slope * slope_blend;
				float final_low = region_low_altitude * (1.0f - low_blend);
				float final_low_var = region_low_altitude * low_blend;
				float final_high = region_high_altitude * (1.0f - high_blend);
				float final_high_var = region_high_altitude * high_blend;

				float total_weight = final_base + final_base_var + final_slope + final_slope_var +
					final_low + final_low_var + final_high + final_high_var + 0.0001f;
				final_base /= total_weight;
				final_base_var /= total_weight;
				final_slope /= total_weight;
				final_slope_var /= total_weight;
				final_low /= total_weight;
				final_low_var /= total_weight;
				final_high /= total_weight;
				final_high_var /= total_weight;

				chunk_data.blendmap_layers[0].pixels[index] = uint8_t(final_base * 255);
				chunk_data.blendmap_layers[1].pixels[index] = uint8_t(final_slope * 255);
				chunk_data.blendmap_layers[2].pixels[index] = uint8_t(final_low * 255);
				chunk_data.blendmap_layers[3].pixels[index] = uint8_t(final_high * 255);
				chunk_data.blendmap_variant_layers[0].pixels[index] = uint8_t(final_base_var * 255);
				chunk_data.blendmap_variant_layers[1].pixels[index] = uint8_t(final_slope_var * 255);
				chunk_data.blendmap_variant_layers[2].pixels[index] = uint8_t(final_low_var * 255);
				chunk_data.blendmap_variant_layers[3].pixels[index] = uint8_t(final_high_var * 255);

				float biome_weights[BIOME_COUNT] = { 0, 0, 0, 0 };
				biomeSystem.GetBiomeWeights(world_vertex_pos, biome_weights);
				chunk_data.biome_blendmap_layers[0].pixels[index] = uint8_t(biome_weights[0] * 255);
				chunk_data.biome_blendmap_layers[1].pixels[index] = uint8_t(biome_weights[1] * 255);
				chunk_data.biome_blendmap_layers[2].pixels[index] = uint8_t(biome_weights[2] * 255);
				chunk_data.biome_blendmap_layers[3].pixels[index] = uint8_t(biome_weights[3] * 255);

				mesh.vertex_positions[index] = XMFLOAT3(x, height, z);
				mesh.vertex_normals[index] = normal;
				XMStoreFloat4(&mesh.vertex_tangents[index], T);
				mesh.vertex_tangents[index].w = 1;
				const XMFLOAT2 uv = XMFLOAT2(
					x * chunk_scale_rcp * chunk_width_rcp + 0.5f,
					z * chunk_scale_rcp * chunk_width_rcp + 0.5f
				);
				mesh.vertex_uvset_0[index] = uv;

				float spline_factor = 0;
				if (!chunk_data.spline_blendmap_layers.empty())
				{
					for (auto& y : chunk_data.spline_blendmap_layers)
					{
						spline_factor += float(y.pixels[index]) / 255.0f;
					}
					spline_factor /= float(chunk_data.spline_blendmap_layers.size());
				}
				const float grass_noise_frequency = 0.1f;
				const float grass_noise = perlin_noise.compute(
					world_vertex_pos.x * grass_noise_frequency,
					world_vertex_pos.y * grass_noise_frequency,
					world_vertex_pos.z * grass_noise_frequency
				) * 0.5f + 0.5f;
				const float region_grass = std::pow(final_base * (1 - final_high), 8.0f) * grass_noise * (1 - saturate(spline_factor));
				if (region_grass > 0.1f)
				{
					grass_valid_vertex_count.fetch_add(1);
					grass.vertex_lengths[index] = region_grass;
				}
				else
				{
					grass.vertex_lengths[index] = 0;
				}
				chunk_data.heightmap_data[index] = uint16_t(inverse_lerp(bottomLevel, topLevel, height) * 65535);
			});
			wi::jobsystem::Wait(ctx);

			if (mesh_postprocess_callback)
			{
				if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Applying mesh postprocess callback for chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
				mesh_postprocess_callback(mesh);
			}

			object.SetCastShadow(slope_cast_shadow.load());
			mesh.SetDoubleSidedShadow(slope_cast_shadow.load());

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Creating render data for chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
			wi::jobsystem::Execute(ctx, [&](wi::jobsystem::JobArgs args) {
				mesh.CreateRenderData();
				chunk_data.sphere.center = mesh.aabb.getCenter();
				chunk_data.sphere.center.x += chunk_data.position.x;
				chunk_data.sphere.center.y += chunk_data.position.y;
				chunk_data.sphere.center.z += chunk_data.position.z;
				chunk_data.sphere.radius = mesh.aabb.getRadius();
				mesh.SetBVHEnabled(true);
			});

			if (grass_valid_vertex_count.load() > 0)
			{
				if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Initializing grass system for chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
				chunk_data.grass = std::move(grass);
				chunk_data.grass.meshID = chunk_data.entity;
				chunk_data.grass.strandCount = uint32_t(grass_valid_vertex_count.load() * 3 * chunk_scale * chunk_scale);
				chunk_data.grass.CreateFromMesh(mesh);
			}

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Creating region texture for chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
			CreateChunkRegionTexture(chunk_data);

			if (IsPhysicsEnabled())
			{
				if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Precomputing physics shape for chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
				RigidBodyPhysicsComponent& newrigidbody = mesh.precomputed_rigidbody_physics_shape;
				newrigidbody.shape = RigidBodyPhysicsComponent::HEIGHTFIELD;
				newrigidbody.mass = 0;
				newrigidbody.friction = 0.8f;
				wi::physics::CreateRigidBodyShape(newrigidbody, transform.scale_local, &mesh);
			}

			wi::jobsystem::Wait(ctx);
			generated_something = true;

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Completed base generation of chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");

			const int dist = std::max(std::abs(center_chunk.x - chunk.x), std::abs(center_chunk.z - chunk.z));

			if (dist <= grass_chunk_dist && IsGrassEnabled())
			{
				it = chunks.find(chunk);
				if (it != chunks.end() && it->second.entity != INVALID_ENTITY)
				{
					ChunkData& chunk_data = it->second;
					if (chunk_data.grass_entity == INVALID_ENTITY && chunk_data.grass.meshID != INVALID_ENTITY)
					{
						if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Adding grass patch to chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
						chunk_data.grass_entity = CreateEntity();
						wi::HairParticleSystem& grass = generator->scene.hairs.Create(chunk_data.grass_entity);
						grass = chunk_data.grass;
						chunk_data.grass_density_current = grass_density;
						grass.strandCount = uint32_t(grass.strandCount * chunk_data.grass_density_current);
						grass.CreateRenderData();
						generator->scene.materials.Create(chunk_data.grass_entity) = grass_material;
						generator->scene.transforms.Create(chunk_data.grass_entity);
						generator->scene.names.Create(chunk_data.grass_entity) = "grass";
						generator->scene.Component_Attach(chunk_data.grass_entity, chunk_data.entity, true);
						generated_something = true;
					}
				}
			}

			if (dist <= prop_generation)
			{
				it = chunks.find(chunk);
				if (it != chunks.end() && it->second.entity != INVALID_ENTITY)
				{
					ChunkData& chunk_data = it->second;
					if (prop_density > 0 && chunk_data.props_entity == INVALID_ENTITY && chunk_data.mesh_vertex_positions != nullptr)
					{
						if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Placing props in chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
						chunk_data.props_entity = CreateEntity();
						generator->scene.transforms.Create(chunk_data.props_entity);
						generator->scene.names.Create(chunk_data.props_entity) = "props";
						generator->scene.Component_Attach(chunk_data.props_entity, chunk_data.entity, true);
						chunk_data.prop_density_current = prop_density;
						wi::random::RNG rng(chunk.compute_hash());
						for (const auto& prop : props)
						{
							if (prop.data.empty())
								continue;
							const int gen_count = rng.next_int(
								int(std::floor(float(prop.min_count_per_chunk) * chunk_data.prop_density_current)),
								int(std::ceil(float(prop.max_count_per_chunk) * chunk_data.prop_density_current))
							);
							for (int i = 0; i < gen_count; ++i)
							{
								const uint32_t tri = rng.next_uint(0, chunk_indices().lods[0].indexCount / 3);
								const uint32_t ind0 = chunk_indices().indices[tri * 3 + 0];
								const uint32_t ind1 = chunk_indices().indices[tri * 3 + 1];
								const uint32_t ind2 = chunk_indices().indices[tri * 3 + 2];
								const XMFLOAT3& pos0 = chunk_data.mesh_vertex_positions[ind0];
								const XMFLOAT3& pos1 = chunk_data.mesh_vertex_positions[ind1];
								const XMFLOAT3& pos2 = chunk_data.mesh_vertex_positions[ind2];

								XMFLOAT4 region0 = wi::Color(chunk_data.blendmap_layers[0].pixels[ind0], chunk_data.blendmap_layers[1].pixels[ind0], chunk_data.blendmap_layers[2].pixels[ind0], chunk_data.blendmap_layers[3].pixels[ind0]);
								XMFLOAT4 region1 = wi::Color(chunk_data.blendmap_layers[0].pixels[ind1], chunk_data.blendmap_layers[1].pixels[ind1], chunk_data.blendmap_layers[2].pixels[ind1], chunk_data.blendmap_layers[3].pixels[ind1]);
								XMFLOAT4 region2 = wi::Color(chunk_data.blendmap_layers[0].pixels[ind2], chunk_data.blendmap_layers[1].pixels[ind2], chunk_data.blendmap_layers[2].pixels[ind2], chunk_data.blendmap_layers[3].pixels[ind2]);
								weight_norm(region0);
								weight_norm(region1);
								weight_norm(region2);

								float spline_factor0 = 0, spline_factor1 = 0, spline_factor2 = 0;
								if (!chunk_data.spline_blendmap_layers.empty())
								{
									for (auto& y : chunk_data.spline_blendmap_layers)
									{
										spline_factor0 += float(y.pixels[ind0]) / 255.0f;
										spline_factor1 += float(y.pixels[ind1]) / 255.0f;
										spline_factor2 += float(y.pixels[ind2]) / 255.0f;
									}
									const float rcp = 1.0f / float(chunk_data.spline_blendmap_layers.size());
									spline_factor0 *= rcp;
									spline_factor1 *= rcp;
									spline_factor2 *= rcp;
								}

								float f = rng.next_float();
								float g = rng.next_float();
								if (f + g > 1)
								{
									f = 1 - f;
									g = 1 - g;
								}
								const XMFLOAT3 vertex_pos = XMFLOAT3(
									pos0.x + f * (pos1.x - pos0.x) + g * (pos2.x - pos0.x),
									pos0.y + f * (pos1.y - pos0.y) + g * (pos2.y - pos0.y),
									pos0.z + f * (pos1.z - pos0.z) + g * (pos2.z - pos0.z)
								);
								const XMFLOAT4 region = XMFLOAT4(
									region0.x + f * (region1.x - region0.x) + g * (region2.x - region0.x),
									region0.y + f * (region1.y - region0.y) + g * (region2.y - region0.y),
									region0.z + f * (region1.z - region0.z) + g * (region2.z - region0.z),
									region0.w + f * (region1.w - region0.w) + g * (region2.w - region0.w)
								);
								const float spline_factor = spline_factor0 + f * (spline_factor1 - spline_factor0) + g * (spline_factor2 - spline_factor0);
								const float noise = std::pow(perlin_noise.compute((vertex_pos.x + chunk_data.position.x) * prop.noise_frequency, vertex_pos.y * prop.noise_frequency, (vertex_pos.z + chunk_data.position.z) * prop.noise_frequency) * 0.5f + 0.5f, prop.noise_power);
								const float chance = std::pow(((float*)&region)[prop.region], prop.region_power) * noise * (1 - saturate(spline_factor));
								if (chance > prop.threshold)
								{
									wi::Archive archive = wi::Archive(prop.data.data(), prop.data.size());
									EntitySerializer seri;
									Entity entity = generator->scene.Entity_Serialize(
										archive,
										seri,
										INVALID_ENTITY,
										wi::scene::Scene::EntitySerializeFlags::RECURSIVE |
										wi::scene::Scene::EntitySerializeFlags::KEEP_INTERNAL_ENTITY_REFERENCES
									);
									NameComponent* name = generator->scene.names.GetComponent(entity);
									if (name != nullptr)
									{
										name->name += std::to_string(i);
									}
									TransformComponent* transform = generator->scene.transforms.GetComponent(entity);
									if (transform == nullptr)
									{
										transform = &generator->scene.transforms.Create(entity);
									}
									transform->translation_local = vertex_pos;
									transform->translation_local.y += wi::math::Lerp(prop.min_y_offset, prop.max_y_offset, rng.next_float());
									const float scaling = wi::math::Lerp(prop.min_size, prop.max_size, rng.next_float());
									transform->Scale(XMFLOAT3(scaling, scaling, scaling));
									transform->RotateRollPitchYaw(XMFLOAT3(0, XM_2PI * rng.next_float(), 0));
									transform->SetDirty();
									transform->UpdateTransform();
									generator->scene.Component_Attach(entity, chunk_data.props_entity, true);
									generated_something = true;
								}
							}
						}
					}
				}
			}

			if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Finalized chunk (" + std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");

			if (generated_something && timer.elapsed_milliseconds() > generation_time_budget_milliseconds)
			{
				if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Time budget exceeded – cancelling further chunk generation this frame.");
				generator->cancelled.store(true);
			}
		};

		request_chunk(0, 0);
		if (generator->cancelled.load()) return;

		for (int growth = 0; growth < generation; ++growth)
		{
			const int side = 2 * (growth + 1);
			int x = -growth - 1;
			int z = -growth - 1;
			for (int i = 0; i < side; ++i)
			{
				request_chunk(x, z);
				if (generator->cancelled.load()) return;
				x++;
			}
			for (int i = 0; i < side; ++i)
			{
				request_chunk(x, z);
				if (generator->cancelled.load()) return;
				z++;
			}
			for (int i = 0; i < side; ++i)
			{
				request_chunk(x, z);
				if (generator->cancelled.load()) return;
				x--;
			}
			for (int i = 0; i < side; ++i)
			{
				request_chunk(x, z);
				if (generator->cancelled.load()) return;
				z--;
			}
		}
		if (!generator->cancelled.load() && !generated_something) {

		}
		if (g_isDebugEnabled) wi::backlog::post("[Terrain::Generation_Update] Terrain chunk generation cycle completed.");
	});
}




	void Terrain::Generation_Cancel()
	{
		if (generator == nullptr)
			return;
		generator->cancelled.store(true); // tell the generation thread that work must be stopped
		wi::jobsystem::Wait(generator->workload); // waits until generation thread exits
		generator->cancelled.store(false); // the next generation can run
	}

	void Terrain::CreateChunkRegionTexture(ChunkData& chunk_data)
	{
		GraphicsDevice* device = GetDevice();

		if (!chunk_data.heightmap.IsValid() && !chunk_data.heightmap_data.empty())
		{
			TextureDesc desc;
			desc.width = (uint32_t)chunk_width;
			desc.height = (uint32_t)chunk_width;
			desc.format = Format::R16_UNORM;
			desc.bind_flags = BindFlag::SHADER_RESOURCE;

			SubresourceData data;
			data.data_ptr = chunk_data.heightmap_data.data();
			data.row_pitch = chunk_width * sizeof(uint16_t);

			bool success = device->CreateTexture(&desc, &data, &chunk_data.heightmap);
			assert(success);
			device->SetName(&chunk_data.heightmap, "wi::terrain::ChunkData::heightmap");
		}

		const uint32_t required_layers = uint32_t(
			chunk_data.blendmap_layers.size() +
			chunk_data.blendmap_variant_layers.size() +
			chunk_data.biome_blendmap_layers.size() +
			chunk_data.spline_blendmap_layers.size()
		);
		if (!chunk_data.blendmap.IsValid() || chunk_data.blendmap.desc.array_size != required_layers)
		{
			TextureDesc desc;
			desc.width = (uint32_t)chunk_width;
			desc.height = (uint32_t)chunk_width;
			desc.array_size = required_layers;
			desc.format = Format::R8_UNORM;
			desc.bind_flags = BindFlag::SHADER_RESOURCE;

			wi::vector<SubresourceData> data(required_layers);
			size_t data_index = 0;

			// 1. Слои типов поверхности (base, slope, low, high)
			for (size_t i = 0; i < chunk_data.blendmap_layers.size(); ++i, ++data_index)
			{
				data[data_index].data_ptr = chunk_data.blendmap_layers[i].pixels.data();
				data[data_index].row_pitch = chunk_width * sizeof(uint8_t);
			}
			// 2.5 Слои вариантов (base_var, slope_var, low_var, high_var)
			for (size_t i = 0; i < chunk_data.blendmap_variant_layers.size(); ++i, ++data_index)
			{
				data[data_index].data_ptr = chunk_data.blendmap_variant_layers[i].pixels.data();
				data[data_index].row_pitch = chunk_width * sizeof(uint8_t);
			}
			// 2. Слои биомов (equatorial, tropical, temperate, polar)
			for (size_t i = 0; i < chunk_data.biome_blendmap_layers.size(); ++i, ++data_index)
			{
				data[data_index].data_ptr = chunk_data.biome_blendmap_layers[i].pixels.data();
				data[data_index].row_pitch = chunk_width * sizeof(uint8_t);
			}

			// 3. Слои сплайнов
			for (size_t i = 0; i < chunk_data.spline_blendmap_layers.size(); ++i, ++data_index)
			{
				data[data_index].data_ptr = chunk_data.spline_blendmap_layers[i].pixels.data();
				data[data_index].row_pitch = chunk_width * sizeof(uint8_t);
			}

			bool success = device->CreateTexture(&desc, data.data(), &chunk_data.blendmap);
			assert(success);
			device->SetName(&chunk_data.blendmap, "wi::terrain::ChunkData::blendmap");

		}
	}

	void Terrain::UpdateVirtualTexturesCPU()
	{
		wi::jobsystem::Wait(virtual_texture_ctx);
		virtual_texture_ctx.priority = wi::jobsystem::Priority::Low;

		GraphicsDevice* device = GetDevice();
		virtual_textures_in_use.clear();

		if (!sampler.IsValid())
		{
			SamplerDesc samplerDesc;
			samplerDesc.filter = Filter::ANISOTROPIC;
			samplerDesc.max_anisotropy = 4;
			// Note: using wrap mode by intention!
			//	Terrain itself doesn't need wrap mode, but decals will reuse the base material's sampler
			//	and decals can use wrapped textures (texmuladd)
			samplerDesc.address_u = TextureAddressMode::WRAP;
			samplerDesc.address_v = TextureAddressMode::WRAP;
			samplerDesc.address_w = TextureAddressMode::WRAP;
			bool success = device->CreateSampler(&samplerDesc, &sampler);
			assert(success);
		}

		for (auto& it : chunks)
		{
			const Chunk& chunk = it.first;
			ChunkData& chunk_data = it.second;
			const int dist = std::max(std::abs(center_chunk.x - chunk.x), std::abs(center_chunk.z - chunk.z));

			MaterialComponent* material = scene->materials.GetComponent(chunk_data.entity);
			if (material == nullptr)
				continue;

			material->sampler_descriptor = device->GetDescriptorIndex(&sampler);

			// This should have been created on generation thread, but if not (serialized), create it last minute:
			CreateChunkRegionTexture(chunk_data);

			if (!atlas.IsValid())
			{
				const uint32_t physical_width = 16384u;
				const uint32_t physical_height = 16384u;
				GPUBufferDesc tile_pool_desc;

				for (uint32_t map_type = 0; map_type < arraysize(atlas.maps); ++map_type)
				{
					TextureDesc desc;
					desc.width = physical_width;
					desc.height = physical_height;
					desc.misc_flags = ResourceMiscFlag::SPARSE;
					desc.bind_flags = BindFlag::SHADER_RESOURCE;
					desc.mip_levels = 1;
					desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;

					TextureDesc desc_raw_block = desc;
					desc_raw_block.width /= 4;
					desc_raw_block.height /= 4;
					desc_raw_block.bind_flags = BindFlag::UNORDERED_ACCESS;
					desc_raw_block.layout = ResourceState::UNORDERED_ACCESS;

					switch (map_type)
					{
					default:
					case MaterialComponent::BASECOLORMAP:
					case MaterialComponent::EMISSIVEMAP:
						desc.format = Format::BC1_UNORM_SRGB;
						desc_raw_block.format = Format::R32G32_UINT;
						break;
					case MaterialComponent::NORMALMAP:
						desc.format = Format::BC5_UNORM;
						desc_raw_block.format = Format::R32G32B32A32_UINT;
						desc.swizzle.r = ComponentSwizzle::R;
						desc.swizzle.g = ComponentSwizzle::G;
						desc.swizzle.b = ComponentSwizzle::ONE;
						desc.swizzle.a = ComponentSwizzle::ONE;
						break;
					case MaterialComponent::SURFACEMAP:
						desc.format = Format::BC3_UNORM;
						desc_raw_block.format = Format::R32G32B32A32_UINT;
						break;
					}

					bool success = device->CreateTexture(&desc, nullptr, &atlas.maps[map_type].texture);
					assert(success);
					device->SetName(&atlas.maps[map_type].texture, "VirtualTextureAtlas::texture");

					success = device->CreateTexture(&desc_raw_block, nullptr, &atlas.maps[map_type].texture_raw_block);
					assert(success);
					device->SetName(&atlas.maps[map_type].texture_raw_block, "VirtualTextureAtlas::texture_raw_block");

					assert(atlas.maps[map_type].texture.sparse_properties->total_tile_count == atlas.maps[map_type].texture_raw_block.sparse_properties->total_tile_count);
					assert(atlas.maps[map_type].texture.sparse_page_size == atlas.maps[map_type].texture_raw_block.sparse_page_size);

					tile_pool_desc.size += atlas.maps[map_type].texture.sparse_properties->total_tile_count * atlas.maps[map_type].texture.sparse_page_size;
					tile_pool_desc.alignment = std::max(tile_pool_desc.alignment, atlas.maps[map_type].texture.sparse_page_size);

					for (uint32_t i = 0; i < atlas.maps[map_type].texture_raw_block.desc.mip_levels; ++i)
					{
						int subresource_index = device->CreateSubresource(&atlas.maps[map_type].texture_raw_block, SubresourceType::UAV, 0, 1, i, 1);
						assert(subresource_index == i);
					}
				}

				tile_pool_desc.misc_flags = ResourceMiscFlag::SPARSE_TILE_POOL_TEXTURE_NON_RT_DS;
				bool success = device->CreateBuffer(&tile_pool_desc, nullptr, &atlas.tile_pool);
				assert(success);

				atlas.physical_tile_count_x = uint8_t(physical_width / SVT_TILE_SIZE_PADDED);
				atlas.physical_tile_count_y = uint8_t(physical_height / SVT_TILE_SIZE_PADDED);
				atlas.physical_tiles.resize(size_t(atlas.physical_tile_count_x) * size_t(atlas.physical_tile_count_y));

				uint64_t init_frames = 0;
				atlas.free_tiles.clear();
				atlas.free_tiles.reserve(atlas.physical_tile_count_x * atlas.physical_tile_count_y);
				for (uint8_t y = 0; y < atlas.physical_tile_count_y; ++y)
				{
					for (uint8_t x = 0; x < atlas.physical_tile_count_x; ++x)
					{
						VirtualTextureAtlas::Tile& tile = atlas.free_tiles.emplace_back();
						tile.x = x;
						tile.y = y;
						atlas.physical_tiles[x + y * atlas.physical_tile_count_x].free_frames = ++init_frames;
					}
				}

				uint32_t offset = 0;
				for (uint32_t map_type = 0; map_type < arraysize(atlas.maps); ++map_type)
				{
					// Sparse mapping for block compression aliasing:
					SparseUpdateCommand commands[2];
					commands[0].sparse_resource = &atlas.maps[map_type].texture;
					commands[0].tile_pool = &atlas.tile_pool;
					commands[0].num_resource_regions = 1;
					SparseResourceCoordinate coordinate;
					coordinate.x = 0;
					coordinate.y = 0;
					commands[0].coordinates = &coordinate;
					SparseRegionSize region;
					region.width = atlas.maps[map_type].texture.desc.width / atlas.maps[map_type].texture.sparse_properties->tile_width;
					region.height = atlas.maps[map_type].texture.desc.height / atlas.maps[map_type].texture.sparse_properties->tile_height;
					commands[0].sizes = &region;
					TileRangeFlags flags = {};
					commands[0].range_flags = &flags;
					commands[0].range_start_offsets = &offset;
					uint32_t count = atlas.maps[map_type].texture.sparse_properties->total_tile_count;
					commands[0].range_tile_counts = &count;
					commands[1] = commands[0];
					commands[1].sparse_resource = &atlas.maps[map_type].texture_raw_block;
					device->SparseUpdate(QUEUE_COMPUTE, commands, arraysize(commands));
					offset += count;
				}
			}

			if (chunk_data.vt == nullptr)
			{
				chunk_data.vt = std::make_shared<VirtualTexture>();
			}
			VirtualTexture& vt = *chunk_data.vt;

			const uint32_t min_resolution = SVT_TILE_SIZE;
			const uint32_t max_resolution = 65536u;
			const uint32_t required_resolution = dist < 2 ? max_resolution : min_resolution;
			//const uint32_t required_resolution = std::max(min_resolution, max_resolution >> std::min(7, std::max(0, dist - 1)));

			if (vt.resolution != required_resolution)
			{
				vt.init(atlas, required_resolution);

				for (uint32_t map_type = 0; map_type < arraysize(atlas.maps); ++map_type)
				{
					material->textures[map_type].resource.SetTexture(atlas.maps[map_type].texture);
					if (vt.residency != nullptr)
					{
						material->texMulAdd = XMFLOAT4(1, 1, 0, 0);
						material->textures[map_type].virtual_anisotropy = sampler.desc.max_anisotropy;
						material->textures[map_type].sparse_residencymap_descriptor = device->GetDescriptorIndex(&vt.residency->residencyMap, SubresourceType::SRV);
						if (map_type == 0)
						{
							// Only first texture slot will write feedback
							material->textures[map_type].sparse_feedbackmap_descriptor = device->GetDescriptorIndex(&vt.residency->feedbackMap, SubresourceType::UAV);
						}
						else
						{
							material->textures[map_type].sparse_feedbackmap_descriptor = -1;
						}
						material->textures[map_type].resource.SetTextureVirtual(atlas.tile_pool, vt.residency->residencyMap, vt.residency->feedbackMap);
					}
					else
					{
						// Simple chunks without residency only have 1 mapped tile, and no mips so they simply use a texMulAdd (todo)
						auto tile = vt.tiles.back();
						const float2 resolution_rcp = float2(
							1.0f / (float)atlas.maps[map_type].texture.desc.width,
							1.0f / (float)atlas.maps[map_type].texture.desc.height
						);
						if (map_type == 0)
						{
							material->texMulAdd.x = (float)SVT_TILE_SIZE * resolution_rcp.x;
							material->texMulAdd.y = (float)SVT_TILE_SIZE * resolution_rcp.y;
							material->texMulAdd.z = ((float)tile.x * (float)SVT_TILE_SIZE_PADDED + SVT_TILE_BORDER) * resolution_rcp.x;
							material->texMulAdd.w = ((float)tile.y * (float)SVT_TILE_SIZE_PADDED + SVT_TILE_BORDER) * resolution_rcp.y;
						}
						material->textures[map_type].sparse_residencymap_descriptor = -1;
						material->textures[map_type].sparse_feedbackmap_descriptor = -1;
						material->textures[map_type].resource.SetTextureVirtual(atlas.tile_pool, Texture(), Texture());
					}
					material->textures[map_type].lod_clamp = (float)vt.lod_count - 2;
				}
				vt.blendmap = chunk_data.blendmap;
			}

			virtual_textures_in_use.push_back(&vt);

			if (vt.residency == nullptr)
				continue;
		}

		wi::jobsystem::Execute(virtual_texture_ctx, [this](wi::jobsystem::JobArgs args) {

			// Update state of physical tiles:
			//	Potentially each physical tile is getting marked as unused here (free_frames > 0), unless GPU requested them to be resident
			for (auto& x : atlas.physical_tiles)
			{
				x.free_frames++;
			}

			// Process GPU allocation requests from last frame:
			//	GPU writes allocation requests by virtualTextureTileAllocateCS.hlsl compute shader
			for (VirtualTexture* vt : virtual_textures_in_use)
			{
				// Last two tiles (last non-packed and packed mips) always kept resident:
				if (vt->tiles.size() > 0)
				{
					atlas.request_residency(vt->tiles[vt->tiles.size() - 1]);
					if (vt->tiles.size() > 1)
					{
						atlas.request_residency(vt->tiles[vt->tiles.size() - 2]);
					}
				}
				if (vt->residency == nullptr)
					continue;

				const uint32_t width = vt->residency->feedbackMap.desc.width;
				const uint32_t height = vt->residency->feedbackMap.desc.height;

				// We must only access persistently mapped resources by CPU that the GPU is not using currently:
				vt->residency->cpu_resource_id = (vt->residency->cpu_resource_id + 1) % arraysize(vt->residency->allocationBuffer_CPU_readback);
				const bool data_available_CPU = vt->residency->data_available_CPU[vt->residency->cpu_resource_id]; // indicates whether any GPU data is readable at this point or not
				vt->residency->data_available_CPU[vt->residency->cpu_resource_id] = true;

				if (data_available_CPU)
				{
					uint32_t page_count = 0;
					uint32_t lod_offsets[10] = {};
					for (uint32_t i = 0; i < vt->lod_count; ++i)
					{
						const uint32_t l_width = std::max(1u, width >> i);
						const uint32_t l_height = std::max(1u, height >> i);
						lod_offsets[i] = page_count;
						page_count += l_width * l_height;
					}

					uint32_t allocation_count = *(const uint32_t*)vt->residency->allocationBuffer_CPU_readback[vt->residency->cpu_resource_id].mapped_data;
					allocation_count = std::min(uint32_t(vt->tiles.size() - 1), allocation_count);
					const uint32_t* allocation_requests = ((const uint32_t*)vt->residency->allocationBuffer_CPU_readback[vt->residency->cpu_resource_id].mapped_data) + 1; // +1 offset of the allocation counter
					for (uint32_t i = 0; i < allocation_count; ++i)
					{
						const uint32_t allocation_request = allocation_requests[i];
						const uint8_t x = (allocation_request >> 24u) & 0xFF;
						const uint8_t y = (allocation_request >> 16u) & 0xFF;
						const uint8_t lod = (allocation_request >> 8u) & 0xFF;
						if (lod >= vt->lod_count)
							continue;
						const uint32_t l_offset = lod_offsets[lod];
						const uint32_t l_width = std::max(1u, width >> lod);
						const uint32_t l_height = std::max(1u, height >> lod);
						const uint32_t l_index = l_offset + x + y * l_width;
						if (x >= l_width || y >= l_height)
							continue;

						VirtualTextureAtlas::Tile& tile = vt->tiles[l_index];
						if (!atlas.request_residency(tile))
						{
							// The request_residency returned false, meaning it is not resident, so it will need to be allocated
							//	Allocation can be made only after all GPU requests have been processed, because some of them will
							//	remain resident, and those occupied tiles shoudln't be given out right now
							VirtualTexture::AllocationRequest& request = vt->allocation_requests.emplace_back();
							request.x = x;
							request.y = y;
							request.lod = lod;
							request.tile_index = l_index;
						}
					}
				}
			}

			// Determine reusable tiles:
			//	After all GPU requests were processed, we can make the unused tiles available for allocations
			atlas.free_tiles.clear();
			for (uint8_t y = 0; y < atlas.physical_tile_count_y; ++y)
			{
				for (uint8_t x = 0; x < atlas.physical_tile_count_x; ++x)
				{
					if (atlas.physical_tiles[x + y * atlas.physical_tile_count_x].free_frames > 0)
					{
						VirtualTextureAtlas::Tile& tile = atlas.free_tiles.emplace_back();
						tile.x = x;
						tile.y = y;
					}
				}
			}
			// Sort them by unused frame counts, this will make them be given out in least recently used (LRU) order:
			std::sort(atlas.free_tiles.begin(), atlas.free_tiles.end(), [&](const VirtualTextureAtlas::Tile& a, const VirtualTextureAtlas::Tile& b) {
				return atlas.get_tile_frames(a) < atlas.get_tile_frames(b);
				});

			// Fulfill new allocation requests:
			for (VirtualTexture* vt : virtual_textures_in_use)
			{
				for (auto& alloc_request : vt->allocation_requests)
				{
					VirtualTextureAtlas::Tile& tile = vt->tiles[alloc_request.tile_index];
					if (atlas.allocate_tile(tile))
					{
						VirtualTexture::UpdateRequest& request = vt->update_requests.emplace_back();
						request.x = (uint16_t)alloc_request.x;
						request.y = (uint16_t)alloc_request.y;
						request.lod = (uint16_t)alloc_request.lod;
						request.tile_x = tile.x;
						request.tile_y = tile.y;
					}
				}
				vt->allocation_requests.clear();
			}

			for (VirtualTexture* vt : virtual_textures_in_use)
			{
				if (vt->residency == nullptr)
					continue;

				// Update page buffer for GPU:
				//	This must be after VirtualTextureAtlas::physical_tiles is no longer being updated
				uint16_t* page_buffer = (uint16_t*)vt->residency->pageBuffer_CPU_upload[vt->residency->cpu_resource_id].mapped_data;
				for (size_t i = 0; i < vt->tiles.size(); ++i)
				{
					if (!atlas.check_tile_resident(vt->tiles[i]))
					{
						vt->tiles[i] = {};
					}
					uint16_t page = vt->tiles[i];
					// force memcpy into uncached memory to avoid read stall by mistake:
					std::memcpy(page_buffer + i, &page, sizeof(page));
				}
			}
			});
	}

	void Terrain::UpdateVirtualTexturesGPU(CommandList cmd) const
	{
		wi::jobsystem::Wait(virtual_texture_ctx);
		GraphicsDevice* device = GetDevice();
		device->EventBegin("Terrain - UpdateVirtualTexturesGPU", cmd);
		auto range = wi::profiler::BeginRangeGPU("Terrain - UpdateVirtualTexturesGPU", cmd);

		device->EventBegin("Update Residency Maps", cmd);
		device->BindComputeShader(wi::renderer::GetShader(wi::enums::CSTYPE_VIRTUALTEXTURE_RESIDENCYUPDATE), cmd);
		for (const VirtualTexture* vt : virtual_textures_in_use)
		{
			if (vt->residency == nullptr)
				continue;
			VirtualTextureResidencyUpdateCB cb;
			cb.lodCount = vt->lod_count;
			cb.width = vt->residency->residencyMap.desc.width;
			cb.height = vt->residency->residencyMap.desc.height;
			cb.pageBufferRO = device->GetDescriptorIndex(&vt->residency->pageBuffer, SubresourceType::SRV);
			for (uint mip = 0; mip < arraysize(cb.residencyTextureRW_mips); ++mip)
			{
				if (mip < vt->lod_count)
				{
					cb.residencyTextureRW_mips[mip].x = device->GetDescriptorIndex(&vt->residency->residencyMap, SubresourceType::UAV, mip);
				}
				else
				{
					cb.residencyTextureRW_mips[mip].x = -1;
				}
			}
			device->BindDynamicConstantBuffer(cb, 0, cmd);

			device->Dispatch(
				(vt->residency->residencyMap.desc.width + 7u) / 8u,
				(vt->residency->residencyMap.desc.height + 7u) / 8u,
				1u,
				cmd
			);
		}
		device->EventEnd(cmd);

		device->EventBegin("Render Tile Regions", cmd);
		wi::renderer::BindCommonResources(cmd);
		for (const VirtualTexture* vt : virtual_textures_in_use)
		{
			if (vt->update_requests.empty())
				continue;
			for (uint32_t map_type = 0; map_type < arraysize(atlas.maps); map_type++)
			{
				TerrainVirtualTexturePush push = {};

				switch (map_type)
				{
				case MaterialComponent::BASECOLORMAP:
					device->BindComputeShader(wi::renderer::GetShader(wi::enums::CSTYPE_TERRAIN_VIRTUALTEXTURE_UPDATE_BASECOLORMAP), cmd);
					push.output_texture = device->GetDescriptorIndex(&atlas.maps[MaterialComponent::BASECOLORMAP].texture_raw_block, SubresourceType::UAV);
					break;
				case MaterialComponent::NORMALMAP:
					device->BindComputeShader(wi::renderer::GetShader(wi::enums::CSTYPE_TERRAIN_VIRTUALTEXTURE_UPDATE_NORMALMAP), cmd);
					push.output_texture = device->GetDescriptorIndex(&atlas.maps[MaterialComponent::NORMALMAP].texture_raw_block, SubresourceType::UAV);
					break;
				case MaterialComponent::SURFACEMAP:
					device->BindComputeShader(wi::renderer::GetShader(wi::enums::CSTYPE_TERRAIN_VIRTUALTEXTURE_UPDATE_SURFACEMAP), cmd);
					push.output_texture = device->GetDescriptorIndex(&atlas.maps[MaterialComponent::SURFACEMAP].texture_raw_block, SubresourceType::UAV);
					break;
				case MaterialComponent::EMISSIVEMAP:
					device->BindComputeShader(wi::renderer::GetShader(wi::enums::CSTYPE_TERRAIN_VIRTUALTEXTURE_UPDATE_EMISSIVEMAP), cmd);
					push.output_texture = device->GetDescriptorIndex(&atlas.maps[MaterialComponent::EMISSIVEMAP].texture_raw_block, SubresourceType::UAV);
					break;
				default:
					assert(0);
					break;
				}
				if (push.output_texture < 0)
					continue;

				push.blendmap_texture = device->GetDescriptorIndex(&vt->blendmap, SubresourceType::SRV);
				push.blendmap_layers = vt->blendmap.desc.array_size;
				if (push.blendmap_texture < 0)
					continue;

				// Теперь массив материалов: [16 базовых биом-материалов] + [N сплайн-материалов]
				const uint splineMaterialCount = (uint)splineMaterialEntities.size();
				const uint totalMaterialCount = TOTAL_MATERIAL_COUNT + splineMaterialCount;
				auto mem = device->AllocateGPU(sizeof(uint) * totalMaterialCount, cmd);

				// 1. Заполняем 16 базовых материалов биомов
				//    Порядок: [biome0_base, biome0_slope, biome0_low, biome0_high,
				//              biome1_base, biome1_slope, biome1_low, biome1_high, ...]
				for (uint i = 0; i < TOTAL_MATERIAL_COUNT; ++i)
				{
					if (i < materialEntities.size())
					{
						const Entity entity = materialEntities[i];
						const uint material_index = (uint)scene->materials.GetIndex(entity);
						std::memcpy((uint*)mem.data + i, &material_index, sizeof(uint));
					}
					else
					{
						// Fallback если материалов меньше 16
						uint fallback_index = 0;
						std::memcpy((uint*)mem.data + i, &fallback_index, sizeof(uint));
					}
				}

				// 2. Затем добавляем сплайн-материалы
				for (uint i = 0; i < splineMaterialCount; ++i)
				{
					const Entity entity = splineMaterialEntities[i];
					const uint material_index = (uint)scene->materials.GetIndex(entity);
					std::memcpy((uint*)mem.data + TOTAL_MATERIAL_COUNT + i, &material_index, sizeof(uint));
				}

				push.blendmap_buffer = device->GetDescriptorIndex(&mem.buffer, SubresourceType::SRV);
				if (push.blendmap_buffer < 0)
					continue;
				push.blendmap_buffer_offset = (uint)mem.offset;
				push.snow_factor = snow_factor; // PATCH SNOW FACTOR
				for (auto& request : vt->update_requests)
				{
					uint request_lod_resolution = std::max(1u, vt->resolution >> request.lod);
					const uint2 write_offset_original = uint2(
						request.tile_x * SVT_TILE_SIZE_PADDED / 4,
						request.tile_y * SVT_TILE_SIZE_PADDED / 4
					);
					push.offset = int2(
						int(request.x * SVT_TILE_SIZE) - int(SVT_TILE_BORDER),
						int(request.y * SVT_TILE_SIZE) - int(SVT_TILE_BORDER)
					);
					if (request_lod_resolution < SVT_TILE_SIZE)
					{
						// packed mips
						uint32_t tail_mip_idx = 0;
						while (request_lod_resolution >= 4u)
						{
							push.resolution_rcp = 1.0f / request_lod_resolution;
							push.write_offset = write_offset_original;
							push.write_offset.x += SVT_PACKED_MIP_OFFSETS[tail_mip_idx].x / 4;
							push.write_offset.y += SVT_PACKED_MIP_OFFSETS[tail_mip_idx].y / 4;
							push.write_size = (SVT_TILE_BORDER + request_lod_resolution + SVT_TILE_BORDER) / 4;
							device->PushConstants(&push, sizeof(push), cmd);
							device->Dispatch(
								(push.write_size + 7u) / 8u,
								(push.write_size + 7u) / 8u,
								1,
								cmd
							);
							request_lod_resolution /= 2u;
							tail_mip_idx++;
						}
					}
					else
					{
						push.resolution_rcp = 1.0f / request_lod_resolution;
						push.write_offset = write_offset_original;
						push.write_size = SVT_TILE_SIZE_PADDED / 4u;
						device->PushConstants(&push, sizeof(push), cmd);
						device->Dispatch(
							(push.write_size + 7u) / 8u,
							(push.write_size + 7u) / 8u,
							1,
							cmd
						);
					}
				}
			}
			vt->update_requests.clear();
		}
		device->Barrier(GPUBarrier::Memory(), cmd);
		device->EventEnd(cmd);

		wi::profiler::EndRange(range);
		device->EventEnd(cmd);
	}
	
	void Terrain::CopyVirtualTexturePageStatusGPU(CommandList cmd) const
	{
		wi::jobsystem::Wait(virtual_texture_ctx);
		GraphicsDevice* device = GetDevice();
		device->EventBegin("Terrain - CopyVirtualTexturePageStatusGPU", cmd);
		for (const VirtualTexture* vt : virtual_textures_in_use)
		{
			if (vt->residency == nullptr)
				continue;
			device->CopyResource(&vt->residency->pageBuffer, &vt->residency->pageBuffer_CPU_upload[vt->residency->cpu_resource_id], cmd);
		}
		device->EventEnd(cmd);

		if (chunk_buffer.IsValid())
		{
			device->EventBegin("Update chunk buffer", cmd);
			auto mem = device->AllocateGPU(chunk_buffer.desc.size, cmd);
			ShaderTerrainChunk* shader_chunks = (ShaderTerrainChunk*)mem.data;
			for (int y = -chunk_buffer_range; y <= chunk_buffer_range; ++y)
			{
				for (int x = -chunk_buffer_range; x <= chunk_buffer_range; ++x)
				{
					ShaderTerrainChunk shader_chunk;
					shader_chunk.init();

					auto chunk = center_chunk;
					chunk.x += x;
					chunk.z += y;
					auto it = chunks.find(chunk);
					if (it != chunks.end())
					{
						const auto& chunk_data = it->second;
						shader_chunk.heightmap = device->GetDescriptorIndex(&chunk_data.heightmap, SubresourceType::SRV);
						shader_chunk.materialID = (uint)scene->materials.GetIndex(chunk_data.entity);
					}

					const uint idx = (x + chunk_buffer_range) + (y + chunk_buffer_range) * (chunk_buffer_range * 2 + 1);
					std::memcpy(shader_chunks + idx, &shader_chunk, sizeof(shader_chunk));
				}
			}
			device->CopyBuffer(&chunk_buffer, 0, &mem.buffer, mem.offset, chunk_buffer.desc.size, cmd);
			device->EventEnd(cmd);
		}
	}

	void Terrain::AllocateVirtualTextureTileRequestsGPU(CommandList cmd) const
	{
		wi::jobsystem::Wait(virtual_texture_ctx);
		GraphicsDevice* device = GetDevice();

		device->EventBegin("Terrain - AllocateVirtualTextureTileRequestsGPU", cmd);

		{
			device->EventBegin("Tile Requests", cmd);
			device->BindComputeShader(wi::renderer::GetShader(wi::enums::CSTYPE_VIRTUALTEXTURE_TILEREQUESTS), cmd);
			for (const VirtualTexture* vt : virtual_textures_in_use)
			{
				if (vt->residency == nullptr)
					continue;
				VirtualTextureTileRequestsPush push;
				push.lodCount = vt->lod_count;
				push.width = vt->residency->feedbackMap.desc.width;
				push.height = vt->residency->feedbackMap.desc.height;
				push.feedbackTextureRW = device->GetDescriptorIndex(&vt->residency->feedbackMap, SubresourceType::UAV);
				push.requestBufferRW = device->GetDescriptorIndex(&vt->residency->requestBuffer, SubresourceType::UAV);
				device->PushConstants(&push, sizeof(push), cmd);

				device->Dispatch(
					(std::max(1u, vt->residency->feedbackMap.desc.width / 2) + 7u) / 8u,
					(std::max(1u, vt->residency->feedbackMap.desc.height / 2) + 7u) / 8u,
					1u,
					cmd
				);
			}
			device->EventEnd(cmd);
		}

		device->Barrier(GPUBarrier::Memory(), cmd);

		{
			device->EventBegin("Tile Allocation Requests", cmd);
			device->BindComputeShader(wi::renderer::GetShader(wi::enums::CSTYPE_VIRTUALTEXTURE_TILEALLOCATE), cmd);
			for (const VirtualTexture* vt : virtual_textures_in_use)
			{
				if (vt->residency == nullptr)
					continue;
				VirtualTextureTileAllocatePush push;
				push.threadCount = (uint)vt->tiles.size();
				push.lodCount = vt->lod_count;
				push.width = vt->residency->feedbackMap.desc.width;
				push.height = vt->residency->feedbackMap.desc.height;
				push.pageBufferRO = device->GetDescriptorIndex(&vt->residency->pageBuffer, SubresourceType::SRV);
				push.requestBufferRW = device->GetDescriptorIndex(&vt->residency->requestBuffer, SubresourceType::UAV);
				push.allocationBufferRW = device->GetDescriptorIndex(&vt->residency->allocationBuffer, SubresourceType::UAV);
				device->PushConstants(&push, sizeof(push), cmd);

				device->Dispatch(
					(push.threadCount + 63u) / 64u,
					1u,
					1u,
					cmd
				);
			}
			device->EventEnd(cmd);
		}

		device->EventEnd(cmd);
	}

	void Terrain::WritebackTileRequestsGPU(CommandList cmd) const
	{
		wi::jobsystem::Wait(virtual_texture_ctx);
		GraphicsDevice* device = GetDevice();

		device->EventBegin("Terrain - WritebackTileRequestsGPU", cmd);

		for (const VirtualTexture* vt : virtual_textures_in_use)
		{
			if (vt->residency == nullptr)
				continue;
			device->CopyResource(&vt->residency->allocationBuffer_CPU_readback[vt->residency->cpu_resource_id], &vt->residency->allocationBuffer, cmd);
			wi::renderer::PushBarrier(GPUBarrier::Buffer(&vt->residency->allocationBuffer, ResourceState::COPY_SRC, ResourceState::COPY_DST));
		}

		wi::renderer::FlushBarriers(cmd);

		device->EventEnd(cmd);

		device->EventBegin("Clear Metadata", cmd);
		for (const VirtualTexture* vt : virtual_textures_in_use)
		{
			if (vt->residency == nullptr)
				continue;

			// Note: instead of ClearUAV, we use copies from default initialized resources
			//	With this it can be put on the async copy queue
			//	Also, using the ClearUAV was having a very bad performance especially with DX12
			static wi::unordered_map<uint32_t, VirtualTextureAtlas::Residency> clear_residencies;
			VirtualTextureAtlas::Residency& clear = clear_residencies[vt->resolution];
			if (clear.resolution != vt->resolution)
			{
				clear.init(vt->resolution);
			}
			device->CopyResource(&vt->residency->feedbackMap, &clear.feedbackMap, cmd);
			device->CopyResource(&vt->residency->requestBuffer, &clear.requestBuffer, cmd);
			device->CopyResource(&vt->residency->allocationBuffer, &clear.allocationBuffer, cmd);

			wi::renderer::PushBarrier(GPUBarrier::Image(&vt->residency->residencyMap, ResourceState::COPY_DST, ResourceState::COPY_SRC));
		}
		wi::renderer::FlushBarriers(cmd);
		device->EventEnd(cmd);
	}

	ShaderTerrain Terrain::GetShaderTerrain() const
	{
		GraphicsDevice* device = GetDevice();

		ShaderTerrain shader_terrain;
		shader_terrain.init();

		auto it = chunks.find(center_chunk);
		if (it != chunks.end())
		{
			const auto& chunk_data = it->second;
			shader_terrain.chunk_size = chunk_half_width * 2 * chunk_scale;
			shader_terrain.center_chunk_pos.x = center_chunk.x * shader_terrain.chunk_size - shader_terrain.chunk_size * 0.5f;
			shader_terrain.center_chunk_pos.y = 0;
			shader_terrain.center_chunk_pos.z = center_chunk.z * shader_terrain.chunk_size - shader_terrain.chunk_size * 0.5f;
			shader_terrain.chunk_buffer = device->GetDescriptorIndex(&chunk_buffer, SubresourceType::SRV);
			shader_terrain.chunk_buffer_range = chunk_buffer_range;
			shader_terrain.min_height = bottomLevel;
			shader_terrain.max_height = topLevel;
			

		}

		return shader_terrain;
	}

	void Terrain::InvalidateProps()
	{
		for (auto it = chunks.begin(); it != chunks.end(); it++)
		{
			ChunkData& chunk_data = it->second;
			chunk_data.prop_density_current = 0;
		}
	}

	// MODIFY ========================================

// 	void Terrain::PreGenerateAllChunks()
// {
//     if (!use_heightmap_bounds)
//     {
//         wi::backlog::post("[Terrain::PreGenerateAllChunks] ERROR: Cannot pre-generate chunks without heightmap bounds!",
//             wi::backlog::LogLevel::Error);
//         return;
//     }
//     if (!cached_chunks_mode)
//     {
//         wi::backlog::post("[Terrain::PreGenerateAllChunks] WARNING: Called without cached_chunks_mode enabled!",
//             wi::backlog::LogLevel::Warning);
//         return;
//     }
//
//     if (!chunk_cache_ptr)
//     {
//         chunk_cache_ptr = std::make_shared<TerrainChunkCache>();
//     }
//
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] ===== STARTING FULL CHUNK PRE-GENERATION =====");
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] Heightmap bounds: [" +
//         std::to_string(heightmap_world_min.x) + ", " + std::to_string(heightmap_world_min.y) + "] to [" +
//         std::to_string(heightmap_world_max.x) + ", " + std::to_string(heightmap_world_max.y) + "]");
//
//     wi::Timer timer;
//
//     // Calculate chunk range based on heightmap bounds
//     const float chunk_world_size = (chunk_width - 1) * chunk_scale;
//     int min_chunk_x = static_cast<int>(std::floor(heightmap_world_min.x / chunk_world_size));
//     int max_chunk_x = static_cast<int>(std::ceil(heightmap_world_max.x / chunk_world_size));
//     int min_chunk_z = static_cast<int>(std::floor(heightmap_world_min.y / chunk_world_size));
//     int max_chunk_z = static_cast<int>(std::ceil(heightmap_world_max.y / chunk_world_size));
//
//     {
//         std::lock_guard<std::mutex> lock(chunk_cache_ptr->mutex);
//         chunk_cache_ptr->total_chunks = (max_chunk_x - min_chunk_x + 1) * (max_chunk_z - min_chunk_z + 1);
//         chunk_cache_ptr->chunks_generated = 0;
//         chunk_cache_ptr->generation_complete = false;
//     }
//
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] Chunk range: X[" +
//         std::to_string(min_chunk_x) + " to " + std::to_string(max_chunk_x) + "], Z[" +
//         std::to_string(min_chunk_z) + " to " + std::to_string(max_chunk_z) + "]");
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] Total chunks to generate: " +
//         std::to_string(chunk_cache_ptr->total_chunks));
//
//     // Ensure generation system is initialized
//     if (!IsGenerationStarted())
//     {
//         Generation_Restart();
//     }
//
//     // Save original center chunk position
//     Chunk original_center = center_chunk;
//
//     // Temporarily disable removal during generation
//     bool removal_was_enabled = IsRemovalEnabled();
//     SetRemovalEnabled(false);
//
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] Beginning generation...");
//     uint32_t processed_chunks = 0;
//     uint32_t skipped_chunks = 0;
//
//     // Generate all chunks sequentially
//     for (int chunk_z = min_chunk_z; chunk_z <= max_chunk_z; ++chunk_z)
//     {
//         for (int chunk_x = min_chunk_x; chunk_x <= max_chunk_x; ++chunk_x)
//         {
//             Chunk chunk;
//             chunk.x = chunk_x;
//             chunk.z = chunk_z;
//
//             // Check if chunk is within heightmap bounds
//             float chunkCenterX = float(chunk.x * (chunk_width - 1)) * chunk_scale;
//             float chunkCenterZ = float(chunk.z * (chunk_width - 1)) * chunk_scale;
//             float halfChunkSize = (chunk_width - 1) * chunk_scale * 0.5f;
//             float chunkMinX = chunkCenterX - halfChunkSize;
//             float chunkMaxX = chunkCenterX + halfChunkSize;
//             float chunkMinZ = chunkCenterZ - halfChunkSize;
//             float chunkMaxZ = chunkCenterZ + halfChunkSize;
//
//             if (chunkMaxX < heightmap_world_min.x || chunkMinX > heightmap_world_max.x ||
//                 chunkMaxZ < heightmap_world_min.y || chunkMinZ > heightmap_world_max.y)
//             {
//                 skipped_chunks++;
//                 continue;
//             }
//
//             // Check if already generated
//             if (chunk_cache_ptr->HasChunk(chunk))
//             {
//                 skipped_chunks++;
//                 continue;
//             }
//
//             // Set center to this chunk for generation
//             center_chunk = chunk;
//
//             // Generate with dummy camera
//             wi::scene::CameraComponent dummy_camera;
//             dummy_camera.Eye = XMFLOAT3(chunkCenterX, 100.0f, chunkCenterZ);
//             dummy_camera.At = XMFLOAT3(chunkCenterX, 0.0f, chunkCenterZ);
//             dummy_camera.Up = XMFLOAT3(0, 1, 0);
//             dummy_camera.UpdateCamera();
//
//             // Clear existing chunks before generation to prevent memory leaks
//             chunks.clear();
//
//             // Generate the chunk
//             Generation_Update(dummy_camera);
//
//             // Wait for generation to complete
//             while (wi::jobsystem::IsBusy(generator->workload))
//             {
//                 std::this_thread::sleep_for(std::chrono::milliseconds(1));
//             }
//
//             // Move to cache if generated
//             auto it = chunks.find(chunk);
//             if (it != chunks.end())
//             {
//                 chunk_cache_ptr->AddChunk(chunk, std::move(it->second));
//                 chunks.erase(it);
//                 processed_chunks++;
//
//                 // Log progress every 10 chunks
//                 if (processed_chunks % 10 == 0 || processed_chunks == chunk_cache_ptr->total_chunks - skipped_chunks)
//                 {
//                     wi::backlog::post("[Terrain::PreGenerateAllChunks] Progress: " +
//                         std::to_string(processed_chunks) + "/" +
//                         std::to_string(chunk_cache_ptr->total_chunks - skipped_chunks) +
//                         " (" + std::to_string(static_cast<int>((processed_chunks * 100.0f) /
//                         (chunk_cache_ptr->total_chunks - skipped_chunks))) + "%)");
//                 }
//             }
//             else
//             {
//                 wi::backlog::post("[Terrain::PreGenerateAllChunks] WARNING: Failed to generate chunk (" +
//                     std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")",
//                     wi::backlog::LogLevel::Warning);
//             }
//         }
//     }
//
//     // Restore original settings
//     center_chunk = original_center;
//     SetRemovalEnabled(removal_was_enabled);
//
//     {
//         std::lock_guard<std::mutex> lock(chunk_cache_ptr->mutex);
//         chunk_cache_ptr->generation_complete = true;
//     }
//
//     double elapsed = timer.elapsed_seconds();
//     size_t final_size = chunk_cache_ptr->GetCacheSize();
//
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] ===== GENERATION COMPLETE =====");
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] Generated " +
//         std::to_string(processed_chunks) + " chunks (" + std::to_string(skipped_chunks) + " skipped)");
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] Total chunks in cache: " + std::to_string(final_size));
//     wi::backlog::post("[Terrain::PreGenerateAllChunks] Time elapsed: " + std::to_string(elapsed) + " seconds");
//     if (processed_chunks > 0)
//     {
//         wi::backlog::post("[Terrain::PreGenerateAllChunks] Average: " +
//             std::to_string(elapsed / processed_chunks) + " seconds per chunk");
//     }
// }
// // void Terrain::PreGenerateAllChunks()
// // {
// //     if (!use_heightmap_bounds)
// //     {
// //         wi::backlog::post("[Terrain::PreGenerateAllChunks] ERROR: Cannot pre-generate chunks without heightmap bounds!",
// //             wi::backlog::LogLevel::Error);
// //         return;
// //     }
// //
// //     if (!cached_chunks_mode)
// //     {
// //         wi::backlog::post("[Terrain::PreGenerateAllChunks] WARNING: Called without fixed_heightmap_mode enabled!",
// //             wi::backlog::LogLevel::Warning);
// //         return;
// //     }
// //
// //     // Create cache if not exists
// //     if (!chunk_cache_ptr)
// //     {
// //         chunk_cache_ptr = std::make_shared<TerrainChunkCache>();
// //     }
// //
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] ===== STARTING FULL CHUNK PRE-GENERATION =====");
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Heightmap bounds: [" +
// //         std::to_string(heightmap_world_min.x) + ", " + std::to_string(heightmap_world_min.y) + "] to [" +
// //         std::to_string(heightmap_world_max.x) + ", " + std::to_string(heightmap_world_max.y) + "]");
// //
// //     wi::Timer timer;
// //
// //     // Calculate chunk range based on heightmap bounds
// //     const float chunk_world_size = (chunk_width - 1) * chunk_scale;
// //
// //     int min_chunk_x = static_cast<int>(std::floor(heightmap_world_min.x / chunk_world_size));
// //     int max_chunk_x = static_cast<int>(std::ceil(heightmap_world_max.x / chunk_world_size));
// //     int min_chunk_z = static_cast<int>(std::floor(heightmap_world_min.y / chunk_world_size));
// //     int max_chunk_z = static_cast<int>(std::ceil(heightmap_world_max.y / chunk_world_size));
// //
// //     {
// //         std::lock_guard<std::mutex> lock(chunk_cache_ptr->mutex);
// //         chunk_cache_ptr->total_chunks = (max_chunk_x - min_chunk_x + 1) * (max_chunk_z - min_chunk_z + 1);
// //         chunk_cache_ptr->chunks_generated = 0;
// //         chunk_cache_ptr->generation_complete = false;
// //     }
// //
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Chunk range: X[" +
// //         std::to_string(min_chunk_x) + " to " + std::to_string(max_chunk_x) + "], Z[" +
// //         std::to_string(min_chunk_z) + " to " + std::to_string(max_chunk_z) + "]");
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Total chunks to generate: " +
// //         std::to_string(chunk_cache_ptr->total_chunks));
// //
// //     // Ensure generation system is initialized
// //     if (!IsGenerationStarted())
// //     {
// //         Generation_Restart();
// //     }
// //
// //     // Generate all chunks in a spiral pattern from center
// //     int center_x = (min_chunk_x + max_chunk_x) / 2;
// //     int center_z = (min_chunk_z + max_chunk_z) / 2;
// //
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Center chunk: (" +
// //         std::to_string(center_x) + ", " + std::to_string(center_z) + ")");
// //
// //     // Set center chunk for generation system
// //     center_chunk.x = center_x;
// //     center_chunk.z = center_z;
// //
// //     int max_radius = std::max(
// //         std::max(std::abs(min_chunk_x - center_x), std::abs(max_chunk_x - center_x)),
// //         std::max(std::abs(min_chunk_z - center_z), std::abs(max_chunk_z - center_z))
// //     );
// //
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Max radius: " + std::to_string(max_radius));
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Beginning generation...");
// //
// //     // Temporarily disable removal during generation
// //     bool removal_was_enabled = IsRemovalEnabled();
// //     SetRemovalEnabled(false);
// //
// //     // Generate all chunks
// //     for (int radius = 0; radius <= max_radius; ++radius)
// //     {
// //         for (int dx = -radius; dx <= radius; ++dx)
// //         {
// //             for (int dz = -radius; dz <= radius; ++dz)
// //             {
// //                 if (std::abs(dx) != radius && std::abs(dz) != radius)
// //                     continue;
// //
// //                 Chunk chunk;
// //                 chunk.x = center_x + dx;
// //                 chunk.z = center_z + dz;
// //
// //                 // Check if chunk is within heightmap bounds
// //                 float chunkCenterX = float(chunk.x * (chunk_width - 1)) * chunk_scale;
// //                 float chunkCenterZ = float(chunk.z * (chunk_width - 1)) * chunk_scale;
// //                 float halfChunkSize = (chunk_width - 1) * chunk_scale * 0.5f;
// //                 float chunkMinX = chunkCenterX - halfChunkSize;
// //                 float chunkMaxX = chunkCenterX + halfChunkSize;
// //                 float chunkMinZ = chunkCenterZ - halfChunkSize;
// //                 float chunkMaxZ = chunkCenterZ + halfChunkSize;
// //
// //                 if (chunkMaxX < heightmap_world_min.x || chunkMinX > heightmap_world_max.x ||
// //                     chunkMaxZ < heightmap_world_min.y || chunkMinZ > heightmap_world_max.y)
// //                 {
// //                     continue;
// //                 }
// //
// //                 // Check if already generated
// //                 if (chunk_cache_ptr->HasChunk(chunk))
// //                     continue;
// //
// //                 // Temporarily set center to this chunk for generation
// //                 center_chunk = chunk;
// //
// //                 // Generate with dummy camera
// //                 wi::scene::CameraComponent dummy_camera;
// //                 dummy_camera.Eye = XMFLOAT3(chunkCenterX, 100.0f, chunkCenterZ);
// //                 dummy_camera.At = XMFLOAT3(chunkCenterX, 0.0f, chunkCenterZ);
// //                 dummy_camera.Up = XMFLOAT3(0, 1, 0);
// //                 dummy_camera.UpdateCamera();
// //
// //                 Generation_Update(dummy_camera);
// //
// //                 // Wait for generation
// //                 while (wi::jobsystem::IsBusy(generator->workload))
// //                 {
// //                     std::this_thread::sleep_for(std::chrono::milliseconds(1));
// //                 }
// //
// //                 // Move to cache
// //                 auto it = chunks.find(chunk);
// //                 if (it != chunks.end())
// //                 {
// //                     chunk_cache_ptr->AddChunk(chunk, std::move(it->second));
// //                     chunks.erase(it);
// //
// //
// //                         uint32_t progress = chunk_cache_ptr->chunks_generated;
// //                         if (progress % 10 == 0)
// //                         {
// //                             wi::backlog::post("[Terrain::PreGenerateAllChunks] Progress: " +
// //                                 std::to_string(progress) + "/" + std::to_string(chunk_cache_ptr->total_chunks) +
// //                                 " (" + std::to_string((progress * 100) / chunk_cache_ptr->total_chunks) + "%)");
// //                         }
// //
// //                 }
// //             }
// //         }
// //     }
// //
// //     SetRemovalEnabled(removal_was_enabled);
// //
// //     {
// //         std::lock_guard<std::mutex> lock(chunk_cache_ptr->mutex);
// //         chunk_cache_ptr->generation_complete = true;
// //     }
// //
// //     double elapsed = timer.elapsed_seconds();
// //     size_t final_size = chunk_cache_ptr->GetCacheSize();
// //
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] ===== GENERATION COMPLETE =====");
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Generated " +
// //         std::to_string(final_size) + " chunks in " +
// //         std::to_string(elapsed) + " seconds");
// //     wi::backlog::post("[Terrain::PreGenerateAllChunks] Average: " +
// //         std::to_string(elapsed / final_size) + " seconds per chunk");
// // }
// void Terrain::ShowChunk(const Chunk& chunk)
// {
//     if (!chunk_cache_ptr)
//         return;
//
//     ChunkData* cached_data = chunk_cache_ptr->GetChunk(chunk);
//     if (!cached_data)
//     {
//         // if (g_extendedDebugLoggingEnabled)
//         // {
//         //     wi::backlog::post("[Terrain::ShowChunk] WARNING: Chunk (" +
//         //         std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ") not found in cache!",
//         //         wi::backlog::LogLevel::Warning);
//         // }
//         return;
//     }
//
//     if (chunk_cache_ptr->IsActive(chunk))
//     {
//         // if (g_extendedDebugLoggingEnabled)
//         // {
//         //     wi::backlog::post("[Terrain::ShowChunk] Chunk already active");
//         // }
//         return;
//     }
//
//     if (cached_data->entity != INVALID_ENTITY)
//     {
//         ObjectComponent* object = scene->objects.GetComponent(cached_data->entity);
//         if (object != nullptr)
//         {
//             object->SetRenderable(true);
//         }
//
//         chunk_cache_ptr->SetActive(chunk, true);
//         chunks[chunk] = *cached_data;
//
//         // if (g_extendedDebugLoggingEnabled)
//         // {
//         //     wi::backlog::post("[Terrain::ShowChunk] Activated chunk (" +
//         //         std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
//         // }
//     }
// }
//
// void Terrain::HideChunk(const Chunk& chunk)
// {
//     if (!chunk_cache_ptr || !chunk_cache_ptr->IsActive(chunk))
//         return;
//
//     auto chunks_it = chunks.find(chunk);
//     if (chunks_it != chunks.end())
//     {
//         ChunkData& chunk_data = chunks_it->second;
//
//         if (chunk_data.entity != INVALID_ENTITY)
//         {
//             ObjectComponent* object = scene->objects.GetComponent(chunk_data.entity);
//             if (object != nullptr)
//             {
//                 object->SetRenderable(false);
//             }
//
//             if (chunk_data.grass_entity != INVALID_ENTITY)
//             {
//                 ObjectComponent* grass_obj = scene->objects.GetComponent(chunk_data.grass_entity);
//                 if (grass_obj != nullptr)
//                 {
//                     grass_obj->SetRenderable(false);
//                 }
//             }
//
//             if (chunk_data.props_entity != INVALID_ENTITY)
//             {
//                 ObjectComponent* props_obj = scene->objects.GetComponent(chunk_data.props_entity);
//                 if (props_obj != nullptr)
//                 {
//                     props_obj->SetRenderable(false);
//                 }
//             }
//         }
//
//         // Update cache
//         {
//             std::lock_guard<std::mutex> lock(chunk_cache_ptr->mutex);
//             chunk_cache_ptr->chunks[chunk] = chunk_data;
//         }
//
//         chunk_cache_ptr->SetActive(chunk, false);
//         chunks.erase(chunks_it);
//
//         // if (g_extendedDebugLoggingEnabled)
//         // {
//         //     wi::backlog::post("[Terrain::HideChunk] Deactivated chunk (" +
//         //         std::to_string(chunk.x) + ", " + std::to_string(chunk.z) + ")");
//         // }
//     }
// }
//
// bool Terrain::IsChunkActive(const Chunk& chunk) const
// {
//     if (!chunk_cache_ptr)
//         return false;
//     return chunk_cache_ptr->IsActive(chunk);
// }
//
// float Terrain::GetGenerationProgress() const
// {
//     if (!chunk_cache_ptr)
//         return 1.0f;
//     return chunk_cache_ptr->GetProgress();
// }
	//MODIFY ====================================
	void Terrain::Serialize(wi::Archive& archive, wi::ecs::EntitySerializer& seri)
{
	Generation_Cancel();

	ComponentLibrary& library = *seri.componentlibrary;
	const uint64_t terrain_version = seri.GetVersion();
	const uint64_t grass_version = seri.GetVersion("wi::scene::Scene::hairs");
	const uint64_t material_version = seri.GetVersion("wi::scene::Scene::materials");
	const uint64_t weather_version = seri.GetVersion("wi::scene::Scene::weathers");

	if (archive.IsReadMode())
	{
		wi::backlog::post("[Terrain::Serialize] Loading terrain data, version: " + std::to_string(terrain_version));

		archive >> _flags;
		archive >> lod_bias;
		if (terrain_version < 3)
		{
			float texlod;
			archive >> texlod;
		}
		archive >> generation;
		archive >> prop_generation;
		archive >> prop_density;
		archive >> grass_density;
		archive >> chunk_scale;
		archive >> seed;
		archive >> bottomLevel;
		archive >> topLevel;
		archive >> region1;
		archive >> region2;
		archive >> region3;

		archive >> center_chunk.x;
		archive >> center_chunk.z;

		if (terrain_version >= 1)
		{
			archive >> physics_generation;
		}
		if (terrain_version >= 2 && terrain_version < 3)
		{
			uint32_t target_texture_resolution;
			archive >> target_texture_resolution;
		}

		// Props
		size_t count = 0;
		archive >> count;
		props.resize(count);
		for (size_t i = 0; i < props.size(); ++i)
		{
			Prop& prop = props[i];
			if (terrain_version >= 1)
			{
				archive >> prop.data;
				if (!prop.data.empty())
				{
					Scene tmp_scene;
					wi::Archive tmp_archive = wi::Archive(prop.data.data(), prop.data.size());
					Entity entity = tmp_scene.Entity_Serialize(
						tmp_archive,
						seri,
						INVALID_ENTITY,
						wi::scene::Scene::EntitySerializeFlags::RECURSIVE |
						wi::scene::Scene::EntitySerializeFlags::KEEP_INTERNAL_ENTITY_REFERENCES
					);
					wi::Archive remapped_archive;
					remapped_archive.SetReadModeAndResetPos(false);
					tmp_scene.Entity_Serialize(
						remapped_archive,
						seri,
						entity,
						wi::scene::Scene::EntitySerializeFlags::RECURSIVE
					);
					remapped_archive.WriteData(prop.data);
				}
			}
			else
			{
				// Back compat
				std::string name;
				Entity mesh_entity;
				ObjectComponent object;
				archive >> name;
				SerializeEntity(archive, mesh_entity, seri);
				object.Serialize(archive, seri);
				Scene tmp_scene;
				Entity object_entity = CreateEntity();
				tmp_scene.names.Create(object_entity) = name;
				tmp_scene.objects.Create(object_entity) = object;
				tmp_scene.transforms.Create(object_entity);
				wi::Archive archive;
				EntitySerializer seri;
				tmp_scene.Entity_Serialize(
					archive,
					seri,
					object_entity,
					wi::scene::Scene::EntitySerializeFlags::RECURSIVE |
					wi::scene::Scene::EntitySerializeFlags::KEEP_INTERNAL_ENTITY_REFERENCES
				);
				archive.WriteData(prop.data);
			}
			archive >> prop.min_count_per_chunk;
			archive >> prop.max_count_per_chunk;
			archive >> prop.region;
			archive >> prop.region_power;
			archive >> prop.noise_frequency;
			archive >> prop.noise_power;
			archive >> prop.threshold;
			archive >> prop.min_size;
			archive >> prop.max_size;
			archive >> prop.min_y_offset;
			archive >> prop.max_y_offset;
		}

		// Chunks
		archive >> count;
		chunks.reserve(count);
		wi::backlog::post("[Terrain::Serialize] Loading " + std::to_string(count) + " chunks");

		for (size_t i = 0; i < count; ++i)
		{
			Chunk chunk;
			archive >> chunk.x;
			archive >> chunk.z;
			ChunkData& chunk_data = chunks[chunk];
			SerializeEntity(archive, chunk_data.entity, seri);
			SerializeEntity(archive, chunk_data.grass_entity, seri);
			SerializeEntity(archive, chunk_data.props_entity, seri);
			archive >> chunk_data.prop_density_current;

			seri.version = grass_version;
			chunk_data.grass.Serialize(archive, seri);
			seri.version = terrain_version;

			archive >> chunk_data.grass_density_current;

			if (terrain_version >= 7) // Новая версия с вариантами
			{
				size_t blendmapCount = 0;

				// Базовые слои
				archive >> blendmapCount;
				chunk_data.blendmap_layers.resize(blendmapCount);
				for (size_t j = 0; j < chunk_data.blendmap_layers.size(); ++j)
				{
					archive >> chunk_data.blendmap_layers[j].pixels;
				}

				// Слои вариантов
				archive >> blendmapCount;
				chunk_data.blendmap_variant_layers.resize(blendmapCount);
				for (size_t j = 0; j < chunk_data.blendmap_variant_layers.size(); ++j)
				{
					archive >> chunk_data.blendmap_variant_layers[j].pixels;
				}

				// Биомные слои
				archive >> blendmapCount;
				chunk_data.biome_blendmap_layers.resize(blendmapCount);
				for (size_t j = 0; j < chunk_data.biome_blendmap_layers.size(); ++j)
				{
					archive >> chunk_data.biome_blendmap_layers[j].pixels;
				}

				archive >> chunk_data.heightmap_data;
			}
			else if (terrain_version >= 5)
			{
				// Старая версия без вариантов
				size_t blendmapCount = 0;
				archive >> blendmapCount;
				chunk_data.blendmap_layers.resize(blendmapCount);
				for (size_t j = 0; j < chunk_data.blendmap_layers.size(); ++j)
				{
					archive >> chunk_data.blendmap_layers[j].pixels;
				}

				// Инициализируем пустые слои вариантов
				chunk_data.blendmap_variant_layers.resize(4);
				for (auto& layer : chunk_data.blendmap_variant_layers)
				{
					layer.pixels.resize(vertexCount, 0);
				}

				archive >> chunk_data.heightmap_data;
			}
			else
			{
				// Очень старая версия
				wi::vector<wi::Color> blendmap4;
				archive >> blendmap4;
				chunk_data.blendmap_layers.resize(4);
				for (size_t j = 0; j < 4; ++j)
				{
					chunk_data.blendmap_layers[j].pixels.resize(blendmap4.size());
				}
				for (size_t j = 0; j < blendmap4.size(); ++j)
				{
					chunk_data.blendmap_layers[0].pixels[j] = blendmap4[j].getR();
					chunk_data.blendmap_layers[1].pixels[j] = blendmap4[j].getG();
					chunk_data.blendmap_layers[2].pixels[j] = blendmap4[j].getB();
					chunk_data.blendmap_layers[3].pixels[j] = blendmap4[j].getA();
				}

				chunk_data.blendmap_variant_layers.resize(4);
				for (auto& layer : chunk_data.blendmap_variant_layers)
				{
					layer.pixels.resize(vertexCount, 0);
				}
			}

			archive >> chunk_data.sphere.center;
			archive >> chunk_data.sphere.radius;
			archive >> chunk_data.position;
		}

		// Modifiers
		archive >> count;
		modifiers.resize(count);
		for (size_t i = 0; i < modifiers.size(); ++i)
		{
			uint32_t value;
			archive >> value;
			Modifier::Type type = (Modifier::Type)value;

			switch (type)
			{
			default:
			case Modifier::Type::Perlin:
			{
				std::shared_ptr<PerlinModifier> modifier = std::make_shared<PerlinModifier>();
				modifiers[i] = modifier;
				archive >> modifier->octaves;
				archive >> modifier->seed;
				modifier->perlin_noise.Serialize(archive);
			}
			break;
			case Modifier::Type::Voronoi:
			{
				std::shared_ptr<VoronoiModifier> modifier = std::make_shared<VoronoiModifier>();
				modifiers[i] = modifier;
				archive >> modifier->fade;
				archive >> modifier->shape;
				archive >> modifier->falloff;
				archive >> modifier->perturbation;
				archive >> modifier->seed;
				modifier->perlin_noise.Serialize(archive);
			}
			break;
			case Modifier::Type::Heightmap:
			{
				std::shared_ptr<HeightmapModifier> modifier = std::make_shared<HeightmapModifier>();
				modifiers[i] = modifier;
				archive >> modifier->amount;
				archive >> modifier->data;
				archive >> modifier->width;
				archive >> modifier->height;
			}
			break;
			}

			Modifier* modifier = modifiers[i].get();
			archive >> value;
			modifier->blend = (Modifier::BlendMode)value;
			archive >> modifier->weight;
			archive >> modifier->frequency;
		}
	}
	else // WRITE MODE
	{
		wi::backlog::post("[Terrain::Serialize] Saving terrain data");

		archive << _flags;
		archive << lod_bias;
		if (terrain_version < 3)
		{
			float texlod = 1;
			archive << texlod;
		}
		archive << generation;
		archive << prop_generation;
		archive << prop_density;
		archive << grass_density;
		archive << chunk_scale;
		archive << seed;
		archive << bottomLevel;
		archive << topLevel;
		archive << region1;
		archive << region2;
		archive << region3;

		archive << center_chunk.x;
		archive << center_chunk.z;

		if (terrain_version >= 1)
		{
			archive << physics_generation;
		}
		if (terrain_version >= 2 && terrain_version < 3)
		{
			uint32_t target_texture_resolution = 1024;
			archive << target_texture_resolution;
		}

		// Props
		archive << props.size();
		for (size_t i = 0; i < props.size(); ++i)
		{
			Prop& prop = props[i];
			archive << prop.data;
			archive << prop.min_count_per_chunk;
			archive << prop.max_count_per_chunk;
			archive << prop.region;
			archive << prop.region_power;
			archive << prop.noise_frequency;
			archive << prop.noise_power;
			archive << prop.threshold;
			archive << prop.min_size;
			archive << prop.max_size;
			archive << prop.min_y_offset;
			archive << prop.max_y_offset;
		}

		// Chunks
		archive << chunks.size();


		for (auto& it : chunks)
		{
			const Chunk& chunk = it.first;
			archive << chunk.x;
			archive << chunk.z;
			ChunkData& chunk_data = it.second;
			SerializeEntity(archive, chunk_data.entity, seri);
			SerializeEntity(archive, chunk_data.grass_entity, seri);
			SerializeEntity(archive, chunk_data.props_entity, seri);
			archive << chunk_data.prop_density_current;

			seri.version = grass_version;
			chunk_data.grass.Serialize(archive, seri);
			seri.version = terrain_version;

			archive << chunk_data.grass_density_current;

			// Базовые слои
			archive << chunk_data.blendmap_layers.size();
			for (size_t i = 0; i < chunk_data.blendmap_layers.size(); ++i)
			{
				archive << chunk_data.blendmap_layers[i].pixels;
			}

			// Слои вариантов
			archive << chunk_data.blendmap_variant_layers.size();
			for (size_t i = 0; i < chunk_data.blendmap_variant_layers.size(); ++i)
			{
				archive << chunk_data.blendmap_variant_layers[i].pixels;
			}

			// Биомные слои
			archive << chunk_data.biome_blendmap_layers.size();
			for (size_t i = 0; i < chunk_data.biome_blendmap_layers.size(); ++i)
			{
				archive << chunk_data.biome_blendmap_layers[i].pixels;
			}

			archive << chunk_data.heightmap_data;
			archive << chunk_data.sphere.center;
			archive << chunk_data.sphere.radius;
			archive << chunk_data.position;
		}

		// Modifiers
		archive << modifiers.size();
		for (auto& modifier : modifiers)
		{
			archive << (uint32_t)modifier->type;
			switch (modifier->type)
			{
			default:
			case Modifier::Type::Perlin:
				archive << ((PerlinModifier*)modifier.get())->octaves;
				archive << ((PerlinModifier*)modifier.get())->seed;
				((PerlinModifier*)modifier.get())->perlin_noise.Serialize(archive);
				break;
			case Modifier::Type::Voronoi:
				archive << ((VoronoiModifier*)modifier.get())->fade;
				archive << ((VoronoiModifier*)modifier.get())->shape;
				archive << ((VoronoiModifier*)modifier.get())->falloff;
				archive << ((VoronoiModifier*)modifier.get())->perturbation;
				archive << ((VoronoiModifier*)modifier.get())->seed;
				((VoronoiModifier*)modifier.get())->perlin_noise.Serialize(archive);
				break;
			case Modifier::Type::Heightmap:
				archive << ((HeightmapModifier*)modifier.get())->amount;
				archive << ((HeightmapModifier*)modifier.get())->data;
				archive << ((HeightmapModifier*)modifier.get())->width;
				archive << ((HeightmapModifier*)modifier.get())->height;
				break;
			}

			archive << (uint32_t)modifier->blend;
			archive << modifier->weight;
			archive << modifier->frequency;
		}
	}

	// Materials
	if (terrain_version >= 5)
	{
		if (archive.IsReadMode())
		{
			SerializeEntity(archive, chunkGroupEntity, seri);
			size_t materialCount = 0;
			archive >> materialCount;
			materialEntities.resize(materialCount);
			for (size_t i = 0; i < materialEntities.size(); ++i)
			{
				SerializeEntity(archive, materialEntities[i], seri);
			}
			SerializeEntity(archive, grassEntity, seri);

			wi::backlog::post("[Terrain::Serialize] Loaded " + std::to_string(materialCount) + " material entities");
		}
		else
		{
			SerializeEntity(archive, chunkGroupEntity, seri);
			archive << materialEntities.size();
			for (size_t i = 0; i < materialEntities.size(); ++i)
			{
				SerializeEntity(archive, materialEntities[i], seri);
			}
			SerializeEntity(archive, grassEntity, seri);
		}
	}
	else if (terrain_version >= 4)
	{
		// Старые версии с меньшим количеством материалов
		SerializeEntity(archive, chunkGroupEntity, seri);
		if (archive.IsReadMode())
		{
			materialEntities.resize(MATERIAL_COUNT * BIOME_COUNT);
			for (size_t i = 0; i < std::min(size_t(4 * BIOME_COUNT), materialEntities.size()); ++i)
			{
				SerializeEntity(archive, materialEntities[i], seri);
			}
		}
		else
		{
			for (size_t i = 0; i < std::min(size_t(4 * BIOME_COUNT), materialEntities.size()); ++i)
			{
				SerializeEntity(archive, materialEntities[i], seri);
			}
		}
		SerializeEntity(archive, grassEntity, seri);
	}
	else
	{
		// Convert very old terrain
		seri.version = material_version;
		wi::scene::MaterialComponent materials_old[4];
		materials_old[0].Serialize(archive, seri);
		materials_old[1].Serialize(archive, seri);
		materials_old[2].Serialize(archive, seri);
		materials_old[3].Serialize(archive, seri);
		grass_material.Serialize(archive, seri);
		wi::jobsystem::Wait(seri.ctx);

		materialEntities.resize(MATERIAL_COUNT * BIOME_COUNT);
		for (size_t i = 0; i < materialEntities.size(); ++i)
		{
			materialEntities[i] = CreateEntity();
		}
		grassEntity = CreateEntity();

		ComponentManager<MaterialComponent>* scene_materials = library.Get<MaterialComponent>("wi::scene::Scene::materials");
		// Только базовые материалы из старой версии
		for (int biome = 0; biome < BIOME_COUNT; ++biome)
		{
			scene_materials->Create(materialEntities[biome * MATERIAL_COUNT + 0]) = materials_old[0];
			scene_materials->Create(materialEntities[biome * MATERIAL_COUNT + 2]) = materials_old[1];
			scene_materials->Create(materialEntities[biome * MATERIAL_COUNT + 4]) = materials_old[2];
			scene_materials->Create(materialEntities[biome * MATERIAL_COUNT + 6]) = materials_old[3];
		}
		scene_materials->Create(grassEntity) = grass_material;

		ComponentManager<NameComponent>* scene_names = library.Get<NameComponent>("wi::scene::Scene::names");
		for (size_t i = 0; i < materialEntities.size(); ++i)
		{
			std::string name;
			int biome_idx = i / MATERIAL_COUNT;
			int mat_type = i % MATERIAL_COUNT;
			const char* biome_name = BiomeSystem::GetBiomeName((BIOME_TYPE)biome_idx);

			switch (mat_type)
			{
			case MATERIAL_BASE: name = std::string(biome_name) + "_base"; break;
			case MATERIAL_BASE_VARIANT1: name = std::string(biome_name) + "_base_var"; break;
			case MATERIAL_SLOPE: name = std::string(biome_name) + "_slope"; break;
			case MATERIAL_SLOPE_VARIANT1: name = std::string(biome_name) + "_slope_var"; break;
			case MATERIAL_LOW_ALTITUDE: name = std::string(biome_name) + "_low"; break;
			case MATERIAL_LOW_VARIANT1: name = std::string(biome_name) + "_low_var"; break;
			case MATERIAL_HIGH_ALTITUDE: name = std::string(biome_name) + "_high"; break;
			case MATERIAL_HIGH_VARIANT1: name = std::string(biome_name) + "_high_var"; break;
			default: name = std::string(biome_name) + "_unknown"; break;
			}
			scene_names->Create(materialEntities[i]).name = name;
		}
		scene_names->Create(grassEntity).name = "grass";
	}

	seri.version = weather_version;
	weather.Serialize(archive, seri);

	if (terrain_version < 4)
	{
		seri.version = grass_version;
		grass_properties.Serialize(archive, seri);
		seri.version = terrain_version;

		ComponentManager<wi::HairParticleSystem>* scene_hairs = library.Get<wi::HairParticleSystem>("wi::scene::Scene::hairs");
		scene_hairs->Create(grassEntity) = grass_properties;
	}

	perlin_noise.Serialize(archive);

	if (terrain_version >= 6)
	{
		biomeSystem.Serialize(archive);
	}
	else if (archive.IsReadMode())
	{
		biomeSystem.biome_band_width = 1000.0f;
		biomeSystem.transition_width = 0.1f;
	}

	// Сериализация NoiseGenerator (новая версия 7+)
	if (terrain_version >= 7)
	{
		noiseGenerator.Serialize(archive);
	}
	else if (archive.IsReadMode())
	{
		// Инициализация по умолчанию для старых версий
		noiseGenerator = NoiseGenerator();
		wi::backlog::post("[Terrain::Serialize] Initialized default noise generator for old terrain version");
	}

	wi::backlog::post("[Terrain::Serialize] Terrain serialization complete");
}
	// ORIGINAL ====================================
	// void Terrain::Serialize(wi::Archive& archive, wi::ecs::EntitySerializer& seri)
	// {
	// 	Generation_Cancel();
	//
	// 	// Note: separate component types serialized within terrain must NOT use the version of the terrain, but their own!
	// 	ComponentLibrary& library = *seri.componentlibrary;
	// 	const uint64_t terrain_version = seri.GetVersion();
	// 	const uint64_t grass_version = seri.GetVersion("wi::scene::Scene::hairs");
	// 	const uint64_t material_version = seri.GetVersion("wi::scene::Scene::materials");
	// 	const uint64_t weather_version = seri.GetVersion("wi::scene::Scene::weathers");
	//
	// 	if (archive.IsReadMode())
	// 	{
	// 		archive >> _flags;
	// 		archive >> lod_bias;
	// 		if (terrain_version < 3)
	// 		{
	// 			float texlod;
	// 			archive >> texlod;
	// 		}
	// 		archive >> generation;
	// 		archive >> prop_generation;
	// 		archive >> prop_density;
	// 		archive >> grass_density;
	// 		archive >> chunk_scale;
	// 		archive >> seed;
	// 		archive >> bottomLevel;
	// 		archive >> topLevel;
	// 		archive >> region1;
	// 		archive >> region2;
	// 		archive >> region3;
	//
	// 		archive >> center_chunk.x;
	// 		archive >> center_chunk.z;
	//
	// 		if (terrain_version >= 1)
	// 		{
	// 			archive >> physics_generation;
	// 		}
	// 		if (terrain_version >= 2 && terrain_version < 3)
	// 		{
	// 			uint32_t target_texture_resolution;
	// 			archive >> target_texture_resolution;
	// 		}
	//
	// 		size_t count = 0;
	// 		archive >> count;
	// 		props.resize(count);
	// 		for (size_t i = 0; i < props.size(); ++i)
	// 		{
	// 			Prop& prop = props[i];
	// 			if (terrain_version >= 1)
	// 			{
	// 				archive >> prop.data;
	//
	// 				if (!prop.data.empty())
	// 				{
	// 					// Serialize the prop data in read mode and remap internal entity references:
	// 					Scene tmp_scene;
	// 					wi::Archive tmp_archive = wi::Archive(prop.data.data(), prop.data.size());
	// 					Entity entity = tmp_scene.Entity_Serialize(
	// 						tmp_archive,
	// 						seri,
	// 						INVALID_ENTITY,
	// 						wi::scene::Scene::EntitySerializeFlags::RECURSIVE
	// 					);
	//
	// 					// Serialize again with the remapped references:
	// 					wi::Archive remapped_archive;
	// 					remapped_archive.SetReadModeAndResetPos(false);
	// 					tmp_scene.Entity_Serialize(
	// 						remapped_archive,
	// 						seri,
	// 						entity,
	// 						wi::scene::Scene::EntitySerializeFlags::RECURSIVE
	// 					);
	//
	// 					// Replace original data with remapped references for current session:
	// 					remapped_archive.WriteData(prop.data);
	// 				}
	// 			}
	// 			else
	// 			{
	// 				// Back compat reading of terrain version 0:
	// 				std::string name;
	// 				Entity mesh_entity;
	// 				ObjectComponent object;
	// 				archive >> name;
	// 				SerializeEntity(archive, mesh_entity, seri);
	// 				object.Serialize(archive, seri);
	// 				Scene tmp_scene;
	// 				Entity object_entity = CreateEntity();
	// 				tmp_scene.names.Create(object_entity) = name;
	// 				tmp_scene.objects.Create(object_entity) = object;
	// 				tmp_scene.transforms.Create(object_entity);
	// 				wi::Archive archive;
	// 				EntitySerializer seri;
	// 				tmp_scene.Entity_Serialize(
	// 					archive,
	// 					seri,
	// 					object_entity,
	// 					wi::scene::Scene::EntitySerializeFlags::RECURSIVE | wi::scene::Scene::EntitySerializeFlags::KEEP_INTERNAL_ENTITY_REFERENCES
	// 				);
	// 				archive.WriteData(prop.data);
	// 			}
	// 			archive >> prop.min_count_per_chunk;
	// 			archive >> prop.max_count_per_chunk;
	// 			archive >> prop.region;
	// 			archive >> prop.region_power;
	// 			archive >> prop.noise_frequency;
	// 			archive >> prop.noise_power;
	// 			archive >> prop.threshold;
	// 			archive >> prop.min_size;
	// 			archive >> prop.max_size;
	// 			archive >> prop.min_y_offset;
	// 			archive >> prop.max_y_offset;
	// 		}
	//
	// 		archive >> count;
	// 		chunks.reserve(count);
	// 		for (size_t i = 0; i < count; ++i)
	// 		{
	// 			Chunk chunk;
	// 			archive >> chunk.x;
	// 			archive >> chunk.z;
	// 			ChunkData& chunk_data = chunks[chunk];
	// 			SerializeEntity(archive, chunk_data.entity, seri);
	// 			SerializeEntity(archive, chunk_data.grass_entity, seri);
	// 			SerializeEntity(archive, chunk_data.props_entity, seri);
	// 			archive >> chunk_data.prop_density_current;
	//
	// 			seri.version = grass_version;
	// 			chunk_data.grass.Serialize(archive, seri);
	// 			seri.version = terrain_version;
	//
	// 			archive >> chunk_data.grass_density_current;
	// 			if (terrain_version >= 5)
	// 			{
	// 				size_t blendmapCount = 0;
	// 				archive >> blendmapCount;
	// 				chunk_data.blendmap_layers.resize(blendmapCount);
	// 				for (size_t i = 0; i < chunk_data.blendmap_layers.size(); ++i)
	// 				{
	// 					archive >> chunk_data.blendmap_layers[i].pixels;
	// 				}
	// 				archive >> chunk_data.heightmap_data;
	// 			}
	// 			else
	// 			{
	// 				wi::vector<wi::Color> blendmap4;
	// 				archive >> blendmap4;
	// 				chunk_data.blendmap_layers.resize(4);
	// 				for (size_t i = 0; i < 4; ++i)
	// 				{
	// 					chunk_data.blendmap_layers[i].pixels.resize(blendmap4.size());
	// 				}
	// 				for (size_t i = 0; i < blendmap4.size(); ++i)
	// 				{
	// 					chunk_data.blendmap_layers[0].pixels[i] = blendmap4[i].getR();
	// 					chunk_data.blendmap_layers[1].pixels[i] = blendmap4[i].getG();
	// 					chunk_data.blendmap_layers[2].pixels[i] = blendmap4[i].getB();
	// 					chunk_data.blendmap_layers[3].pixels[i] = blendmap4[i].getA();
	// 				}
	// 			}
	// 			archive >> chunk_data.sphere.center;
	// 			archive >> chunk_data.sphere.radius;
	// 			archive >> chunk_data.position;
	// 		}
	//
	// 		archive >> count;
	// 		modifiers.resize(count);
	// 		for (size_t i = 0; i < modifiers.size(); ++i)
	// 		{
	// 			uint32_t value;
	// 			archive >> value;
	// 			Modifier::Type type = (Modifier::Type)value;
	//
	// 			switch (type)
	// 			{
	// 			default:
	// 			case Modifier::Type::Perlin:
	// 			{
	// 				std::shared_ptr<PerlinModifier> modifier = std::make_shared<PerlinModifier>();
	// 				modifiers[i] = modifier;
	// 				archive >> modifier->octaves;
	// 				archive >> modifier->seed;
	// 				modifier->perlin_noise.Serialize(archive);
	// 			}
	// 			break;
	// 			case Modifier::Type::Voronoi:
	// 			{
	// 				std::shared_ptr<VoronoiModifier> modifier = std::make_shared<VoronoiModifier>();
	// 				modifiers[i] = modifier;
	// 				archive >> modifier->fade;
	// 				archive >> modifier->shape;
	// 				archive >> modifier->falloff;
	// 				archive >> modifier->perturbation;
	// 				archive >> modifier->seed;
	// 				modifier->perlin_noise.Serialize(archive);
	// 			}
	// 			break;
	// 			case Modifier::Type::Heightmap:
	// 			{
	// 				std::shared_ptr<HeightmapModifier> modifier = std::make_shared<HeightmapModifier>();
	// 				modifiers[i] = modifier;
	// 				archive >> modifier->amount;
	// 				archive >> modifier->data;
	// 				archive >> modifier->width;
	// 				archive >> modifier->height;
	// 			}
	// 			break;
	// 			}
	//
	// 			Modifier* modifier = modifiers[i].get();
	// 			archive >> value;
	// 			modifier->blend = (Modifier::BlendMode)value;
	// 			archive >> modifier->weight;
	// 			archive >> modifier->frequency;
	// 		}
	//
	// 	}
	// 	else
	// 	{
	// 		archive << _flags;
	// 		archive << lod_bias;
	// 		if (terrain_version < 3)
	// 		{
	// 			float texlod = 1;
	// 			archive << texlod;
	// 		}
	// 		archive << generation;
	// 		archive << prop_generation;
	// 		archive << prop_density;
	// 		archive << grass_density;
	// 		archive << chunk_scale;
	// 		archive << seed;
	// 		archive << bottomLevel;
	// 		archive << topLevel;
	// 		archive << region1;
	// 		archive << region2;
	// 		archive << region3;
	//
	// 		archive << center_chunk.x;
	// 		archive << center_chunk.z;
	//
	// 		if (terrain_version >= 1)
	// 		{
	// 			archive << physics_generation;
	// 		}
	// 		if (terrain_version >= 2 && terrain_version < 3)
	// 		{
	// 			uint32_t target_texture_resolution = 1024;
	// 			archive << target_texture_resolution;
	// 		}
	//
	// 		archive << props.size();
	// 		for (size_t i = 0; i < props.size(); ++i)
	// 		{
	// 			Prop& prop = props[i];
	// 			archive << prop.data;
	// 			archive << prop.min_count_per_chunk;
	// 			archive << prop.max_count_per_chunk;
	// 			archive << prop.region;
	// 			archive << prop.region_power;
	// 			archive << prop.noise_frequency;
	// 			archive << prop.noise_power;
	// 			archive << prop.threshold;
	// 			archive << prop.min_size;
	// 			archive << prop.max_size;
	// 			archive << prop.min_y_offset;
	// 			archive << prop.max_y_offset;
	// 		}
	//
	// 		archive << chunks.size();
	// 		for (auto& it : chunks)
	// 		{
	// 			const Chunk& chunk = it.first;
	// 			archive << chunk.x;
	// 			archive << chunk.z;
	// 			ChunkData& chunk_data = it.second;
	// 			SerializeEntity(archive, chunk_data.entity, seri);
	// 			SerializeEntity(archive, chunk_data.grass_entity, seri);
	// 			SerializeEntity(archive, chunk_data.props_entity, seri);
	// 			archive << chunk_data.prop_density_current;
	//
	// 			seri.version = grass_version;
	// 			chunk_data.grass.Serialize(archive, seri);
	// 			seri.version = terrain_version;
	//
	// 			archive << chunk_data.grass_density_current;
	// 			archive << chunk_data.blendmap_layers.size();
	// 			for (size_t i = 0; i < chunk_data.blendmap_layers.size(); ++i)
	// 			{
	// 				archive << chunk_data.blendmap_layers[i].pixels;
	// 			}
	// 			archive << chunk_data.heightmap_data;
	// 			archive << chunk_data.sphere.center;
	// 			archive << chunk_data.sphere.radius;
	// 			archive << chunk_data.position;
	// 		}
	//
	// 		archive << modifiers.size();
	// 		for (auto& modifier : modifiers)
	// 		{
	// 			archive << (uint32_t)modifier->type;
	// 			switch (modifier->type)
	// 			{
	// 			default:
	// 			case Modifier::Type::Perlin:
	// 				archive << ((PerlinModifier*)modifier.get())->octaves;
	// 				archive << ((PerlinModifier*)modifier.get())->seed;
	// 				((PerlinModifier*)modifier.get())->perlin_noise.Serialize(archive);
	// 				break;
	// 			case Modifier::Type::Voronoi:
	// 				archive << ((VoronoiModifier*)modifier.get())->fade;
	// 				archive << ((VoronoiModifier*)modifier.get())->shape;
	// 				archive << ((VoronoiModifier*)modifier.get())->falloff;
	// 				archive << ((VoronoiModifier*)modifier.get())->perturbation;
	// 				archive << ((VoronoiModifier*)modifier.get())->seed;
	// 				((VoronoiModifier*)modifier.get())->perlin_noise.Serialize(archive);
	// 				break;
	// 			case Modifier::Type::Heightmap:
	// 				archive << ((HeightmapModifier*)modifier.get())->amount;
	// 				archive << ((HeightmapModifier*)modifier.get())->data;
	// 				archive << ((HeightmapModifier*)modifier.get())->width;
	// 				archive << ((HeightmapModifier*)modifier.get())->height;
	// 				break;
	// 			}
	//
	// 			archive << (uint32_t)modifier->blend;
	// 			archive << modifier->weight;
	// 			archive << modifier->frequency;
	// 		}
	// 	}
	//
	// 	// Caution: seri.version changes must be handled carefully!
	//
	// 	if (terrain_version >= 5)
	// 	{
	// 		if (archive.IsReadMode())
	// 		{
	// 			SerializeEntity(archive, chunkGroupEntity, seri);
	// 			size_t materialCount = 0;
	// 			archive >> materialCount;
	// 			materialEntities.resize(materialCount);
	// 			for (size_t i = 0; i < materialEntities.size(); ++i)
	// 			{
	// 				SerializeEntity(archive, materialEntities[i], seri);
	// 			}
	// 			SerializeEntity(archive, grassEntity, seri);
	// 		}
	// 		else
	// 		{
	// 			SerializeEntity(archive, chunkGroupEntity, seri);
	// 			archive << materialEntities.size();
	// 			for (size_t i = 0; i < materialEntities.size(); ++i)
	// 			{
	// 				SerializeEntity(archive, materialEntities[i], seri);
	// 			}
	// 			SerializeEntity(archive, grassEntity, seri);
	// 		}
	// 	}
	// 	else if (terrain_version >= 4)
	// 	{
	// 		SerializeEntity(archive, chunkGroupEntity, seri);
	// 		for (size_t i = 0; i < MATERIAL_COUNT; ++i)
	// 		{
	// 			SerializeEntity(archive, materialEntities[i], seri);
	// 		}
	// 		SerializeEntity(archive, grassEntity, seri);
	// 	}
	// 	else
	// 	{
	// 		// Convert terrain version below 4 to newer version:
	// 		seri.version = material_version;
	// 		wi::scene::MaterialComponent materials[MATERIAL_COUNT];
	// 		materials[MATERIAL_BASE].Serialize(archive, seri);
	// 		materials[MATERIAL_SLOPE].Serialize(archive, seri);
	// 		materials[MATERIAL_LOW_ALTITUDE].Serialize(archive, seri);
	// 		materials[MATERIAL_HIGH_ALTITUDE].Serialize(archive, seri);
	// 		grass_material.Serialize(archive, seri);
	// 		wi::jobsystem::Wait(seri.ctx); // wait for material CreateRenderData() that was asynchronously launched in Serialize()!
	//
	// 		materialEntities[MATERIAL_BASE] = CreateEntity();
	// 		materialEntities[MATERIAL_SLOPE] = CreateEntity();
	// 		materialEntities[MATERIAL_LOW_ALTITUDE] = CreateEntity();
	// 		materialEntities[MATERIAL_HIGH_ALTITUDE] = CreateEntity();
	// 		grassEntity = CreateEntity();
	//
	// 		ComponentManager<MaterialComponent>* scene_materials = library.Get<MaterialComponent>("wi::scene::Scene::materials");
	// 		scene_materials->Create(materialEntities[MATERIAL_BASE]) = materials[MATERIAL_BASE];
	// 		scene_materials->Create(materialEntities[MATERIAL_SLOPE]) = materials[MATERIAL_SLOPE];
	// 		scene_materials->Create(materialEntities[MATERIAL_LOW_ALTITUDE]) = materials[MATERIAL_LOW_ALTITUDE];
	// 		scene_materials->Create(materialEntities[MATERIAL_HIGH_ALTITUDE]) = materials[MATERIAL_HIGH_ALTITUDE];
	// 		scene_materials->Create(grassEntity) = grass_material;
	//
	// 		ComponentManager<NameComponent>* scene_names = library.Get<NameComponent>("wi::scene::Scene::names");
	// 		scene_names->Create(materialEntities[MATERIAL_BASE]).name = "material_base";
	// 		scene_names->Create(materialEntities[MATERIAL_SLOPE]).name = "material_slope";
	// 		scene_names->Create(materialEntities[MATERIAL_LOW_ALTITUDE]).name = "material_low_altitude";
	// 		scene_names->Create(materialEntities[MATERIAL_HIGH_ALTITUDE]).name = "material_high_altitude";
	// 		scene_names->Create(grassEntity).name = "grass";
	// 	}
	//
	// 	seri.version = weather_version;
	// 	weather.Serialize(archive, seri);
	//
	// 	if (terrain_version < 4)
	// 	{
	// 		seri.version = grass_version;
	// 		grass_properties.Serialize(archive, seri);
	// 		seri.version = terrain_version;
	//
	// 		ComponentManager<wi::HairParticleSystem>* scene_hairs = library.Get<wi::HairParticleSystem>("wi::scene::Scene::hairs");
	// 		scene_hairs->Create(grassEntity) = grass_properties;
	// 	}
	//
	// 	perlin_noise.Serialize(archive);
	// 	if (terrain_version >= 6)
	// 	{
	// 		biomeSystem.Serialize(archive);
	// 	}
	// 	else if (archive.IsReadMode())
	// 	{
	// 		// Для старых версий используем значения по умолчанию
	// 		biomeSystem.biome_band_width = 1000.0f;
	// 	}
	// }

}
