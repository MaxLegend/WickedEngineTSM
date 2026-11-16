#include "wiRenderPath3D.h"
#include "wiRenderer.h"
#include "wiImage.h"
#include "wiHelper.h"
#include "wiTextureHelper.h"
#include "wiProfiler.h"
#include "wiBacklog.h"
#include <string>

using namespace wi::graphics;
using namespace wi::enums;
using namespace wi::scene;
using namespace wi::ecs;

namespace wi
{
	static constexpr float foreground_depth_range = 0.01f;

	void RenderPath3D::DeleteGPUResources()
	{
		RenderPath2D::DeleteGPUResources();

		rtMain = {};
		rtMain_render = {};
		rtPrimitiveID = {};
		rtPrimitiveID_render = {};
		rtVelocity = {};
		rtReflection = {};
		rtRaytracedDiffuse = {};
		rtSSR = {};
		rtSceneCopy = {};
		rtSceneCopy_tmp = {};
		rtWaterRefraction = {};
		rtWaterRipple = {};
		rtParticleDistortion_render = {};
		rtParticleDistortion = {};
		rtVolumetricLights = {};
		rtBloom = {};
		rtBloom_tmp = {};
		rtAO = {};
		rtAO_Full = {};
		rtShadow = {};
		rtSun[0] = {};
		rtSun[1] = {};
		rtSun[2] = {};
		rtSun_resolved = {};
		rtGUIBlurredBackground[0] = {};
		rtGUIBlurredBackground[1] = {};
		rtGUIBlurredBackground[2] = {};
		rtShadingRate = {};
		rtFSR[0] = {};
		rtFSR[1] = {};
		rtOutlineSource = {};

		rtPostprocess = {};

		depthBuffer_Main = {};
		depthBuffer_Copy = {};
		depthBuffer_Copy1 = {};
		depthBuffer_Reflection = {};
		rtLinearDepth = {};
		reprojectedDepth = {};
		terrainDepthSnapshot = {};
		rtPostprocessDepth = {};

		debugUAV = {};
		tiledLightResources = {};
		tiledLightResources_planarReflection = {};
		luminanceResources = {};
		ssaoResources = {};
		msaoResources = {};
		rtaoResources = {};
		rtdiffuseResources = {};
		rtreflectionResources = {};
		ssrResources = {};
		rtshadowResources = {};
		screenspaceshadowResources = {};
		depthoffieldResources = {};
		motionblurResources = {};
		aerialperspectiveResources = {};
		aerialperspectiveResources_reflection = {};
		volumetriccloudResources = {};
		volumetriccloudResources_reflection = {};
		bloomResources = {};
		surfelGIResources = {};
		temporalAAResources = {};
		visibilityResources = {};
		fsr2Resources = {};
		vxgiResources = {};
		meshblendResources = {};
	}

	void RenderPath3D::ResizeBuffers()
	{
		first_frame = true;
		DeleteGPUResources();

		GraphicsDevice* device = wi::graphics::GetDevice();

		XMUINT2 internalResolution = GetInternalResolution();
		camera->width = (float)internalResolution.x;
		camera->height = (float)internalResolution.y;

		// Render targets:

		{
			TextureDesc desc;
			desc.format = wi::renderer::format_rendertarget_main;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.sample_count = 1;
			device->CreateTexture(&desc, nullptr, &rtMain);
			device->SetName(&rtMain, "rtMain");

			if (getMSAASampleCount() > 1)
			{
				desc.sample_count = getMSAASampleCount();
				desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;

				device->CreateTexture(&desc, nullptr, &rtMain_render);
				device->SetName(&rtMain_render, "rtMain_render");
			}
			else
			{
				rtMain_render = rtMain;
			}
		}
		{
			TextureDesc desc;
			desc.format = wi::renderer::format_idbuffer;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;
			if (getMSAASampleCount() > 1)
			{
				desc.bind_flags |= BindFlag::UNORDERED_ACCESS;
			}
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.sample_count = 1;
			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			desc.misc_flags = ResourceMiscFlag::ALIASING_TEXTURE_RT_DS;
			device->CreateTexture(&desc, nullptr, &rtPrimitiveID);
			device->SetName(&rtPrimitiveID, "rtPrimitiveID");

			if (getMSAASampleCount() > 1)
			{
				desc.sample_count = getMSAASampleCount();
				desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;
				desc.misc_flags = ResourceMiscFlag::NONE;
				device->CreateTexture(&desc, nullptr, &rtPrimitiveID_render);
				device->SetName(&rtPrimitiveID_render, "rtPrimitiveID_render");
			}
			else
			{
				rtPrimitiveID_render = rtPrimitiveID;
			}
		}
		{
			TextureDesc desc;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;
			desc.format = Format::R16G16_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.sample_count = 1;
			desc.misc_flags = ResourceMiscFlag::ALIASING_TEXTURE_RT_DS;
			device->CreateTexture(&desc, nullptr, &rtParticleDistortion);
			device->SetName(&rtParticleDistortion, "rtParticleDistortion");
			if (getMSAASampleCount() > 1)
			{
				desc.sample_count = getMSAASampleCount();
				desc.misc_flags = ResourceMiscFlag::NONE;
				device->CreateTexture(&desc, nullptr, &rtParticleDistortion_render);
				device->SetName(&rtParticleDistortion_render, "rtParticleDistortion_render");
			}
			else
			{
				rtParticleDistortion_render = rtParticleDistortion;
			}
		}
		{
			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = wi::renderer::format_rendertarget_main;
			desc.width = internalResolution.x / 4;
			desc.height = internalResolution.y / 4;
			desc.mip_levels = std::min(8u, (uint32_t)std::log2(std::max(desc.width, desc.height)));
			device->CreateTexture(&desc, nullptr, &rtSceneCopy);
			device->SetName(&rtSceneCopy, "rtSceneCopy");
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS | BindFlag::RENDER_TARGET; // render target for aliasing
			device->CreateTexture(&desc, nullptr, &rtSceneCopy_tmp, &rtPrimitiveID);
			device->SetName(&rtSceneCopy_tmp, "rtSceneCopy_tmp");

			device->CreateMipgenSubresources(rtSceneCopy);
			device->CreateMipgenSubresources(rtSceneCopy_tmp);

			// because this is used by SSR and SSGI before it gets a chance to be normally rendered, it MUST be cleared!
			CommandList cmd = device->BeginCommandList();
			device->Barrier(GPUBarrier::Image(&rtSceneCopy, rtSceneCopy.desc.layout, ResourceState::UNORDERED_ACCESS), cmd);
			device->ClearUAV(&rtSceneCopy, 0, cmd);
			device->Barrier(GPUBarrier::Image(&rtSceneCopy, ResourceState::UNORDERED_ACCESS, rtSceneCopy.desc.layout), cmd);
		}
		{
			TextureDesc desc;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = wi::renderer::format_rendertarget_main;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			assert(ComputeTextureMemorySizeInBytes(desc) <= ComputeTextureMemorySizeInBytes(rtPrimitiveID.desc)); // Aliased check
			device->CreateTexture(&desc, nullptr, &rtPostprocess, &rtPrimitiveID); // Aliased!
			device->SetName(&rtPostprocess, "rtPostprocess");
		}
		{
			TextureDesc desc;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R10G10B10A2_UNORM;
			desc.width = internalResolution.x / 4;
			desc.height = internalResolution.y / 4;
			desc.bind_flags = BindFlag::UNORDERED_ACCESS | BindFlag::SHADER_RESOURCE;
			device->CreateTexture(&desc, nullptr, &rtGUIBlurredBackground[0]);
			device->SetName(&rtGUIBlurredBackground[0], "rtGUIBlurredBackground[0]");

			desc.width /= 4;
			desc.height /= 4;
			device->CreateTexture(&desc, nullptr, &rtGUIBlurredBackground[1]);
			device->SetName(&rtGUIBlurredBackground[1], "rtGUIBlurredBackground[1]");
			device->CreateTexture(&desc, nullptr, &rtGUIBlurredBackground[2]);
			device->SetName(&rtGUIBlurredBackground[2], "rtGUIBlurredBackground[2]");
		}
		if (device->CheckCapability(GraphicsDeviceCapability::VARIABLE_RATE_SHADING_TIER2) &&
			wi::renderer::GetVariableRateShadingClassification())
		{
			uint32_t tileSize = device->GetVariableRateShadingTileSize();

			TextureDesc desc;
			desc.layout = ResourceState::UNORDERED_ACCESS;
			desc.bind_flags = BindFlag::UNORDERED_ACCESS | BindFlag::SHADING_RATE;
			desc.format = Format::R8_UINT;
			desc.width = (internalResolution.x + tileSize - 1) / tileSize;
			desc.height = (internalResolution.y + tileSize - 1) / tileSize;

			device->CreateTexture(&desc, nullptr, &rtShadingRate);
			device->SetName(&rtShadingRate, "rtShadingRate");
		}

		// Depth buffers:
		{
			TextureDesc desc;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;

			desc.sample_count = getMSAASampleCount();
			desc.layout = ResourceState::DEPTHSTENCIL;
			desc.format = wi::renderer::format_depthbuffer_main;
			// SHADER_RESOURCE added for TerrainDepth_Snapshot (reads the depth plane once per
			// frame, same-queue, right after the terrain Z-prepass — see wiRenderPath3D.cpp's
			// Z-prepass job). format_depthbuffer_main already supports this combo elsewhere in
			// this file (e.g. CameraComponent::RenderToTexture::depthstencil).
			desc.bind_flags = BindFlag::DEPTH_STENCIL | BindFlag::SHADER_RESOURCE;
			device->CreateTexture(&desc, nullptr, &depthBuffer_Main);
			device->SetName(&depthBuffer_Main, "depthBuffer_Main");

			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			desc.format = Format::R32_FLOAT;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.sample_count = 1;
			desc.mip_levels = 5;
			device->CreateTexture(&desc, nullptr, &depthBuffer_Copy);
			device->SetName(&depthBuffer_Copy, "depthBuffer_Copy");
			device->CreateTexture(&desc, nullptr, &depthBuffer_Copy1);
			device->SetName(&depthBuffer_Copy1, "depthBuffer_Copy1");

			for (uint32_t i = 0; i < depthBuffer_Copy.desc.mip_levels; ++i)
			{
				int subresource = 0;
				subresource = device->CreateSubresource(&depthBuffer_Copy, SubresourceType::SRV, 0, 1, i, 1);
				assert(subresource == i);
				subresource = device->CreateSubresource(&depthBuffer_Copy, SubresourceType::UAV, 0, 1, i, 1);
				assert(subresource == i);
				subresource = device->CreateSubresource(&depthBuffer_Copy1, SubresourceType::SRV, 0, 1, i, 1);
				assert(subresource == i);
				subresource = device->CreateSubresource(&depthBuffer_Copy1, SubresourceType::UAV, 0, 1, i, 1);
				assert(subresource == i);
			}
		}
		{
			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R32_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.mip_levels = 5;
			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			device->CreateTexture(&desc, nullptr, &rtLinearDepth);
			device->SetName(&rtLinearDepth, "rtLinearDepth");

			for (uint32_t i = 0; i < desc.mip_levels; ++i)
			{
				int subresource_index;
				subresource_index = device->CreateSubresource(&rtLinearDepth, SubresourceType::SRV, 0, 1, i, 1);
				assert(subresource_index == i);
				subresource_index = device->CreateSubresource(&rtLinearDepth, SubresourceType::UAV, 0, 1, i, 1);
				assert(subresource_index == i);
			}
		}
		{
			// See TerrainDepth_Snapshot/TerrainDepth_Patch: a plain readable/writable copy of
			// depthBuffer_Main's depth plane, single mip (the patch pass derives its own 5-mip
			// downsample from this when writing into depthBuffer_Copy/rtLinearDepth).
			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R32_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.mip_levels = 1;
			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			device->CreateTexture(&desc, nullptr, &terrainDepthSnapshot);
			device->SetName(&terrainDepthSnapshot, "terrainDepthSnapshot");
		}
		{
			// MODIFY (socrep): same plain-R32F depth copy, but taken at POST-PROCESS time (after
			// transparents), so custom passes that ask for it (CustomPostprocess::needs_final_depth)
			// see the depth of everything the main colour pass added — far-forest billboards, water,
			// snow — not just the Z-prepass resolve that depthBuffer_Copy carries.
			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R32_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.mip_levels = 1;
			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			device->CreateTexture(&desc, nullptr, &rtPostprocessDepth);
			device->SetName(&rtPostprocessDepth, "rtPostprocessDepth");
		}

		// Other resources:
		{
			TextureDesc desc;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.mip_levels = 1;
			desc.array_size = 1;
			desc.format = Format::R8G8B8A8_UNORM;
			desc.sample_count = 1;
			desc.usage = Usage::DEFAULT;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.layout = ResourceState::SHADER_RESOURCE;

			device->CreateTexture(&desc, nullptr, &debugUAV);
			device->SetName(&debugUAV, "debugUAV");
		}
		wi::renderer::CreateTiledLightResources(tiledLightResources, internalResolution);
		wi::renderer::CreateScreenSpaceShadowResources(screenspaceshadowResources, internalResolution);

		// These can trigger resource creations if needed:
		setAO(ao);
		setSSREnabled(ssrEnabled);
		setSSGIEnabled(ssgiEnabled);
		setRaytracedReflectionsEnabled(raytracedReflectionsEnabled);
		setRaytracedDiffuseEnabled(raytracedDiffuseEnabled);
		setFSREnabled(fsrEnabled);
		setFSR2Enabled(fsr2Enabled);
		setEyeAdaptionEnabled(eyeAdaptionEnabled);
		setReflectionsEnabled(reflectionsEnabled);
		setBloomEnabled(bloomEnabled);
		setVolumeLightsEnabled(volumeLightsEnabled);
		setLightShaftsEnabled(lightShaftsEnabled);
		setOutlineEnabled(outlineEnabled);

		RenderPath2D::ResizeBuffers();
	}

	void RenderPath3D::PreUpdate()
	{
		camera_previous = *camera;
		camera_reflection_previous = camera_reflection;
	}

	void RenderPath3D::Update(float dt)
	{
		GraphicsDevice* device = wi::graphics::GetDevice();

		RenderPath2D::Update(dt);

		wi::renderer::SetShadowsEnabled(getShadowsEnabled());

		float update_speed = 0;

		const bool hw_raytrace = device->CheckCapability(GraphicsDeviceCapability::RAYTRACING);
		if (getSceneUpdateEnabled())
		{
			if (wi::renderer::GetSurfelGIEnabled() ||
				wi::renderer::GetDDGIEnabled() ||
				(hw_raytrace && wi::renderer::GetRaytracedShadowsEnabled()) ||
				(hw_raytrace && getAO() == AO_RTAO) ||
				(hw_raytrace && getRaytracedReflectionEnabled()) ||
				(hw_raytrace && getRaytracedDiffuseEnabled())
				)
			{
				scene->SetAccelerationStructureUpdateRequested(true);
			}
			scene->camera = *camera;
			update_speed = dt * wi::renderer::GetGameSpeed();
		}

		scene->Update(update_speed);
	}

	void RenderPath3D::PreRender()
	{
		GraphicsDevice* device = wi::graphics::GetDevice();

		if (rtMain_render.desc.sample_count != msaaSampleCount)
		{
			ResizeBuffers();
		}

		// Frustum culling for main camera:
		visibility_main.layerMask = getLayerMask();
		visibility_main.scene = scene;
		visibility_main.camera = camera;
		visibility_main.flags = wi::renderer::Visibility::ALLOW_EVERYTHING;
		if (!getOcclusionCullingEnabled())
		{
			visibility_main.flags &= ~wi::renderer::Visibility::ALLOW_OCCLUSION_CULLING;
		}
		wi::renderer::UpdateVisibility(visibility_main);

		// MODIFY: force the planar reflection request for a game-supplied water plane.
		// UpdateVisibility only raises planar_reflection_visible for the engine ocean or for an
		// object flagged IsRequestPlanarReflection. With a fully custom ocean/water (this project)
		// neither exists, so the whole planar pass below was dead code and rtReflection was never
		// written — which is why water could only ever reflect the sky. Must sit between
		// UpdateVisibility and the camera_reflection setup right below, because that block is what
		// mirrors the camera through the plane.
		if (customPlanarReflectionEnabled && wi::renderer::GetWaterPlanarReflectionsEnabled())
		{
			visibility_main.planar_reflection_visible = true;
			visibility_main.reflectionPlane = customReflectionPlane;
		}

		if (visibility_main.planar_reflection_visible)
		{
			// Frustum culling for planar reflections:
			camera_reflection = *camera;
			camera_reflection.jitter = XMFLOAT2(0, 0);
			camera_reflection.Reflect(visibility_main.reflectionPlane);
			// MODIFY (socrep): reflectionLayerMask drops "not reflected" layers (construction sites).
			visibility_reflection.layerMask = getLayerMask() & reflectionLayerMask;
			visibility_reflection.scene = scene;
			visibility_reflection.camera = &camera_reflection;
			visibility_reflection.flags =
				wi::renderer::Visibility::ALLOW_OBJECTS |
				wi::renderer::Visibility::ALLOW_EMITTERS |
				wi::renderer::Visibility::ALLOW_HAIRS |
				wi::renderer::Visibility::ALLOW_LIGHTS
				;35;
			wi::renderer::UpdateVisibility(visibility_reflection);

			// MODIFY (socrep perf): the reflection camera used to draw every object of the mirrored
			// frustum — the whole city — into a mirror that is rippled and blurred. Objects that
			// subtend less than reflectionMinAngularSize (radius / distance from the mirrored eye)
			// cannot show up there, so they are dropped from both reflection passes.
			reflectionStatsCulledAngular = 0;
			if (reflectionMinAngularSize > 0.0f)
			{
				const XMVECTOR eye = XMLoadFloat3(&camera_reflection.Eye);
				auto& objs = visibility_reflection.visibleObjects;
				size_t keep = 0;
				for (size_t i = 0; i < objs.size(); ++i)
				{
					const uint32_t idx = objs[i];
					if (idx >= scene->aabb_objects.size())
						continue;
					const wi::primitive::AABB& aabb = scene->aabb_objects[idx];
					const float radius = aabb.getRadius();
					const XMFLOAT3 c = aabb.getCenter();
					const float dist = std::max(0.001f, XMVectorGetX(XMVector3Length(XMVectorSubtract(XMLoadFloat3(&c), eye))) - radius);
					if (radius >= reflectionMinAngularSize * dist)
						objs[keep++] = idx;
					else
						reflectionStatsCulledAngular++;
				}
				objs.resize(keep);
			}

			// MODIFY (socrep perf 2026-09-24): game-side "can this mirror image land on water"
			// test (see reflectionObjectFilter). Runs last, on what the cheaper culls left.
			reflectionStatsCulledFilter = 0;
			if (reflectionObjectFilter)
			{
				auto& objs = visibility_reflection.visibleObjects;
				size_t keep = 0;
				for (size_t i = 0; i < objs.size(); ++i)
				{
					const uint32_t idx = objs[i];
					if (reflectionObjectFilter(*scene, idx))
						objs[keep++] = idx;
					else
						reflectionStatsCulledFilter++;
				}
				objs.resize(keep);
			}
			reflectionStatsVisible = (uint32_t)visibility_reflection.visibleObjects.size();
		}

		XMUINT2 internalResolution = GetInternalResolution();

		wi::renderer::UpdatePerFrameData(
			*scene,
			visibility_main,
			frameCB,
			getSceneUpdateEnabled() ? scene->dt : 0
		);

		if (getSSGIEnabled() || getRaytracedDiffuseEnabled() ||
			wi::renderer::GetVXGIEnabled() || wi::renderer::GetSurfelGIEnabled() ||
			wi::renderer::GetDDGIEnabled() || wi::renderer::GetRSIVEnabled() ||
			wi::renderer::GetRCScreenEnabled() || wi::renderer::GetRCWorldEnabled())
		{
			frameCB.options |= OPTION_BIT_GI_EXCLUSIVE;
		}

		if (getFSR2Enabled())
		{
			camera->jitter = fsr2Resources.GetJitter();
		}
		else if (wi::renderer::GetTemporalAAEnabled())
		{
			const XMFLOAT4& halton = wi::math::GetHaltonSequence(wi::graphics::GetDevice()->GetFrameCount() % 256);
			camera->jitter.x = (halton.x * 2 - 1) / (float)internalResolution.x;
			camera->jitter.y = (halton.y * 2 - 1) / (float)internalResolution.y;
			if (!temporalAAResources.IsValid())
			{
				wi::renderer::CreateTemporalAAResources(temporalAAResources, internalResolution);
			}
		}
		else
		{
			camera->jitter = XMFLOAT2(0, 0);
			temporalAAResources = {};
		}

		camera_reflection.jitter = XMFLOAT2(0, 0);

		camera->UpdateCamera();
		if (visibility_main.planar_reflection_visible)
		{
			camera_reflection.UpdateCamera();
		}

		if (getAO() != AO_RTAO)
		{
			rtaoResources.frame = 0;
		}
		if (!wi::renderer::GetRaytracedShadowsEnabled())
		{
			rtshadowResources.frame = 0;
		}
		if (!getSSREnabled() && !getRaytracedReflectionEnabled())
		{
			rtSSR = {};
		}
		if (!getSSGIEnabled())
		{
			rtSSGI = {};
		}
		if (!getRaytracedDiffuseEnabled())
		{
			rtRaytracedDiffuse = {};
		}
		if (getAO() == AO_DISABLED)
		{
			rtAO = {};
		rtAO_Full = {};
		}

		if (wi::renderer::GetRaytracedShadowsEnabled() && device->CheckCapability(GraphicsDeviceCapability::RAYTRACING))
		{
			if (!rtshadowResources.denoised.IsValid())
			{
				wi::renderer::CreateRTShadowResources(rtshadowResources, internalResolution);
			}
		}
		else
		{
			rtshadowResources = {};
		}

		if (scene->weather.IsRealisticSky() && scene->weather.IsRealisticSkyAerialPerspective())
		{
			if (!aerialperspectiveResources.texture_output.IsValid())
			{
				wi::renderer::CreateAerialPerspectiveResources(aerialperspectiveResources, internalResolution);
			}
			if (getReflectionsEnabled() && depthBuffer_Reflection.IsValid())
			{
				if (!aerialperspectiveResources_reflection.texture_output.IsValid())
				{
					wi::renderer::CreateAerialPerspectiveResources(aerialperspectiveResources_reflection, XMUINT2(depthBuffer_Reflection.desc.width, depthBuffer_Reflection.desc.height));
				}
			}
			else
			{
				aerialperspectiveResources_reflection = {};
			}
		}
		else
		{
			aerialperspectiveResources = {};
		}

		if (scene->weather.IsVolumetricClouds())
		{
			if (!volumetriccloudResources.texture_cloudRender.IsValid())
			{
				wi::renderer::CreateVolumetricCloudResources(volumetriccloudResources, internalResolution);
			}
			if (getReflectionsEnabled() && depthBuffer_Reflection.IsValid())
			{
				if (!volumetriccloudResources_reflection.texture_cloudRender.IsValid())
				{
					wi::renderer::CreateVolumetricCloudResources(volumetriccloudResources_reflection, XMUINT2(depthBuffer_Reflection.desc.width, depthBuffer_Reflection.desc.height));
				}
			}
			else
			{
				volumetriccloudResources_reflection = {};
			}
			volumetriccloudResources.AdvanceFrame();
			volumetriccloudResources_reflection.AdvanceFrame();
		}
		else
		{
			volumetriccloudResources = {};
		}

		if (!scene->waterRipples.empty())
		{
			if (!rtWaterRipple.IsValid())
			{
				TextureDesc desc;
				desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;
				desc.format = Format::R16G16_FLOAT;
				desc.width = internalResolution.x / 8;
				desc.height = internalResolution.y / 8;
				assert(ComputeTextureMemorySizeInBytes(desc) <= ComputeTextureMemorySizeInBytes(rtParticleDistortion.desc)); // aliasing check
				device->CreateTexture(&desc, nullptr, &rtWaterRipple, &rtParticleDistortion); // aliased!
				device->SetName(&rtWaterRipple, "rtWaterRipple");
			}
		}
		else
		{
			rtWaterRipple = {};
		}

		if (wi::renderer::GetSurfelGIEnabled())
		{
			if (!surfelGIResources.result.IsValid())
			{
				wi::renderer::CreateSurfelGIResources(surfelGIResources, internalResolution);
			}
		}

		if (wi::renderer::GetVXGIEnabled())
		{
			if (!vxgiResources.IsValid())
			{
				wi::renderer::CreateVXGIResources(vxgiResources, internalResolution);
			}
		}
		else
		{
			vxgiResources = {};
		}

		// Check whether reprojected depth is required:
		if (!first_frame && wi::renderer::IsMeshShaderAllowed() && wi::renderer::IsMeshletOcclusionCullingEnabled())
		{
			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R16_UNORM;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.mip_levels = GetMipCount(desc.width, desc.height, 1, 4);
			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			device->CreateTexture(&desc, nullptr, &reprojectedDepth);
			device->SetName(&reprojectedDepth, "reprojectedDepth");

			for (uint32_t i = 0; i < reprojectedDepth.desc.mip_levels; ++i)
			{
				int subresource_index;
				subresource_index = device->CreateSubresource(&reprojectedDepth, SubresourceType::SRV, 0, 1, i, 1);
				assert(subresource_index == i);
				subresource_index = device->CreateSubresource(&reprojectedDepth, SubresourceType::UAV, 0, 1, i, 1);
				assert(subresource_index == i);
			}
		}
		else
		{
			reprojectedDepth = {};
		}

		// Check whether velocity buffer is required:
		if (
			getMotionBlurEnabled() ||
			wi::renderer::GetTemporalAAEnabled() ||
			getSSREnabled() ||
			getSSGIEnabled() ||
			getRaytracedReflectionEnabled() ||
			getRaytracedDiffuseEnabled() ||
			wi::renderer::GetRaytracedShadowsEnabled() ||
			getAO() == AO::AO_RTAO ||
			wi::renderer::GetVariableRateShadingClassification() ||
			getFSR2Enabled() ||
			reprojectedDepth.IsValid()
			)
		{
			if (!rtVelocity.IsValid())
			{
				TextureDesc desc;
				desc.format = Format::R16G16_FLOAT;
				desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS | BindFlag::RENDER_TARGET;
				desc.width = internalResolution.x;
				desc.height = internalResolution.y;
				desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
				device->CreateTexture(&desc, nullptr, &rtVelocity);
				device->SetName(&rtVelocity, "rtVelocity");
			}
		}
		else
		{
			rtVelocity = {};
		}

		// Check whether shadow mask is required:
		if (wi::renderer::GetScreenSpaceShadowsEnabled() || wi::renderer::GetRaytracedShadowsEnabled())
		{
			if (!rtShadow.IsValid())
			{
				TextureDesc desc;
				desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
				desc.format = Format::R8_UNORM;
				desc.array_size = 16;
				desc.width = internalResolution.x;
				desc.height = internalResolution.y;
				desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
				device->CreateTexture(&desc, nullptr, &rtShadow);
				device->SetName(&rtShadow, "rtShadow");
			}
		}
		else
		{
			rtShadow = {};
		}

		if (getFSR2Enabled())
		{
			// FSR2 also acts as a temporal AA, so we inform the shaders about it here
			//	This will allow improved stochastic alpha test transparency
			frameCB.options |= OPTION_BIT_TEMPORALAA_ENABLED;
			uint x = frameCB.frame_count % 4;
			uint y = frameCB.frame_count / 4;
			frameCB.temporalaa_samplerotation = (x & 0x000000FF) | ((y & 0x000000FF) << 8);
		}

		// Check whether visibility resources are required:
		if (
			visibility_shading_in_compute ||
			getSSREnabled() ||
			getSSGIEnabled() ||
			getRaytracedReflectionEnabled() ||
			getRaytracedDiffuseEnabled() ||
			wi::renderer::GetScreenSpaceShadowsEnabled() ||
			wi::renderer::GetRaytracedShadowsEnabled() ||
			wi::renderer::GetVXGIEnabled()
			)
		{
			if (!visibilityResources.IsValid())
			{
				wi::renderer::CreateVisibilityResources(visibilityResources, internalResolution);
			}
		}
		else
		{
			visibilityResources = {};
		}

		// Check for depth of field allocation:
		if (getDepthOfFieldEnabled() &&
			getDepthOfFieldStrength() > 0 &&
			camera->aperture_size > 0
			)
		{
			if (!depthoffieldResources.IsValid())
			{
				XMUINT2 resolution = GetInternalResolution();
				if (getFSR2Enabled())
				{
					resolution = XMUINT2(GetPhysicalWidth(), GetPhysicalHeight());
				}
				wi::renderer::CreateDepthOfFieldResources(depthoffieldResources, resolution);
			}
		}
		else
		{
			depthoffieldResources = {};
		}

		// Check for motion blur allocation:
		if (getMotionBlurEnabled() && getMotionBlurStrength() > 0)
		{
			if (!motionblurResources.IsValid())
			{
				XMUINT2 resolution = GetInternalResolution();
				if (getFSR2Enabled())
				{
					resolution = XMUINT2(GetPhysicalWidth(), GetPhysicalHeight());
				}
				wi::renderer::CreateMotionBlurResources(motionblurResources, resolution);
			}
		}
		else
		{
			motionblurResources = {};
		}

		// Keep a copy of last frame's depth buffer for temporal disocclusion checks, so swap with current one every frame:
		std::swap(depthBuffer_Copy, depthBuffer_Copy1);

		visibilityResources.depthbuffer = &depthBuffer_Copy;
		visibilityResources.lineardepth = &rtLinearDepth;
		if (getMSAASampleCount() > 1)
		{
			visibilityResources.primitiveID_resolved = &rtPrimitiveID;
		}
		else
		{
			visibilityResources.primitiveID_resolved = nullptr;
		}

		camera->canvas.init(*this);
		camera->width = (float)internalResolution.x;
		camera->height = (float)internalResolution.y;
		camera->scissor = GetScissorInternalResolution();
		camera->sample_count = depthBuffer_Main.desc.sample_count;
		camera->shadercamera_options = SHADERCAMERA_OPTION_NONE;
		camera->texture_primitiveID_index = device->GetDescriptorIndex(&rtPrimitiveID, SubresourceType::SRV);
		camera->texture_depth_index = device->GetDescriptorIndex(&depthBuffer_Copy, SubresourceType::SRV);
		camera->texture_lineardepth_index = device->GetDescriptorIndex(&rtLinearDepth, SubresourceType::SRV);
		camera->texture_velocity_index = device->GetDescriptorIndex(&rtVelocity, SubresourceType::SRV);
		camera->texture_normal_index = device->GetDescriptorIndex(&visibilityResources.texture_normals, SubresourceType::SRV);
		camera->texture_roughness_index = device->GetDescriptorIndex(&visibilityResources.texture_roughness, SubresourceType::SRV);
		camera->buffer_entitytiles_index = device->GetDescriptorIndex(&tiledLightResources.entityTiles, SubresourceType::SRV);
		camera->texture_reflection_index = device->GetDescriptorIndex(&rtReflection_resolved, SubresourceType::SRV);
		camera->texture_reflection_depth_index = device->GetDescriptorIndex(&depthBuffer_Reflection_resolved, SubresourceType::SRV);
		camera->texture_refraction_index = device->GetDescriptorIndex(&rtSceneCopy, SubresourceType::SRV);
		camera->texture_waterriples_index = device->GetDescriptorIndex(&rtWaterRipple, SubresourceType::SRV);
		// Consumers sample the full-res upsampled AO when it exists (SSAO/HBAO), else rtAO
		// directly (MSAO/RTAO are already full-res, or AO is disabled and rtAO is invalid).
		camera->texture_ao_index = device->GetDescriptorIndex(rtAO_Full.IsValid() ? &rtAO_Full : &rtAO, SubresourceType::SRV);
		camera->texture_ssr_index = (frameCB.options & OPTION_BIT_GI_EXCLUSIVE) != 0
			? -1 : device->GetDescriptorIndex(&rtSSR, SubresourceType::SRV);
		camera->texture_ssgi_index = device->GetDescriptorIndex(&rtSSGI, SubresourceType::SRV);
		if (rtShadow.IsValid())
		{
			camera->shadercamera_options |= SHADERCAMERA_OPTION_USE_SHADOW_MASK;
			camera->texture_rtshadow_index = device->GetDescriptorIndex(&rtShadow, SubresourceType::SRV);
		}
		else
		{
			camera->texture_rtshadow_index = device->GetDescriptorIndex(wi::texturehelper::getWhite(), SubresourceType::SRV); // AMD descriptor branching fix
		}
		camera->texture_rtdiffuse_index = device->GetDescriptorIndex(&rtRaytracedDiffuse, SubresourceType::SRV);
		camera->texture_surfelgi_index = device->GetDescriptorIndex(&surfelGIResources.result, SubresourceType::SRV);
		camera->texture_vxgi_diffuse_index = device->GetDescriptorIndex(&vxgiResources.diffuse, SubresourceType::SRV);
		if (wi::renderer::GetVXGIReflectionsEnabled())
		{
			camera->texture_vxgi_specular_index = device->GetDescriptorIndex(&vxgiResources.specular, SubresourceType::SRV);
		}
		else
		{
			camera->texture_vxgi_specular_index = -1;
		}
		camera->texture_reprojected_depth_index = device->GetDescriptorIndex(&reprojectedDepth, SubresourceType::SRV);

		camera_reflection.canvas.init(*this);
		camera_reflection.width = (float)depthBuffer_Reflection.desc.width;
		camera_reflection.height = (float)depthBuffer_Reflection.desc.height;
		camera_reflection.scissor.left = 0;
		camera_reflection.scissor.top = 0;
		camera_reflection.scissor.right = (int)depthBuffer_Reflection.desc.width;
		camera_reflection.scissor.bottom = (int)depthBuffer_Reflection.desc.height;
		camera_reflection.sample_count = depthBuffer_Reflection.desc.sample_count;
		camera_reflection.shadercamera_options = SHADERCAMERA_OPTION_NONE;
		camera_reflection.texture_primitiveID_index = -1;
		camera_reflection.texture_depth_index = device->GetDescriptorIndex(&depthBuffer_Reflection_resolved, SubresourceType::SRV);
		camera_reflection.texture_lineardepth_index = -1;
		camera_reflection.texture_velocity_index = -1;
		camera_reflection.texture_normal_index = -1;
		camera_reflection.texture_roughness_index = -1;
		camera_reflection.buffer_entitytiles_index = device->GetDescriptorIndex(&tiledLightResources_planarReflection.entityTiles, SubresourceType::SRV);
		camera_reflection.texture_reflection_index = -1;
		camera_reflection.texture_reflection_depth_index = -1;
		camera_reflection.texture_refraction_index = -1;
		camera_reflection.texture_waterriples_index = -1;
		camera_reflection.texture_ao_index = -1;
		camera_reflection.texture_ssr_index = -1;
		camera_reflection.texture_ssgi_index = -1;
		camera_reflection.texture_rtshadow_index = device->GetDescriptorIndex(wi::texturehelper::getWhite(), SubresourceType::SRV); // AMD descriptor branching fix
		camera_reflection.texture_rtdiffuse_index = -1;
		camera_reflection.texture_surfelgi_index = -1;
		camera_reflection.texture_vxgi_diffuse_index = -1;
		camera_reflection.texture_vxgi_specular_index = -1;
		camera_reflection.texture_reprojected_depth_index = -1;

		video_cmd = {};
		if (getSceneUpdateEnabled() && scene->videos.GetCount() > 0)
		{
			for (size_t i = 0; i < scene->videos.GetCount(); ++i)
			{
				const wi::scene::VideoComponent& video = scene->videos[i];
				if (wi::video::IsDecodingRequired(&video.videoinstance))
				{
					video_cmd = device->BeginCommandList(QUEUE_VIDEO_DECODE);
					break;
				}
			}
			for (size_t i = 0; i < scene->videos.GetCount(); ++i)
			{
				wi::scene::VideoComponent& video = scene->videos[i];
				wi::video::DecodeVideo(&video.videoinstance, video_cmd);
			}
		}

		if (getMeshBlendEnabled() && visibility_main.IsMeshBlendVisible())
		{
			if (!meshblendResources.IsValid())
			{
				wi::renderer::CreateMeshBlendResources(meshblendResources, internalResolution);
			}
		}
		else
		{
			meshblendResources = {};
		}

		prerender_happened = true;

		RenderPath2D::PreRender();
	}

	void RenderPath3D::Render() const
	{
		if (!prerender_happened)
		{
			// Since 0.71.694: PreRender must be called before Render() because it sets up rendering resources!
			//	The proper fix is to call PreRender() yourself for a manually managed RenderPath3D
			//	But if you don't do that, as a last resort it will be called here using const_cast
			assert(0);
			const_cast<RenderPath3D*>(this)->PreRender();
		}
		prerender_happened = false;

		GraphicsDevice* device = wi::graphics::GetDevice();
		wi::jobsystem::context ctx;

		CommandList cmd_copypages;
		if (scene->terrains.GetCount() > 0)
		{
			cmd_copypages = device->BeginCommandList(QUEUE_COPY);
			wi::jobsystem::Execute(ctx, [this, cmd_copypages](wi::jobsystem::JobArgs args) {
				for (size_t i = 0; i < scene->terrains.GetCount(); ++i)
				{
					scene->terrains[i].CopyVirtualTexturePageStatusGPU(cmd_copypages);
				}
			});
		}

		// Preparing the frame:
		CommandList cmd = device->BeginCommandList();
		wi::renderer::ProcessDeferredTextureRequests(cmd); // Execute it first thing in the frame here, on main thread, to not allow other thread steal it and execute on different command list!
		CommandList cmd_prepareframe = cmd;
		wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {
			GraphicsDevice* device = wi::graphics::GetDevice();

			wi::renderer::BindCameraCB(
				*camera,
				camera_previous,
				camera_reflection,
				cmd
			);
			wi::renderer::UpdateRenderData(visibility_main, frameCB, cmd);

			uint32_t num_barriers = 2;
			GPUBarrier barriers[] = {
				GPUBarrier::Image(&debugUAV, debugUAV.desc.layout, ResourceState::UNORDERED_ACCESS),
				GPUBarrier::Aliasing(&rtPostprocess, &rtPrimitiveID),
				GPUBarrier::Image(&rtMain, rtMain.desc.layout, ResourceState::SHADER_RESOURCE_COMPUTE), // prepares transition for discard in dx12
			};
			if (visibility_shading_in_compute)
			{
				num_barriers++;
			}
			device->Barrier(barriers, num_barriers, cmd);

		});

		// async compute parallel with depth prepass
		cmd = device->BeginCommandList(QUEUE_COMPUTE);
		CommandList cmd_prepareframe_async = cmd;
		device->WaitCommandList(cmd, cmd_prepareframe);
		if (cmd_copypages.IsValid())
		{
			device->WaitCommandList(cmd, cmd_copypages);
		}
		wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {

			wi::renderer::BindCameraCB(
				*camera,
				camera_previous,
				camera_reflection,
				cmd
			);
			wi::renderer::UpdateRenderDataAsync(visibility_main, frameCB, cmd);

			if (scene->IsWetmapProcessingRequired())
			{
				wi::renderer::RefreshWetmaps(visibility_main, cmd);
			}

			if (scene->IsAccelerationStructureUpdateRequested())
			{
				wi::renderer::UpdateRaytracingAccelerationStructures(*scene, cmd);
			}

			if (wi::renderer::GetSurfelGIEnabled())
			{
				wi::renderer::SurfelGI(
					surfelGIResources,
					*scene,
					cmd
				);
			}

			if (wi::renderer::GetDDGIEnabled() && getSceneUpdateEnabled())
			{
				wi::renderer::DDGI(
					*scene,
					cmd
				);
			}

			// RSIV (socrep): bake-on-dirty + analytic relight of the game-owned irradiance volume.
			// Runs after the acceleration-structure update so the (dirty-only) software BVH is ready.
			if (getSceneUpdateEnabled())
			{
				wi::renderer::ProcessRSIVUpdate(cmd);
			}

			// RC3D (socrep): world-space Radiance Cascades — voxelize + build/merge cascades + resolve
			// to the irradiance volume. Same injection point as RSIV (mutually exclusive GI).
			if (getSceneUpdateEnabled())
			{
				wi::renderer::ProcessRC3DUpdate(cmd);
			}

		});

		static const uint32_t drawscene_flags =
			wi::renderer::DRAWSCENE_OPAQUE |
			wi::renderer::DRAWSCENE_IMPOSTOR |
			wi::renderer::DRAWSCENE_HAIRPARTICLE |
			wi::renderer::DRAWSCENE_TESSELLATION |
			wi::renderer::DRAWSCENE_OCCLUSIONCULLING |
			wi::renderer::DRAWSCENE_MAINCAMERA
			;

		// Main camera depth prepass:
		cmd = device->BeginCommandList();
		CommandList cmd_maincamera_prepass = cmd;
		wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {

			GraphicsDevice* device = wi::graphics::GetDevice();

			wi::renderer::BindCameraCB(
				*camera,
				camera_previous,
				camera_reflection,
				cmd
			);

			wi::renderer::RefreshImpostors(*scene, cmd);

			// MODIFY - socrep vegetation impostors: atlas bake (own render passes) plus the
			// instance/species buffer uploads. Must sit here, before RenderPassBegin below,
			// because a render pass cannot be nested. The bake binds its own orthographic
			// capture cameras, so the main-camera CB is restored right after it.
			if (vegetationImpostorPrepareCallback)
			{
				vegetationImpostorPrepareCallback(cmd);

				wi::renderer::BindCameraCB(
					*camera,
					camera_previous,
					camera_reflection,
					cmd
				);
			}

			if (reprojectedDepth.IsValid())
			{
				wi::renderer::ComputeReprojectedDepthPyramid(
					depthBuffer_Copy,
					rtVelocity,
					reprojectedDepth,
					cmd
				);
			}

			RenderPassImage rp[] = {
				RenderPassImage::DepthStencil(
					&depthBuffer_Main,
					RenderPassImage::LoadOp::CLEAR,
					RenderPassImage::StoreOp::STORE,
					ResourceState::DEPTHSTENCIL,
					ResourceState::DEPTHSTENCIL,
					ResourceState::DEPTHSTENCIL
				),
				RenderPassImage::RenderTarget(
					&rtPrimitiveID_render,
					RenderPassImage::LoadOp::CLEAR,
					RenderPassImage::StoreOp::STORE,
					ResourceState::SHADER_RESOURCE_COMPUTE,
					ResourceState::SHADER_RESOURCE_COMPUTE
				),
			};
			device->RenderPassBegin(rp, arraysize(rp), cmd);

			device->EventBegin("Opaque Z-prepass", cmd);
			auto range = wi::profiler::BeginRangeGPU("Z-Prepass", cmd);

			Rect scissor = GetScissorInternalResolution();
			device->BindScissorRects(1, &scissor, cmd);

			Viewport vp;
			vp.width = (float)depthBuffer_Main.GetDesc().width;
			vp.height = (float)depthBuffer_Main.GetDesc().height;

			// Foreground:
			vp.min_depth = 1 - foreground_depth_range;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);
			wi::renderer::DrawScene(
				visibility_main,
				RENDERPASS_PREPASS,
				cmd,
				wi::renderer::DRAWSCENE_OPAQUE |
				wi::renderer::DRAWSCENE_FOREGROUND_ONLY |
				wi::renderer::DRAWSCENE_MAINCAMERA
			);

			// Regular:
			vp.min_depth = 0;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);
			wi::renderer::DrawScene(
				visibility_main,
				RENDERPASS_PREPASS,
				cmd,
				drawscene_flags
			);

			wi::profiler::EndRange(range);
			device->EventEnd(cmd);

			device->RenderPassEnd(cmd);

			// ───────────────────────────────────────────────────────────────────
			// CUSTOM CDLOD TERRAIN DEPTH-PREPASS  (terrain / [later] snow)
			// The CDLOD terrain is drawn fully custom in the MAIN color pass (after the opaque
			// scene), so it was ABSENT from this Z-prepass. Every screen-space effect computed
			// next from rtLinearDepth (HBAO/SSAO/MSAO, SSR, SSGI, VXGI) then treated the terrain
			// pixels as "background" → it integrated occlusion/GI against the building silhouette
			// over far depth, producing black AO bands exactly where the cast shadow meets the
			// ground. Injecting terrain depth HERE — before the compute-effects list that derives
			// rtLinearDepth — makes all of them correct. Depth-only; LoadOp::LOAD keeps the opaque
			// prepass depth, and the terrain is GREATER-tested so standard objects still occlude it.
			//
			// The per-frame CDLOD node buffer must be uploaded BEFORE this draw (and before the
			// main terrain draw), so the prepare callback is invoked here, in the prepass command
			// list, instead of in the later main-pass list (its old slot now only runs as a
			// fallback when the prepass callback is not registered).
			if (cdlodTerrainPrepassCallback)
			{
				if (cdlodTerrainPrepareCallback)
				{
					cdlodTerrainPrepareCallback(cmd); // wetmap sim + UploadCDLODBuffers (outside renderpass)
				}

				RenderPassImage rp_terrainZ[] = {
					RenderPassImage::DepthStencil(
						&depthBuffer_Main,
						RenderPassImage::LoadOp::LOAD,
						RenderPassImage::StoreOp::STORE,
						ResourceState::DEPTHSTENCIL,
						ResourceState::DEPTHSTENCIL,
						ResourceState::DEPTHSTENCIL
					),
				};
				device->RenderPassBegin(rp_terrainZ, arraysize(rp_terrainZ), cmd);

				Rect scissor_tz = GetScissorInternalResolution();
				device->BindScissorRects(1, &scissor_tz, cmd);

				Viewport vp_tz;
				vp_tz.width = (float)depthBuffer_Main.GetDesc().width;
				vp_tz.height = (float)depthBuffer_Main.GetDesc().height;
				vp_tz.min_depth = 0;
				vp_tz.max_depth = 1;
				device->BindViewports(1, &vp_tz, cmd);

				device->EventBegin("CDLOD Terrain Z-prepass", cmd);
				cdlodTerrainPrepassCallback(cmd);
				device->EventEnd(cmd);

				device->RenderPassEnd(cmd);

				// Snapshot depthBuffer_Main (now carrying correct terrain depth) into a plain
				// readable texture for the compute-queue visibility pipeline — see
				// TerrainDepth_Snapshot. Same-queue only; MSAA depthBuffer_Main would need a
				// Texture2DMS read the snapshot shader doesn't do, so skip cleanly rather than
				// misread it (this project doesn't use MSAA; guard kept for engine reuse).
				if (terrainDepthSnapshot.IsValid() && depthBuffer_Main.desc.sample_count <= 1)
				{
					if (wi::renderer::g_aoDebugLog) { static uint32_t c=0; if((c++%60u)==0u) wi::backlog::post(std::string("[AO][TerrainPrepass] TerrainDepth_Snapshot RAN (depthMain ") + std::to_string(depthBuffer_Main.desc.width) + "x" + std::to_string(depthBuffer_Main.desc.height) + " -> snapshot)"); }
					wi::renderer::TerrainDepth_Snapshot(depthBuffer_Main, terrainDepthSnapshot, cmd);
				}
				else if (wi::renderer::g_aoDebugLog)
				{
					static uint32_t c=0; if((c++%120u)==0u)
						wi::backlog::post(std::string("[AO][TerrainPrepass] Snapshot SKIPPED: snapshot.valid=") +
							(terrainDepthSnapshot.IsValid()?"1":"0") + " sampleCount=" + std::to_string(depthBuffer_Main.desc.sample_count),
							wi::backlog::LogLevel::Warning);
				}
			}
			else if (wi::renderer::g_aoDebugLog)
			{
				static uint32_t c=0; if((c++%120u)==0u)
					wi::backlog::post("[AO][TerrainPrepass] cdlodTerrainPrepassCallback NOT set -> terrain never enters the depth prepass (AO sees no terrain)",
						wi::backlog::LogLevel::Warning);
			}

		});

		// Main camera compute effects:
		//	(async compute, parallel to "shadow maps" and "update textures",
		//	must finish before "main scene opaque color pass")
		cmd = device->BeginCommandList(QUEUE_COMPUTE);
		device->WaitCommandList(cmd, cmd_maincamera_prepass);
		if (video_cmd.IsValid())
		{
			device->WaitCommandList(cmd, video_cmd);
		}
		CommandList cmd_maincamera_compute_effects = cmd;
		wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {

			GraphicsDevice* device = wi::graphics::GetDevice();

			for (size_t i = 0; i < scene->videos.GetCount(); ++i)
			{
				wi::scene::VideoComponent& video = scene->videos[i];
				wi::video::ResolveVideoToRGB(&video.videoinstance, cmd);
			}

			wi::renderer::BindCameraCB(
				*camera,
				camera_previous,
				camera_reflection,
				cmd
			);

			wi::renderer::Visibility_Prepare(
				visibilityResources,
				rtPrimitiveID_render,
				cmd
			);

			// Patch in the custom CDLOD terrain's depth (see TerrainDepth_Patch) before anything
			// downstream reads rtLinearDepth/depthBuffer_Copy — RenderAO right below is the whole
			// reason this exists, but SSR/SSGI/VXGI_Resolve read the same textures and benefit too.
			// Gated on cdlodTerrainPrepassCallback, same as the snapshot dispatch above: without
			// it terrainDepthSnapshot is never written this frame (or any frame) and reading it
			// here would patch real depth with stale/uninitialized data.
			if (cdlodTerrainPrepassCallback && terrainDepthSnapshot.IsValid() && depthBuffer_Main.desc.sample_count <= 1)
			{
				if (wi::renderer::g_aoDebugLog) { static uint32_t c=0; if((c++%60u)==0u) wi::backlog::post("[AO][ComputeEffects] TerrainDepth_Patch RAN -> merged terrain into rtLinearDepth + depthBuffer_Copy pyramids (all mips)"); }
				wi::renderer::TerrainDepth_Patch(visibilityResources, terrainDepthSnapshot, cmd);
			}
			else if (wi::renderer::g_aoDebugLog)
			{
				static uint32_t c=0; if((c++%120u)==0u)
					wi::backlog::post(std::string("[AO][ComputeEffects] TerrainDepth_Patch SKIPPED: prepassCb=") +
						(cdlodTerrainPrepassCallback?"1":"0") + " snapshot.valid=" + (terrainDepthSnapshot.IsValid()?"1":"0") +
						" sampleCount=" + std::to_string(depthBuffer_Main.desc.sample_count),
						wi::backlog::LogLevel::Warning);
			}

			wi::renderer::ComputeTiledLightCulling(
				tiledLightResources,
				visibility_main,
				debugUAV,
				cmd
			);

			if (visibility_shading_in_compute)
			{
				wi::renderer::Visibility_Surface(
					visibilityResources,
					rtMain,
					cmd
				);
			}
			else if (
				getSSREnabled() ||
				getSSGIEnabled() ||
				getRaytracedReflectionEnabled() ||
				getRaytracedDiffuseEnabled() ||
				wi::renderer::GetScreenSpaceShadowsEnabled() ||
				wi::renderer::GetRaytracedShadowsEnabled() ||
				wi::renderer::GetVXGIEnabled()
				)
			{
				// These post effects require surface normals and/or roughness
				wi::renderer::Visibility_Surface_Reduced(
					visibilityResources,
					cmd
				);
			}

			if (rtVelocity.IsValid())
			{
				wi::renderer::Visibility_Velocity(
					rtVelocity,
					cmd
				);
			}

			if (wi::renderer::GetSurfelGIEnabled())
			{
				wi::renderer::SurfelGI_Coverage(
					surfelGIResources,
					*scene,
					rtLinearDepth,
					debugUAV,
					cmd
				);
			}

			RenderAO(cmd);

			if (wi::renderer::GetVariableRateShadingClassification() && device->CheckCapability(GraphicsDeviceCapability::VARIABLE_RATE_SHADING_TIER2))
			{
				wi::renderer::ComputeShadingRateClassification(
					rtShadingRate,
					debugUAV,
					cmd
				);
			}

			RenderSSR(cmd);

			RenderSSGI(cmd);

			if (wi::renderer::GetScreenSpaceShadowsEnabled())
			{
				wi::renderer::Postprocess_ScreenSpaceShadow(
					screenspaceshadowResources,
					tiledLightResources.entityTiles,
					rtLinearDepth,
					rtShadow,
					cmd,
					getScreenSpaceShadowRange(),
					getScreenSpaceShadowSampleCount(),
					getScreenSpaceShadowThickness(),
					getScreenSpaceShadowDepthBias(),
					getScreenSpaceShadowStrength(),
					getScreenSpaceShadowNormalBias(),
					getScreenSpaceShadowJitter()
				);
			}

			if (wi::renderer::GetRaytracedShadowsEnabled())
			{
				wi::renderer::Postprocess_RTShadow(
					rtshadowResources,
					*scene,
					tiledLightResources.entityTiles,
					rtLinearDepth,
					rtShadow,
					cmd
				);
			}

			if (scene->weather.IsVolumetricClouds() && !scene->weather.IsVolumetricCloudsReceiveShadow())
			{
				// When volumetric cloud DOESN'T receive shadow it can be done async to shadow maps!
				wi::renderer::Postprocess_VolumetricClouds(
					volumetriccloudResources,
					cmd,
					*camera,
					camera_previous,
					camera_reflection,
					wi::renderer::GetTemporalAAEnabled() || getFSR2Enabled(),
					scene->weather.volumetricCloudsWeatherMapFirst.IsValid() ? &scene->weather.volumetricCloudsWeatherMapFirst.GetTexture() : nullptr,
					scene->weather.volumetricCloudsWeatherMapSecond.IsValid() ? &scene->weather.volumetricCloudsWeatherMapSecond.GetTexture() : nullptr
				);
			}

			if (getMeshBlendEnabled() && visibility_main.IsMeshBlendVisible())
			{
				wi::renderer::PostProcess_MeshBlend_EdgeProcess(meshblendResources, cmd);
			}

		});

		// Occlusion culling:
		CommandList cmd_occlusionculling;
		if (getOcclusionCullingEnabled())
		{
			cmd = device->BeginCommandList();
			cmd_occlusionculling = cmd;
			wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {

				GraphicsDevice* device = wi::graphics::GetDevice();

				device->EventBegin("Occlusion Culling", cmd);
				ScopedGPUProfiling("Occlusion Culling", cmd);

				wi::renderer::BindCameraCB(
					*camera,
					camera_previous,
					camera_reflection,
					cmd
				);

				wi::renderer::OcclusionCulling_Reset(visibility_main, cmd); // must be outside renderpass!

				RenderPassImage rp[] = {
					RenderPassImage::DepthStencil(&depthBuffer_Main),
				};
				device->RenderPassBegin(rp, arraysize(rp), cmd);

				Rect scissor = GetScissorInternalResolution();
				device->BindScissorRects(1, &scissor, cmd);

				Viewport vp;
				vp.width = (float)depthBuffer_Main.GetDesc().width;
				vp.height = (float)depthBuffer_Main.GetDesc().height;
				device->BindViewports(1, &vp, cmd);

				wi::renderer::OcclusionCulling_Render(*camera, visibility_main, cmd);

				device->RenderPassEnd(cmd);

				wi::renderer::OcclusionCulling_Resolve(visibility_main, cmd); // must be outside renderpass!

				device->EventEnd(cmd);
			});
		}

		CommandList cmd_ocean;
		if (scene->weather.IsOceanEnabled() && scene->ocean.IsValid())
		{
			// Ocean simulation can be updated async to opaque passes:
			cmd_ocean = device->BeginCommandList(QUEUE_COMPUTE);
			if (cmd_occlusionculling.IsValid())
			{
				// Ocean occlusion culling must be waited
				device->WaitCommandList(cmd_ocean, cmd_occlusionculling);
			}
			wi::renderer::UpdateOcean(visibility_main, cmd_ocean);

			// Copying to readback is done on copy queue to use DMA instead of compute warps:
			CommandList cmd_oceancopy = device->BeginCommandList(QUEUE_COPY);
			device->WaitCommandList(cmd_oceancopy, cmd_ocean);
			wi::renderer::ReadbackOcean(visibility_main, cmd_oceancopy);
		}

		// Shadow maps:
		if (getShadowsEnabled())
		{
			cmd = device->BeginCommandList();
			wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {
				wi::renderer::DrawShadowmaps(visibility_main, cmd);
				// MODIFY (socrep): DYNAMIC CASCADE ATLAS. DrawShadowmaps above is frame-gated by
				// SetShadowUpdateInterval and does nothing on most frames; this one runs EVERY
				// frame and rasterises only the SHADOW_DYNAMIC casters (vehicles) into their own
				// small atlas, using the same frozen cascade matrices. Must come after
				// DrawShadowmaps: on update frames that pass is what (re)collects the caster list.
				// No-op while the feature is off / interval == 1 / VSM is the active technique.
				wi::renderer::DrawShadowmapsDynamic(visibility_main, cmd);
				// MODIFY (socrep): VSM. Same command list, right after the cascade atlas: the two
				// techniques coexist, with the (single, far) cascade acting as the guaranteed
				// fallback for pages that are not resident yet. No-op while VSM is disabled.
				wi::renderer::DrawVirtualShadowMaps(visibility_main, cmd);
				// MODIFY (socrep): BAKED local-light atlas. Locally placed point/spot lights (the
				// debug LIGHT tool) are rasterised into their own atlas ONCE and then only when the
				// static scene, or the light itself, changes. Costs a boolean test on every other
				// frame. Independent of the cascade path above, so its position here is free.
				wi::renderer::DrawShadowmapsBaked(visibility_main, cmd);
			});
		}


		// MODIFY: terrain shadow casting moved INTO wi::renderer::DrawShadowmaps (per directional
		// cascade, via SetCDLODTerrainShadowCallback). The old block here ran in its own command list
		// AFTER the shadow pass with the MAIN camera bound and no shadow render target, so it could
		// never write the cascades — removed.
		if (wi::renderer::GetVXGIEnabled() && getSceneUpdateEnabled())
		{
			cmd = device->BeginCommandList();
			wi::jobsystem::Execute(ctx, [cmd, this](wi::jobsystem::JobArgs args) {
				wi::renderer::VXGI_Voxelize(visibility_main, cmd);
			});
		}

		// Updating textures:
		if (getSceneUpdateEnabled())
		{
			cmd = device->BeginCommandList();
			device->WaitCommandList(cmd, cmd_prepareframe_async);
			wi::jobsystem::Execute(ctx, [cmd, this](wi::jobsystem::JobArgs args) {
				wi::renderer::BindCommonResources(cmd);
				wi::renderer::BindCameraCB(
					*camera,
					camera_previous,
					camera_reflection,
					cmd
				);
				wi::renderer::RefreshLightmaps(*scene, cmd);
				wi::renderer::RefreshEnvProbes(visibility_main, cmd);
				wi::renderer::PaintDecals(*scene, cmd);
			});
		}

		if (getReflectionsEnabled() && visibility_main.IsRequestedPlanarReflections())
		{
			// Planar reflections depth prepass:
			cmd = device->BeginCommandList();
			wi::jobsystem::Execute(ctx, [cmd, this](wi::jobsystem::JobArgs args) {

				GraphicsDevice* device = wi::graphics::GetDevice();

				wi::renderer::BindCameraCB(
					camera_reflection,
					camera_reflection_previous,
					camera_reflection,
					cmd
				);

				device->EventBegin("Planar reflections Z-Prepass", cmd);
				auto range = wi::profiler::BeginRangeGPU("Planar Reflections Z-Prepass", cmd);

				RenderPassImage rp[] = {
					RenderPassImage::DepthStencil(
						&depthBuffer_Reflection,
						RenderPassImage::LoadOp::CLEAR,
						RenderPassImage::StoreOp::STORE,
						ResourceState::SHADER_RESOURCE,
						ResourceState::DEPTHSTENCIL,
						ResourceState::SHADER_RESOURCE
					)
				};
				device->RenderPassBegin(rp, arraysize(rp), cmd);

				Viewport vp;
				vp.width = (float)depthBuffer_Reflection.GetDesc().width;
				vp.height = (float)depthBuffer_Reflection.GetDesc().height;
				vp.min_depth = 0;
				vp.max_depth = 1;
				device->BindViewports(1, &vp, cmd);

				wi::renderer::DrawScene(
					visibility_reflection,
					RENDERPASS_PREPASS_DEPTHONLY,
					cmd,
					wi::renderer::DRAWSCENE_OPAQUE |
					wi::renderer::DRAWSCENE_IMPOSTOR |
					wi::renderer::DRAWSCENE_HAIRPARTICLE |
					wi::renderer::DRAWSCENE_SKIP_PLANAR_REFLECTION_OBJECTS
				);

				// MODIFY: the custom CDLOD terrain writes its depth here too, exactly as it does in
				// the main Z-prepass. Without it the colour pass below (GREATER_EQUAL against the
				// loaded prepass depth) would have no ground depth to test against and the land
				// would punch through the objects already drawn in front of it.
				if (cdlodTerrainReflectionPrepassCallback)
				{
					cdlodTerrainReflectionPrepassCallback(cmd);
				}

				device->RenderPassEnd(cmd);

				wi::renderer::ResolveMSAADepthBuffer(depthBuffer_Reflection_resolved, depthBuffer_Reflection, cmd);

				if (scene->weather.IsRealisticSky() && scene->weather.IsRealisticSkyAerialPerspective())
				{
					wi::renderer::Postprocess_AerialPerspective(
						aerialperspectiveResources_reflection,
						cmd
					);
				}

				wi::profiler::EndRange(range); // Planar Reflections
				device->EventEnd(cmd);

			});

			// Planar reflections color pass:
			cmd = device->BeginCommandList();
			wi::jobsystem::Execute(ctx, [cmd, this](wi::jobsystem::JobArgs args) {

				GraphicsDevice* device = wi::graphics::GetDevice();

				wi::renderer::BindCameraCB(
					camera_reflection,
					camera_reflection_previous,
					camera_reflection,
					cmd
				);

				wi::renderer::ComputeTiledLightCulling(
					tiledLightResources_planarReflection,
					visibility_reflection,
					Texture(),
					cmd
				);

				if (scene->weather.IsVolumetricClouds())
				{
					wi::renderer::Postprocess_VolumetricClouds(
						volumetriccloudResources_reflection,
						cmd,
						camera_reflection,
						camera_reflection_previous,
						camera_reflection,
						wi::renderer::GetTemporalAAEnabled() || getFSR2Enabled(),
						scene->weather.volumetricCloudsWeatherMapFirst.IsValid() ? &scene->weather.volumetricCloudsWeatherMapFirst.GetTexture() : nullptr,
						scene->weather.volumetricCloudsWeatherMapSecond.IsValid() ? &scene->weather.volumetricCloudsWeatherMapSecond.GetTexture() : nullptr
					);
				}

				device->EventBegin("Planar reflections", cmd);
				auto range = wi::profiler::BeginRangeGPU("Planar Reflections", cmd);

				// MODIFY (socrep perf): single-sample reflection (reflectionSampleCount = 1) renders
				// straight into mip 0 of rtReflection_resolved — no MSAA target, no colour resolve.
				if (rtReflection.IsValid())
				{
					RenderPassImage rp[] = {
						RenderPassImage::RenderTarget(
							&rtReflection,
							RenderPassImage::LoadOp::CLEAR,
							RenderPassImage::StoreOp::DONTCARE,
							ResourceState::RENDERTARGET,
							ResourceState::RENDERTARGET
						),
						// MODIFY: explicit subresource 0 (= mip 0, created by CreateMipgenSubresources).
						// The default -1 resolves through the FULL-resource SRV, and with a mip chain
						// the backend then emits one resolve per mip — into subresources the 4x MSAA
						// source does not have. Only mip 0 is ever resolved; 1..N come from
						// GenerateMipChain right after the pass.
						RenderPassImage::Resolve(&rtReflection_resolved,
							ResourceState::SHADER_RESOURCE, ResourceState::SHADER_RESOURCE, 0),
						RenderPassImage::DepthStencil(
							&depthBuffer_Reflection,
							RenderPassImage::LoadOp::LOAD,
							RenderPassImage::StoreOp::STORE,
							ResourceState::SHADER_RESOURCE,
							ResourceState::DEPTHSTENCIL,
							ResourceState::SHADER_RESOURCE
						),
					};
					device->RenderPassBegin(rp, arraysize(rp), cmd);
				}
				else
				{
					RenderPassImage rp[] = {
						RenderPassImage::RenderTarget(
							&rtReflection_resolved,
							RenderPassImage::LoadOp::CLEAR,
							RenderPassImage::StoreOp::STORE,
							ResourceState::SHADER_RESOURCE,
							ResourceState::SHADER_RESOURCE
						),
						RenderPassImage::DepthStencil(
							&depthBuffer_Reflection,
							RenderPassImage::LoadOp::LOAD,
							RenderPassImage::StoreOp::STORE,
							ResourceState::SHADER_RESOURCE,
							ResourceState::DEPTHSTENCIL,
							ResourceState::SHADER_RESOURCE
						),
					};
					device->RenderPassBegin(rp, arraysize(rp), cmd);
				}

				Viewport vp;
				vp.width = (float)depthBuffer_Reflection.GetDesc().width;
				vp.height = (float)depthBuffer_Reflection.GetDesc().height;
				vp.min_depth = 0;
				vp.max_depth = 1;
				device->BindViewports(1, &vp, cmd);

				wi::renderer::DrawScene(
					visibility_reflection,
					RENDERPASS_MAIN,
					cmd,
					wi::renderer::DRAWSCENE_OPAQUE |
					wi::renderer::DRAWSCENE_ROADS | // roads left FILTER_OPAQUE — keep them in reflections
					wi::renderer::DRAWSCENE_IMPOSTOR |
					wi::renderer::DRAWSCENE_HAIRPARTICLE |
					wi::renderer::DRAWSCENE_SKIP_PLANAR_REFLECTION_OBJECTS
				);

				// MODIFY: custom CDLOD terrain into the reflection colour pass. Placed between the
				// opaque scene and the sky, mirroring the main frame's order (terrain draws after
				// DrawScene there too) — its GREATER_EQUAL depth state re-tests against the
				// reflection Z-prepass above, so objects standing in front of the land still win.
				// This is what actually puts mountains INTO the water reflection.
				if (cdlodTerrainReflectionRenderCallback)
				{
					cdlodTerrainReflectionRenderCallback(cmd);
				}

				wi::renderer::DrawSky(*scene, cmd);



				wi::renderer::DrawScene(
					visibility_reflection,
					RENDERPASS_MAIN,
					cmd,
					wi::renderer::DRAWSCENE_TRANSPARENT |
					wi::renderer::DRAWSCENE_SKIP_PLANAR_REFLECTION_OBJECTS
				); // separate renderscene, to be drawn after opaque and transparent sort order

				if (scene->weather.IsRealisticSky() && scene->weather.IsRealisticSkyAerialPerspective())
				{
					// Blend Aerial Perspective on top:
					device->EventBegin("Aerial Perspective Reflection Blend", cmd);
					wi::image::Params fx;
					fx.enableFullScreen();
					fx.blendFlag = BLENDMODE_PREMULTIPLIED;
					wi::image::Draw(&aerialperspectiveResources_reflection.texture_output, fx, cmd);
					device->EventEnd(cmd);
				}

				// Blend the volumetric clouds on top:
				//	For planar reflections, we don't use upsample, because there is no linear depth here
				if (scene->weather.IsVolumetricClouds())
				{
					device->EventBegin("Volumetric Clouds Reflection Blend", cmd);
					wi::image::Params fx;
					fx.enableFullScreen();
					fx.blendFlag = BLENDMODE_PREMULTIPLIED;
					wi::image::Draw(&volumetriccloudResources_reflection.texture_reproject[volumetriccloudResources_reflection.GetTemporalOutputIndex()], fx, cmd);
					device->EventEnd(cmd);
				}

				wi::renderer::DrawSoftParticles(visibility_reflection, false, cmd);
				wi::renderer::DrawSpritesAndFonts(*scene, camera_reflection, false, cmd);

				device->RenderPassEnd(cmd);

				// MODIFY: build the reflection's mip chain — the water shaders sample it with a
				// distance-driven LOD (see setReflectionsEnabled). Runs on the already-resolved
				// quarter/half-res target, so it is a handful of tiny dispatches; without it every
				// water pixel would be stuck on mip 0 and the `lod` parameter would do nothing.
				if (rtReflection_resolved.desc.mip_levels > 1)
				{
					wi::renderer::GenerateMipChain(rtReflection_resolved, wi::renderer::MIPGENFILTER_LINEAR, cmd);
				}

				wi::profiler::EndRange(range); // Planar Reflections
				device->EventEnd(cmd);
			});
		}

		// Main camera opaque color pass:
		cmd = device->BeginCommandList();
		device->WaitCommandList(cmd, cmd_maincamera_compute_effects);
		wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {

			GraphicsDevice* device = wi::graphics::GetDevice();
			device->EventBegin("Opaque Scene", cmd);

			wi::renderer::BindCameraCB(
				*camera,
				camera_previous,
				camera_reflection,
				cmd
			);

			if (scene->weather.IsRealisticSky() && scene->weather.IsRealisticSkyAerialPerspective())
			{
				wi::renderer::Postprocess_AerialPerspective(
					aerialperspectiveResources,
					cmd
				);
			}
			if (scene->weather.IsVolumetricClouds() && scene->weather.IsVolumetricCloudsReceiveShadow())
			{
				// When volumetric cloud receives shadow it must be done AFTER shadow maps!
				wi::renderer::Postprocess_VolumetricClouds(
					volumetriccloudResources,
					cmd,
					*camera,
					camera_previous,
					camera_reflection,
					wi::renderer::GetTemporalAAEnabled() || getFSR2Enabled(),
					scene->weather.volumetricCloudsWeatherMapFirst.IsValid() ? &scene->weather.volumetricCloudsWeatherMapFirst.GetTexture() : nullptr,
					scene->weather.volumetricCloudsWeatherMapSecond.IsValid() ? &scene->weather.volumetricCloudsWeatherMapSecond.GetTexture() : nullptr
				);
			}

			if (getRaytracedReflectionEnabled())
			{
				wi::renderer::Postprocess_RTReflection(
					rtreflectionResources,
					*scene,
					rtSSR,
					cmd,
					getRaytracedReflectionsRange(),
					getReflectionRoughnessCutoff()
				);
			}
			if (getRaytracedDiffuseEnabled())
			{
				wi::renderer::Postprocess_RTDiffuse(
					rtdiffuseResources,
					*scene,
					rtRaytracedDiffuse,
					cmd,
					getRaytracedDiffuseRange()
				);
			}
			if (wi::renderer::GetVXGIEnabled())
			{
				wi::renderer::VXGI_Resolve(
					vxgiResources,
					*scene,
					rtLinearDepth,
					cmd
				);
			}

			// Depth buffers were created on COMPUTE queue, so make them available for pixel shaders here:
			{
				GPUBarrier barriers[] = {
					GPUBarrier::Image(&rtLinearDepth, rtLinearDepth.desc.layout, ResourceState::SHADER_RESOURCE),
					GPUBarrier::Image(&depthBuffer_Copy, depthBuffer_Copy.desc.layout, ResourceState::SHADER_RESOURCE),
				};
				device->Barrier(barriers, arraysize(barriers), cmd);
			}

			if (wi::renderer::GetRaytracedShadowsEnabled() || wi::renderer::GetScreenSpaceShadowsEnabled())
			{
				GPUBarrier barrier = GPUBarrier::Image(&rtShadow, rtShadow.desc.layout, ResourceState::SHADER_RESOURCE);
				device->Barrier(&barrier, 1, cmd);
			}

			if (visibility_shading_in_compute)
			{
				wi::renderer::Visibility_Shade(
					visibilityResources,
					rtMain,
					cmd
				);
			}

			Viewport vp;
			vp.width = (float)depthBuffer_Main.GetDesc().width;
			vp.height = (float)depthBuffer_Main.GetDesc().height;
			device->BindViewports(1, &vp, cmd);

			Rect scissor = GetScissorInternalResolution();
			device->BindScissorRects(1, &scissor, cmd);

			if (getOutlineEnabled())
			{
				// Cut off outline source from linear depth:
				device->EventBegin("Outline Source", cmd);

				RenderPassImage rp[] = {
					RenderPassImage::RenderTarget(&rtOutlineSource, RenderPassImage::LoadOp::CLEAR),
					RenderPassImage::DepthStencil(&depthBuffer_Main, RenderPassImage::LoadOp::LOAD)
				};
				device->RenderPassBegin(rp, arraysize(rp), cmd);
				wi::image::Params params;
				params.enableFullScreen();
				params.stencilRefMode = wi::image::STENCILREFMODE_ENGINE;
				params.stencilComp = wi::image::STENCILMODE_EQUAL;
				params.stencilRef = wi::enums::STENCILREF_OUTLINE;
				wi::image::Draw(&rtLinearDepth, params, cmd);
				params.stencilRef = wi::enums::STENCILREF_CUSTOMSHADER_OUTLINE;
				wi::image::Draw(&rtLinearDepth, params, cmd);
				device->RenderPassEnd(cmd);
				device->EventEnd(cmd);
			}

			RenderPassImage rp[4] = {};
			uint32_t rp_count = 0;
			rp[rp_count++] = RenderPassImage::RenderTarget(
				&rtMain_render,
				visibility_shading_in_compute ? RenderPassImage::LoadOp::LOAD : RenderPassImage::LoadOp::CLEAR
			);
			if (getMSAASampleCount() > 1)
			{
				rp[rp_count++] = RenderPassImage::Resolve(&rtMain);
			}
			if (device->CheckCapability(GraphicsDeviceCapability::VARIABLE_RATE_SHADING_TIER2) && rtShadingRate.IsValid())
			{
				rp[rp_count++] = RenderPassImage::ShadingRateSource(&rtShadingRate, ResourceState::UNORDERED_ACCESS, ResourceState::UNORDERED_ACCESS);
			}
			rp[rp_count++] = RenderPassImage::DepthStencil(
				&depthBuffer_Main,
				RenderPassImage::LoadOp::LOAD,
				RenderPassImage::StoreOp::STORE,
				ResourceState::DEPTHSTENCIL,
				ResourceState::DEPTHSTENCIL,
				ResourceState::DEPTHSTENCIL
			);

			// Fallback only: when the depth-prepass callback is active the CDLOD buffers are
			// already uploaded earlier (in the Z-prepass command list), so don't upload twice
			// (would double-step the wetmap sim). Upload here only if the prepass path is off.
			if (cdlodTerrainPrepareCallback && !cdlodTerrainPrepassCallback)
			{
				cdlodTerrainPrepareCallback(cmd);
			}

			// Terrain decal overlay prepare (SelectLODs + UploadBuffers + UpdateMasks)
			if (terrainDecalPrepareCallback)
			{
				terrainDecalPrepareCallback(cmd);
			}
			// Ore overlay prepare: uploads dirty mask textures + binds OreSystemCB at slot 11.
			// Must execute before RenderPassBegin so the CB is live when terrainCDLOD_PS runs.
			if (oreOverlayPrepareCallback)
			{
				oreOverlayPrepareCallback(cmd);
			}
			device->RenderPassBegin(rp, rp_count, cmd, RenderPassFlags::ALLOW_UAV_WRITES);

			if (visibility_shading_in_compute)
			{
				// In visibility compute shading, the impostors must still be drawn using rasterization:
				wi::renderer::DrawScene(
					visibility_main,
					RENDERPASS_MAIN,
					cmd,
					wi::renderer::DRAWSCENE_IMPOSTOR
				);

			}
			else
			{
				auto range = wi::profiler::BeginRangeGPU("Opaque Scene", cmd);

				// Foreground:
				vp.min_depth = 1 - foreground_depth_range;
				vp.max_depth = 1;
				device->BindViewports(1, &vp, cmd);
				wi::renderer::DrawScene(
					visibility_main,
					RENDERPASS_MAIN,
					cmd,
					wi::renderer::DRAWSCENE_OPAQUE |
					wi::renderer::DRAWSCENE_FOREGROUND_ONLY |
					wi::renderer::DRAWSCENE_MAINCAMERA
				);

				// Regular:
				vp.min_depth = 0;
				vp.max_depth = 1;
				device->BindViewports(1, &vp, cmd);
				wi::renderer::DrawScene(
					visibility_main,
					RENDERPASS_MAIN,
					cmd,
					drawscene_flags
				);


				wi::renderer::DrawSky(*scene, cmd);

				wi::profiler::EndRange(range); // Opaque Scene
			}
			// MODIFY DRAW MOON
			wi::renderer::DrawMoon(cmd);

			// NOTE (do not reorder): moving these three callbacks ABOVE DrawScene was tried (so that
			// alpha-blended object fragments would composite against the shaded ground instead of the
			// cleared rtMain) and it CRASHED the device on world load — D3D12 CORRUPTION on
			// CopyTextureRegion, then DXGI_ERROR_DEVICE_REMOVED. The custom terrain's virtual-texture
			// work is sequenced against the object scene, so the ground must stay AFTER it. What needs
			// to blend with the terrain is drawn AFTER the terrain instead — see DRAWSCENE_ROADS below.
			if (cdlodTerrainRenderCallback)
			{
				cdlodTerrainRenderCallback(cmd);
			}

			// MODIFY - socrep far-forest billboards. AFTER the terrain callback on purpose:
			// the CDLOD terrain is what puts the hills into the depth buffer, and the impostors
			// depth-test against them. They write depth themselves, so the road / citizen /
			// aerial-perspective passes below composite against the far forest correctly.
			if (vegetationImpostorRenderCallback)
			{
				vegetationImpostorRenderCallback(cmd);
			}

			// Terrain decal overlay (rendered after CDLOD terrain, before atmospheric effects)
			if (terrainDecalRenderCallback)
			{
				terrainDecalRenderCallback(cmd);
			}

			if (oreOverlayRenderCallback)
			{
				oreOverlayRenderCallback(cmd);
			}

			// Road decks (FILTER_ROAD) — deliberately NOT part of the opaque batch above.
			// They hug the terrain and fade their gravel shoulder into it with a real alpha blend,
			// which only works once the ground is already shaded in rtMain. The terrain is a custom
			// callback that cannot be moved earlier (device-removed crash, see the note above), so
			// the roads are moved later instead: same RENDERPASS_MAIN, same opaque front-to-back
			// sorting, just issued here. Depth from the object prepass is already in place, so cars,
			// buildings and pedestrians standing on the road still occlude it correctly.
			// MODIFY (profiling): the road pass is issued AFTER "Opaque Scene" has already ended
			// (see EndRange above) and before the citizens callback, so no profiler range wrapped
			// it — the whole road deck (a full SDF evaluation for every covered pixel) surfaced in
			// the game's profiler overlay as "[untracked] barriers/bubbles/uncovered" rather than
			// as a pass with a name. Flat sibling range: it nests nothing, so the overlay's
			// per-frame GPU accounting (GameUI::GpuRangeAccum) can still subtract it cleanly.
			{
				auto range_roads = wi::profiler::BeginRangeGPU("Road Decks", cmd);
				wi::renderer::DrawScene(
					visibility_main,
					RENDERPASS_MAIN,
					cmd,
					wi::renderer::DRAWSCENE_ROADS |
					wi::renderer::DRAWSCENE_OCCLUSIONCULLING | // parity with drawscene_flags above
					wi::renderer::DRAWSCENE_MAINCAMERA
				);
				wi::profiler::EndRange(range_roads);
			}

			if (citizensRenderCallback)
			{
				citizensRenderCallback(cmd);
			}

			// Blend Aerial Perspective on top:
			if (scene->weather.IsRealisticSky() && scene->weather.IsRealisticSkyAerialPerspective())
			{
				device->EventBegin("Aerial Perspective Blend", cmd);
				wi::image::Params fx;
				fx.enableFullScreen();
				fx.blendFlag = BLENDMODE_PREMULTIPLIED;
				wi::image::Draw(&aerialperspectiveResources.texture_output, fx, cmd);
				device->EventEnd(cmd);
			}

			// Blend the volumetric clouds on top:
			if (scene->weather.IsVolumetricClouds())
			{
				wi::renderer::Postprocess_VolumetricClouds_Upsample(volumetriccloudResources, cmd);
			}

			RenderOutline(cmd);

			device->RenderPassEnd(cmd);

			if (getMeshBlendEnabled() && visibility_main.IsMeshBlendVisible())
			{
				rp[0].loadop = RenderPassImage::LoadOp::LOAD;
				wi::renderer::PostProcess_MeshBlend_Resolve(meshblendResources, rtMain, rp, rp_count, cmd);
			}

			if (wi::renderer::GetRaytracedShadowsEnabled() || wi::renderer::GetScreenSpaceShadowsEnabled())
			{
				GPUBarrier barrier = GPUBarrier::Image(&rtShadow, ResourceState::SHADER_RESOURCE, rtShadow.desc.layout);
				device->Barrier(&barrier, 1, cmd);
			}

			if (rtAO.IsValid())
			{
				device->Barrier(GPUBarrier::Aliasing(&rtAO, &rtParticleDistortion), cmd);
			}

			device->EventEnd(cmd);
		});

		if (scene->terrains.GetCount() > 0)
		{
			CommandList cmd_allocation_tilerequest = device->BeginCommandList(QUEUE_COMPUTE);
			device->WaitCommandList(cmd_allocation_tilerequest, cmd); // wait for opaque scene
			wi::jobsystem::Execute(ctx, [this, cmd_allocation_tilerequest](wi::jobsystem::JobArgs args) {
				for (size_t i = 0; i < scene->terrains.GetCount(); ++i)
				{
					scene->terrains[i].AllocateVirtualTextureTileRequestsGPU(cmd_allocation_tilerequest);
				}
			});

			CommandList cmd_writeback_tilerequest = device->BeginCommandList(QUEUE_COPY);
			device->WaitCommandList(cmd_writeback_tilerequest, cmd_allocation_tilerequest);
			wi::jobsystem::Execute(ctx, [this, cmd_writeback_tilerequest](wi::jobsystem::JobArgs args) {
				for (size_t i = 0; i < scene->terrains.GetCount(); ++i)
				{
					scene->terrains[i].WritebackTileRequestsGPU(cmd_writeback_tilerequest);
				}
			});
		}

		// Transparents, post processes, etc:
		cmd = device->BeginCommandList();
		if (cmd_ocean.IsValid())
		{
			device->WaitCommandList(cmd, cmd_ocean);
		}
		wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {

			GraphicsDevice* device = wi::graphics::GetDevice();

			wi::renderer::BindCameraCB(
				*camera,
				camera_previous,
				camera_reflection,
				cmd
			);
			wi::renderer::BindCommonResources(cmd);

			RenderLightShafts(cmd);

			RenderVolumetrics(cmd);

			RenderTransparents(cmd);

			// Depth buffers expect a non-pixel shader resource state as they are generated on compute queue:
			{
				GPUBarrier barriers[] = {
					GPUBarrier::Image(&rtLinearDepth, ResourceState::SHADER_RESOURCE, rtLinearDepth.desc.layout),
					GPUBarrier::Image(&depthBuffer_Copy, ResourceState::SHADER_RESOURCE, depthBuffer_Copy.desc.layout),
					GPUBarrier::Image(&debugUAV, ResourceState::UNORDERED_ACCESS, debugUAV.desc.layout),
				};
				device->Barrier(barriers, arraysize(barriers), cmd);
			}
		});

		RenderCameraComponents(ctx);

		cmd = device->BeginCommandList();
		wi::jobsystem::Execute(ctx, [this, cmd](wi::jobsystem::JobArgs args) {
			RenderPostprocessChain(cmd);
			wi::renderer::TextureStreamingReadbackCopy(*scene, cmd);
		});

		RenderPath2D::Render();

		wi::jobsystem::Wait(ctx);

		first_frame = false;
	}

	void RenderPath3D::Compose(CommandList cmd) const
	{
		GraphicsDevice* device = wi::graphics::GetDevice();
		device->EventBegin("RenderPath3D::Compose", cmd);

		wi::image::Params fx;
		fx.blendFlag = BLENDMODE_OPAQUE;
		fx.quality = wi::image::QUALITY_LINEAR;
		fx.enableFullScreen();

		wi::image::Draw(GetLastPostprocessRT(), fx, cmd);

		if (
			wi::renderer::GetDebugLightCulling() ||
			wi::renderer::GetVariableRateShadingClassificationDebug() ||
			wi::renderer::GetSurfelGIDebugEnabled()
			)
		{
			fx.enableFullScreen();
			fx.blendFlag = BLENDMODE_PREMULTIPLIED;
			wi::image::Draw(&debugUAV, fx, cmd);
		}

		device->EventEnd(cmd);

		RenderPath2D::Compose(cmd);
	}

	void RenderPath3D::Stop()
	{
		DeleteGPUResources();
	}

	void RenderPath3D::Start()
	{
		ResizeBuffers();
	}

	void RenderPath3D::RenderAO(CommandList cmd) const
	{
		if (rtAO.IsValid())
		{
			GetDevice()->Barrier(GPUBarrier::Aliasing(&rtParticleDistortion, &rtAO), cmd);
		}

		// ── AO PIPELINE DIAG ─────────────────────────────────────────────────────────
		// Full per-frame state snapshot (throttled ~1/sec) so we can see, from the log alone,
		// whether the requested mode is actually dispatched and whether the resources it reads
		// (rtLinearDepth pyramid + depthBuffer_Copy pyramid) are valid & the expected size.
		if (wi::renderer::g_aoDebugLog)
		{
			static uint32_t s_frame = 0;
			if ((s_frame++ % 60u) == 0u)
			{
				const char* aoNames[] = { "DISABLED", "SSAO", "HBAO", "MSAO", "RTAO" };
				const int m = (int)getAO();
				auto texInfo = [](const wi::graphics::Texture& t) -> std::string {
					if (!t.IsValid()) return "INVALID";
					return std::to_string(t.desc.width) + "x" + std::to_string(t.desc.height) +
						" mips=" + std::to_string(t.desc.mip_levels);
				};
				wi::backlog::post(std::string("[AO][RenderAO] enabled=") + (getAOEnabled() ? "1" : "0") +
					" mode=" + ((m >= 0 && m <= 4) ? aoNames[m] : "?") +
					" power=" + std::to_string(getAOPower()) + " range=" + std::to_string(getAORange()) +
					" | rtAO=" + texInfo(rtAO) +
					" | rtLinearDepth=" + texInfo(rtLinearDepth) +
					" | depthBuffer_Copy=" + texInfo(depthBuffer_Copy) +
					" | terrainDepthSnapshot=" + texInfo(terrainDepthSnapshot),
					wi::backlog::LogLevel::Default);
			}
		}

		if (getAOEnabled())
		{
			// [AO DIAG] Trace the active AO mode once per change.
			{
				static int s_lastAOMode = -999;
				const int aoMode = (int)getAO();
				if (aoMode != s_lastAOMode)
				{
					s_lastAOMode = aoMode;
					const char* aoNames[] = { "DISABLED", "SSAO", "HBAO", "MSAO", "RTAO" };
					const char* nm = (aoMode >= 0 && aoMode <= 4) ? aoNames[aoMode] : "?";
					wi::backlog::post(std::string("[AO][RenderAO] MODE CHANGED -> ") + nm +
						" power=" + std::to_string(getAOPower()) +
						" range=" + std::to_string(getAORange()),
						wi::backlog::LogLevel::Success);
				}
			}
			switch (getAO())
			{
			case AO_SSAO:
				if (wi::renderer::g_aoDebugLog) { static uint32_t c=0; if((c++%60u)==0u) wi::backlog::post("[AO][RenderAO] dispatch -> Postprocess_SSAO"); }
				wi::renderer::Postprocess_SSAO(
					ssaoResources,
					rtLinearDepth,
					rtAO,
					cmd,
					getAORange(),
					getAOSampleCount(),
					getAOPower()
				);
				break;
			case AO_HBAO:
				if (wi::renderer::g_aoDebugLog) { static uint32_t c=0; if((c++%60u)==0u) wi::backlog::post("[AO][RenderAO] dispatch -> Postprocess_HBAO"); }
				wi::renderer::Postprocess_HBAO(
					ssaoResources,
					*camera,
					rtLinearDepth,
					rtAO,
					cmd,
					getAOPower(),
					getAORange()
				);
				break;
			case AO_MSAO:
				if (wi::renderer::g_aoDebugLog) { static uint32_t c=0; if((c++%60u)==0u) wi::backlog::post("[AO][RenderAO] dispatch -> Postprocess_MSAO"); }
				wi::renderer::Postprocess_MSAO(
					msaoResources,
					*camera,
					rtLinearDepth,
					rtAO,
					cmd,
					getAOPower()
				);
				break;
			case AO_RTAO:
				if (wi::renderer::g_aoDebugLog) { static uint32_t c=0; if((c++%60u)==0u) wi::backlog::post("[AO][RenderAO] dispatch -> Postprocess_RTAO"); }
				wi::renderer::Postprocess_RTAO(
					rtaoResources,
					*scene,
					rtLinearDepth,
					rtAO,
					cmd,
					getAORange(),
					getAOPower()
				);
				break;
			case AO_DISABLED:
				break;
			}

			// SSAO/HBAO just wrote rtAO at HALF resolution. Upsample it to full res with a
			// joint-bilateral (depth-aware) pass so consumers get per-pixel AO instead of the
			// half-res 2x2 granularity (surface-sticking dots, stair-stepped silhouettes).
			// Consumers sample rtAO_Full via camera.texture_ao_index when it is valid.
			if (rtAO_Full.IsValid() && rtAO.IsValid() && rtLinearDepth.IsValid() &&
				(getAO() == AO_SSAO || getAO() == AO_HBAO))
			{
				wi::renderer::Postprocess_AO_Upsample(rtAO, rtLinearDepth, rtAO_Full, cmd);
			}
		}
		else if (wi::renderer::g_aoDebugLog)
		{
			static uint32_t c = 0;
			if ((c++ % 120u) == 0u)
				wi::backlog::post("[AO][RenderAO] getAOEnabled()==FALSE -> no AO pass this frame (rtAO stays cleared/aliased)",
					wi::backlog::LogLevel::Warning);
		}
	}
	void RenderPath3D::RenderSSR(CommandList cmd) const
	{
		if (getSSREnabled() && !getRaytracedReflectionEnabled())
		{
			wi::renderer::Postprocess_SSR(
				ssrResources,
				rtSceneCopy,
				rtSSR,
				cmd,
				getReflectionRoughnessCutoff()
			);
		}
	}
	void RenderPath3D::RenderSSGI(CommandList cmd) const
	{
		// Screen-space Radiance Cascades take over the SSGI slot when enabled: they fill rtSSGI (which
		// shading samples via texture_ssgi_index) from the same inputs Wicked's SSGI uses.
		if (wi::renderer::GetRCScreenEnabled() && rtSSGI.IsValid())
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			const XMUINT2 res = GetInternalResolution();
			wi::renderer::RCScreenFrame frame;
			frame.cmd = cmd;
			frame.lineardepth_srv = device->GetDescriptorIndex(&rtLinearDepth, SubresourceType::SRV);
			frame.normal_srv = device->GetDescriptorIndex(&visibilityResources.texture_normals, SubresourceType::SRV);
			frame.color_srv = device->GetDescriptorIndex(&rtSceneCopy, SubresourceType::SRV);
			frame.output_uav = device->GetDescriptorIndex(&rtSSGI, SubresourceType::UAV);
			frame.width = res.x;
			frame.height = res.y;

			// The screen-space cascades write rtSSGI as a UAV; transition it here (the callback only
			// receives descriptors, not the resource) and back to the sampled state afterwards.
			GPUBarrier toUAV = GPUBarrier::Image(&rtSSGI, rtSSGI.desc.layout, ResourceState::UNORDERED_ACCESS);
			device->Barrier(&toUAV, 1, cmd);
			wi::renderer::ProcessRCScreenUpdate(frame);
			GPUBarrier toSRV = GPUBarrier::Image(&rtSSGI, ResourceState::UNORDERED_ACCESS, rtSSGI.desc.layout);
			device->Barrier(&toSRV, 1, cmd);
		}
		else if (getSSGIEnabled())
		{
			wi::renderer::Postprocess_SSGI(
				ssgiResources,
				rtSceneCopy,
				depthBuffer_Copy,
				visibilityResources.texture_normals,
				rtSSGI,
				cmd,
				getSSGIDepthRejection()
			);
		}
	}
	void RenderPath3D::RenderOutline(CommandList cmd) const
	{
		if (getOutlineEnabled())
		{
			wi::renderer::Postprocess_Outline(
				rtOutlineSource,
				cmd,
				getOutlineThreshold(),
				getOutlineThickness(),
				getOutlineColor()
			);
		}
	}

	void RenderPath3D::RenderLightShafts(CommandList cmd) const
	{
		XMVECTOR sunDirection = XMLoadFloat3(&scene->weather.sunDirection);

		if (getLightShaftsEnabled() && XMVectorGetX(XMVector3Dot(sunDirection, camera->GetAt())) > 0)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();

			device->EventBegin("Light Shafts", cmd);

			const Texture* texture_fullres = nullptr;

			// Render sun stencil cutout:
			{
				if (getMSAASampleCount() > 1)
				{
					RenderPassImage rp[] = {
						RenderPassImage::RenderTarget(&rtSun[0], RenderPassImage::LoadOp::CLEAR, RenderPassImage::StoreOp::DONTCARE),
						RenderPassImage::Resolve(&rtSun_resolved),
						RenderPassImage::DepthStencil(
							&depthBuffer_Main,
							RenderPassImage::LoadOp::LOAD,
							RenderPassImage::StoreOp::STORE,
							ResourceState::DEPTHSTENCIL,
							ResourceState::DEPTHSTENCIL,
							ResourceState::DEPTHSTENCIL
						),
					};
					device->RenderPassBegin(rp, arraysize(rp), cmd);
					texture_fullres = &rtSun_resolved;
				}
				else
				{
					RenderPassImage rp[] = {
						RenderPassImage::DepthStencil(
							&depthBuffer_Main,
							RenderPassImage::LoadOp::LOAD,
							RenderPassImage::StoreOp::STORE,
							ResourceState::DEPTHSTENCIL,
							ResourceState::DEPTHSTENCIL,
							ResourceState::DEPTHSTENCIL
						),
						RenderPassImage::RenderTarget(&rtSun[0], RenderPassImage::LoadOp::CLEAR),
					};
					device->RenderPassBegin(rp, arraysize(rp), cmd);
					texture_fullres = &rtSun[0];
				}

				Viewport vp;
				vp.width = (float)depthBuffer_Main.GetDesc().width;
				vp.height = (float)depthBuffer_Main.GetDesc().height;
				device->BindViewports(1, &vp, cmd);

				Rect scissor = GetScissorInternalResolution();
				device->BindScissorRects(1, &scissor, cmd);

				wi::renderer::DrawSun(cmd);

				if (scene->weather.IsVolumetricClouds())
				{
					device->EventBegin("Volumetric cloud occlusion mask", cmd);
					wi::image::Params fx;
					fx.enableFullScreen();
					fx.blendFlag = BLENDMODE_MULTIPLY;
					wi::image::Draw(&volumetriccloudResources.texture_cloudMask, fx, cmd);
					device->EventEnd(cmd);
				}

				device->RenderPassEnd(cmd);



			}

			// Radial blur on the sun:
			{
				XMVECTOR sunPos = XMVector3Project(camera->GetEye() + sunDirection * camera->zFarP, 0, 0,
					1.0f, 1.0f, 0.1f, 1.0f,
					camera->GetProjection(), camera->GetView(), XMMatrixIdentity());
				{
					// Downsample to low res first:
					wi::renderer::Postprocess_Downsample4x(*texture_fullres, rtSun[2], cmd);

					XMFLOAT2 sun;
					XMStoreFloat2(&sun, sunPos);
					wi::renderer::Postprocess_LightShafts(
						rtSun[2],
						rtSun[1],
						cmd,
						sun,
						getLightShaftsStrength()
					);
				}
			}
			device->EventEnd(cmd);
		}

	}
	void RenderPath3D::RenderVolumetrics(CommandList cmd) const
	{
		if (getVolumeLightsEnabled() && visibility_main.IsRequestedVolumetricLights())
		{
			auto range = wi::profiler::BeginRangeGPU("Volumetric Lights", cmd);

			GraphicsDevice* device = wi::graphics::GetDevice();

			RenderPassImage rp[] = {
				RenderPassImage::RenderTarget(&rtVolumetricLights, RenderPassImage::LoadOp::CLEAR),
			};
			device->RenderPassBegin(rp, arraysize(rp), cmd);

			Viewport vp;
			vp.width = (float)rtVolumetricLights.GetDesc().width;
			vp.height = (float)rtVolumetricLights.GetDesc().height;
			device->BindViewports(1, &vp, cmd);

			wi::renderer::DrawVolumeLights(visibility_main, cmd);

			device->RenderPassEnd(cmd);

			wi::profiler::EndRange(range);
		}
	}
	void RenderPath3D::RenderSceneMIPChain(CommandList cmd) const
	{
		GraphicsDevice* device = wi::graphics::GetDevice();

		auto range = wi::profiler::BeginRangeGPU("Scene MIP Chain", cmd);
		device->EventBegin("RenderSceneMIPChain", cmd);

		{
			GPUBarrier barriers[] = {
				GPUBarrier::Aliasing(&rtPrimitiveID, &rtSceneCopy_tmp),
				GPUBarrier::Image(&rtSceneCopy_tmp, rtSceneCopy_tmp.desc.layout, ResourceState::UNORDERED_ACCESS),
			};
			device->Barrier(barriers, arraysize(barriers), cmd);
			device->ClearUAV(&rtSceneCopy_tmp, 0, cmd);
		}

		wi::renderer::Postprocess_Downsample4x(rtMain, rtSceneCopy, cmd);

		device->Barrier(GPUBarrier::Image(&rtSceneCopy_tmp, ResourceState::UNORDERED_ACCESS, rtSceneCopy_tmp.desc.layout), cmd);

		wi::renderer::MIPGEN_OPTIONS mipopt;
		mipopt.gaussian_temp = &rtSceneCopy_tmp;
		wi::renderer::GenerateMipChain(rtSceneCopy, wi::renderer::MIPGENFILTER_GAUSSIAN, cmd, mipopt);

		device->Barrier(GPUBarrier::Aliasing(&rtSceneCopy_tmp, &rtPrimitiveID), cmd);

		device->EventEnd(cmd);
		wi::profiler::EndRange(range);
	}
	void RenderPath3D::RenderTransparents(CommandList cmd) const
	{
		GraphicsDevice* device = wi::graphics::GetDevice();

		// Water ripple rendering:
		if (!scene->waterRipples.empty())
		{
			device->Barrier(GPUBarrier::Aliasing(&rtParticleDistortion, &rtWaterRipple), cmd);
			RenderPassImage rp[] = {
				RenderPassImage::RenderTarget(&rtWaterRipple, RenderPassImage::LoadOp::CLEAR),
			};
			device->RenderPassBegin(rp, arraysize(rp), cmd);

			Viewport vp;
			vp.width = (float)rtWaterRipple.GetDesc().width;
			vp.height = (float)rtWaterRipple.GetDesc().height;
			device->BindViewports(1, &vp, cmd);

			wi::renderer::DrawWaterRipples(visibility_main, cmd);
			device->RenderPassEnd(cmd);
		}

		if (getFSR2Enabled())
		{
			// Save the pre-alpha for FSR2 reactive mask:
			//	Note that rtFSR temp resource is always larger or equal to rtMain, so CopyTexture is used instead of CopyResource!
			GPUBarrier barriers[] = {
				GPUBarrier::Image(&rtMain, rtMain.desc.layout, ResourceState::COPY_SRC),
				GPUBarrier::Image(&rtFSR[1], rtFSR->desc.layout, ResourceState::COPY_DST),
			};
			device->Barrier(barriers, arraysize(barriers), cmd);
			device->CopyTexture(
				&rtFSR[1], 0, 0, 0, 0, 0,
				&rtMain, 0, 0,
				cmd
			);
			for (int i = 0; i < arraysize(barriers); ++i)
			{
				std::swap(barriers[i].image.layout_before, barriers[i].image.layout_after);
			}
			device->Barrier(barriers, arraysize(barriers), cmd);
		}

		Rect scissor = GetScissorInternalResolution();
		device->BindScissorRects(1, &scissor, cmd);

		Viewport vp;
		vp.width = (float)depthBuffer_Main.GetDesc().width;
		vp.height = (float)depthBuffer_Main.GetDesc().height;
		vp.min_depth = 0;
		vp.max_depth = 1;
		device->BindViewports(1, &vp, cmd);

		RenderPassImage rp[3];
		uint32_t rp_count = 0;
		if (getMSAASampleCount() > 1)
		{
			rp[rp_count++] = RenderPassImage::RenderTarget(&rtMain_render, RenderPassImage::LoadOp::LOAD);
			rp[rp_count++] = RenderPassImage::Resolve(&rtMain);
			rp[rp_count++] = RenderPassImage::DepthStencil(
				&depthBuffer_Main,
				RenderPassImage::LoadOp::LOAD,
				RenderPassImage::StoreOp::STORE,
				ResourceState::DEPTHSTENCIL,
				ResourceState::DEPTHSTENCIL,
				ResourceState::DEPTHSTENCIL
			);
		}
		else
		{

			rp[rp_count++] = RenderPassImage::RenderTarget(&rtMain_render, RenderPassImage::LoadOp::LOAD);
			rp[rp_count++] = RenderPassImage::DepthStencil(
				&depthBuffer_Main,
				RenderPassImage::LoadOp::LOAD,
				RenderPassImage::StoreOp::STORE,
				ResourceState::DEPTHSTENCIL,
				ResourceState::DEPTHSTENCIL,
				ResourceState::DEPTHSTENCIL
			);
		}

		// MODIFY: tracks whether rtSceneCopy already holds THIS frame's opaque scene, so the
		// custom-ocean block below does not pay for a second downsample when the engine ocean
		// (which does its own) also ran.
		bool sceneCopyFresh = false;

		// MODIFY (socrep) - NEAR-FIELD WATER REFRACTION copy (see rtWaterRefraction). Full-res,
		// plain CopyResource of rtMain; made before the custom ocean and again before the custom
		// water only if something was drawn into rtMain in between (refrCopyFresh).
		waterNearRefractionIndex = -1;
		bool refrCopyFresh = false;
		auto copyForNearRefraction = [&]() {
			if (!waterNearRefractionRequested || refrCopyFresh)
				return;
			if (!rtWaterRefraction.IsValid() ||
				rtWaterRefraction.desc.width != rtMain.desc.width ||
				rtWaterRefraction.desc.height != rtMain.desc.height ||
				rtWaterRefraction.desc.format != rtMain.desc.format)
			{
				TextureDesc d;
				d.format = rtMain.desc.format;
				d.width = rtMain.desc.width;
				d.height = rtMain.desc.height;
				d.mip_levels = 1;
				d.bind_flags = BindFlag::SHADER_RESOURCE;
				if (!device->CreateTexture(&d, nullptr, &rtWaterRefraction))
				{
					wi::backlog::post("[RenderPath3D::RenderTransparents] rtWaterRefraction creation failed — near-field water refraction off",
						wi::backlog::LogLevel::Error);
					return;
				}
				device->SetName(&rtWaterRefraction, "rtWaterRefraction");
				wi::backlog::post("[RenderPath3D::RenderTransparents] rtWaterRefraction created " +
					std::to_string(d.width) + "x" + std::to_string(d.height), wi::backlog::LogLevel::Default);
			}
			device->EventBegin("Copy scene for near water refraction", cmd);
			GPUBarrier pre[] = {
				GPUBarrier::Image(&rtMain, rtMain.desc.layout, ResourceState::COPY_SRC),
				GPUBarrier::Image(&rtWaterRefraction, rtWaterRefraction.desc.layout, ResourceState::COPY_DST),
			};
			device->Barrier(pre, arraysize(pre), cmd);
			device->CopyResource(&rtWaterRefraction, &rtMain, cmd);
			GPUBarrier post[] = {
				GPUBarrier::Image(&rtMain, ResourceState::COPY_SRC, rtMain.desc.layout),
				GPUBarrier::Image(&rtWaterRefraction, ResourceState::COPY_DST, rtWaterRefraction.desc.layout),
			};
			device->Barrier(post, arraysize(post), cmd);
			device->EventEnd(cmd);
			waterNearRefractionIndex = device->GetDescriptorIndex(&rtWaterRefraction, SubresourceType::SRV);
			refrCopyFresh = true;
		};

		// Draw only the ocean first, fog and lightshafts will be blended on top:
		if (scene->weather.IsOceanEnabled() && scene->ocean.IsValid() && (!scene->ocean.IsOccluded() || !wi::renderer::GetOcclusionCullingEnabled()))
		{
			device->EventBegin("Copy scene tex only mip0 for ocean", cmd);
			wi::renderer::Postprocess_Downsample4x(rtMain, rtSceneCopy, cmd);
			sceneCopyFresh = true;
			device->EventEnd(cmd);

			device->RenderPassBegin(rp, rp_count, cmd);

			wi::renderer::DrawScene(
				visibility_main,
				RENDERPASS_MAIN,
				cmd,
				wi::renderer::DRAWSCENE_OCEAN
			);

			device->RenderPassEnd(cmd);
		}

		if (oceanRenderCallback)
		{
			// MODIFY: refresh rtSceneCopy for the CUSTOM ocean too.
			// The downsample above lives inside the engine-ocean branch, which never runs when
			// the game supplies its own ocean (weather.IsOceanEnabled() == false). The custom
			// ocean PS still reads camera.texture_refraction_index (== rtSceneCopy) for
			// refraction — and now for screen-space reflections as well — so without this it
			// sampled the copy made for the WATER pass further down, i.e. a full frame old and
			// already containing last frame's water/ocean surface.
			if (!sceneCopyFresh)
			{
				device->EventBegin("Copy scene for custom ocean refraction/SSR", cmd);
				wi::renderer::Postprocess_Downsample4x(rtMain, rtSceneCopy, cmd);
				sceneCopyFresh = true;
				device->EventEnd(cmd);
			}

			copyForNearRefraction(); // before the CB update: it publishes waterNearRefractionIndex

			device->EventBegin("Update Ocean Constants", cmd);
			if (oceanUpdateCallback)
				oceanUpdateCallback(cmd);
			device->EventEnd(cmd);

			device->RenderPassBegin(rp, rp_count, cmd);

			Viewport vp;
			vp.width  = (float)depthBuffer_Main.GetDesc().width;
			vp.height = (float)depthBuffer_Main.GetDesc().height;
			vp.min_depth = 0;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);

			wi::renderer::BindCameraCB(*camera, camera_previous, camera_reflection, cmd);

			oceanRenderCallback(cmd);

			device->RenderPassEnd(cmd);
			refrCopyFresh = false; // the sea is in rtMain now
		}

		// (socrep 2026-10-06) The cloud layer used to be drawn HERE, before snow and the custom
		// water, "so all composite over it". That is only right for things BEHIND the cloud deck.
		// The cloud pass has no depth test (it clamps its march to the opaque depth copy instead),
		// so snow and water — drawn after it with plain alpha blending — painted straight over any
		// cloud lying between them and the camera: from a high strategy camera, lakes and rivers
		// showed THROUGH the clouds. It now runs after the water block below.

		if (snowRenderCallback)
		{
			device->EventBegin("Update Snow Constants", cmd);
			if (snowUpdateCallback)
			{
				snowUpdateCallback(cmd);
			}
			device->EventEnd(cmd);

			device->RenderPassBegin(rp, rp_count, cmd);

			Viewport vp;
			vp.width = (float)depthBuffer_Main.GetDesc().width;
			vp.height = (float)depthBuffer_Main.GetDesc().height;
			vp.min_depth = 0;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);

			wi::renderer::BindCameraCB(*camera, camera_previous, camera_reflection, cmd);

			snowRenderCallback(cmd);


			device->RenderPassEnd(cmd);
			refrCopyFresh = false; // snow on a lake bed must show through the water

		}

		if (customWaterRenderCallback)
		{
			// Ensure rtSceneCopy contains current frame's opaque scene for water refraction.
			// Without this, water samples stale prev-frame refraction texture.
			device->EventBegin("Copy scene for water refraction", cmd);
			wi::renderer::Postprocess_Downsample4x(rtMain, rtSceneCopy, cmd);
			device->EventEnd(cmd);

			copyForNearRefraction(); // no-op when still fresh from the ocean copy

			device->EventBegin("Update Water Constants", cmd);
			if (customWaterUpdateCallback)
			{
				customWaterUpdateCallback(cmd);
			}
			device->EventEnd(cmd);

			device->RenderPassBegin(rp, rp_count, cmd);

			// Bind viewport
			Viewport vp;
			vp.width = (float)depthBuffer_Main.GetDesc().width;
			vp.height = (float)depthBuffer_Main.GetDesc().height;
			vp.min_depth = 0;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);

			// Bind camera
			wi::renderer::BindCameraCB(*camera, camera_previous, camera_reflection, cmd);

			customWaterRenderCallback(cmd);



			device->RenderPassEnd(cmd);
		}

		// Clouds AFTER ocean, snow and water (socrep 2026-10-06): a flat-slab raymarch whose PS
		// clamps the march to the opaque scene depth (terrain via the Z-prepass). Composited last,
		// it lies over every surface the deck is in front of — the ocean, the snow shell and the
		// dynamic water included — while those surfaces still never draw over it. The water's
		// refraction copy (taken right before the water pass) therefore no longer contains clouds
		// either, which is correct: nothing under the water surface can show a cloud.
		if (cloudRenderCallback)
		{
			static bool s_cloudOrderLogged = false;
			if (!s_cloudOrderLogged)
			{
				s_cloudOrderLogged = true;
				wi::backlog::post("[RenderPath3D::Render] composite order: ocean -> snow -> water -> CLOUDS "
				                  "(clouds last: water/snow no longer draw over the cloud deck)",
				                  wi::backlog::LogLevel::Default);
			}

			device->EventBegin("Update Cloud Constants", cmd);
			if (cloudUpdateCallback)
			{
				cloudUpdateCallback(cmd);
			}
			device->EventEnd(cmd);

			device->RenderPassBegin(rp, rp_count, cmd);

			Viewport vp;
			vp.width = (float)depthBuffer_Main.GetDesc().width;
			vp.height = (float)depthBuffer_Main.GetDesc().height;
			vp.min_depth = 0;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);

			wi::renderer::BindCameraCB(*camera, camera_previous, camera_reflection, cmd);

			cloudRenderCallback(cmd);

			device->RenderPassEnd(cmd);
		}
		if (visibility_main.IsTransparentsVisible())
		{
			RenderSceneMIPChain(cmd);
		}

		device->RenderPassBegin(rp, rp_count, cmd);

		// Note: volumetrics and light shafts are blended before transparent scene, because they used depth of the opaques
		//	But the ocean is special, because it does have depth for them implicitly computed from ocean plane

		if (getVolumeLightsEnabled() && visibility_main.IsRequestedVolumetricLights())
		{
			device->EventBegin("Contribute Volumetric Lights", cmd);
			wi::renderer::Postprocess_Upsample_Bilateral(
				rtVolumetricLights,
				rtLinearDepth,
				rtMain,
				cmd,
				true,
				1.5f
			);
			device->EventEnd(cmd);
		}

		XMVECTOR sunDirection = XMLoadFloat3(&scene->weather.sunDirection);
		if (getLightShaftsEnabled() && XMVectorGetX(XMVector3Dot(sunDirection, camera->GetAt())) > 0)
		{
			device->EventBegin("Contribute LightShafts", cmd);
			wi::image::Params fx;
			fx.enableFullScreen();
			fx.blendFlag = BLENDMODE_ADDITIVE;
			wi::image::Draw(&rtSun[1], fx, cmd);
			device->EventEnd(cmd);
		}

		// Transparent scene
		if (visibility_main.IsTransparentsVisible())
		{
			auto range = wi::profiler::BeginRangeGPU("Transparent Scene", cmd);
			device->EventBegin("Transparent Scene", cmd);

			// Regular:
			vp.min_depth = 0;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);
			wi::renderer::DrawScene(
				visibility_main,
				RENDERPASS_MAIN,
				cmd,
				wi::renderer::DRAWSCENE_TRANSPARENT |
				wi::renderer::DRAWSCENE_TESSELLATION |
				wi::renderer::DRAWSCENE_OCCLUSIONCULLING |
				wi::renderer::DRAWSCENE_MAINCAMERA
			);

			// Foreground:
			vp.min_depth = 1 - foreground_depth_range;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);
			wi::renderer::DrawScene(
				visibility_main,
				RENDERPASS_MAIN,
				cmd,
				wi::renderer::DRAWSCENE_TRANSPARENT |
				wi::renderer::DRAWSCENE_FOREGROUND_ONLY |
				wi::renderer::DRAWSCENE_MAINCAMERA
			);

			// Reset normal viewport:
			vp.min_depth = 0;
			vp.max_depth = 1;
			device->BindViewports(1, &vp, cmd);

			device->EventEnd(cmd);
			wi::profiler::EndRange(range); // Transparent Scene
		}

		// Wire rendering (power lines): drawn here so it correctly composites over both
		// opaque AND transparent geometry. The depth buffer has all opaque+transparent
		// depths by this point, so the GREATER test against buildings/vehicles is correct.
		if (wireRenderCallback)
		{
			wireRenderCallback(cmd);
		}

		wi::renderer::DrawDebugWorld(*scene, *camera, *this, cmd);

		// MODIFY - custom visual-feedback overlay (brush discs, selection glows, AA ribbons)
		if (vizRenderCallback)
		{
			device->EventBegin("SocViz Overlay", cmd);
			vizRenderCallback(cmd);
			device->EventEnd(cmd);
		}

		wi::renderer::DrawLightVisualizers(visibility_main, cmd);

		wi::renderer::DrawSoftParticles(visibility_main, false, cmd);
		wi::renderer::DrawSpritesAndFonts(*scene, *camera, false, cmd);

		if (getLensFlareEnabled())
		{
			wi::renderer::DrawLensFlares(
				visibility_main,
				cmd,
				scene->weather.IsVolumetricClouds() ? &volumetriccloudResources.texture_cloudMask : nullptr
			);
		}

		device->RenderPassEnd(cmd);

		// Distortion particles:
		{
			if (rtWaterRipple.IsValid())
			{
				device->Barrier(GPUBarrier::Aliasing(&rtWaterRipple, &rtParticleDistortion), cmd);
			}

			if (getMSAASampleCount() > 1)
			{
				RenderPassImage rp[] = {
					RenderPassImage::RenderTarget(&rtParticleDistortion_render, RenderPassImage::LoadOp::CLEAR),
					RenderPassImage::Resolve(&rtParticleDistortion),
					RenderPassImage::DepthStencil(
						&depthBuffer_Main,
						RenderPassImage::LoadOp::LOAD,
						RenderPassImage::StoreOp::STORE,
						ResourceState::DEPTHSTENCIL,
						ResourceState::DEPTHSTENCIL,
						ResourceState::DEPTHSTENCIL
					),
				};
				device->RenderPassBegin(rp, arraysize(rp), cmd);
			}
			else
			{
				RenderPassImage rp[] = {
					RenderPassImage::RenderTarget(&rtParticleDistortion, RenderPassImage::LoadOp::CLEAR),
					RenderPassImage::DepthStencil(
						&depthBuffer_Main,
						RenderPassImage::LoadOp::LOAD,
						RenderPassImage::StoreOp::STORE,
						ResourceState::DEPTHSTENCIL,
						ResourceState::DEPTHSTENCIL,
						ResourceState::DEPTHSTENCIL
					),
				};
				device->RenderPassBegin(rp, arraysize(rp), cmd);
			}

			Viewport vp;
			vp.width = (float)rtParticleDistortion.GetDesc().width;
			vp.height = (float)rtParticleDistortion.GetDesc().height;
			device->BindViewports(1, &vp, cmd);

			wi::renderer::DrawSoftParticles(visibility_main, true, cmd);
			wi::renderer::DrawSpritesAndFonts(*scene, *camera, true, cmd);

			device->RenderPassEnd(cmd);
		}

		wi::renderer::Postprocess_Downsample4x(rtMain, rtSceneCopy, cmd);
	}
	void RenderPath3D::RenderPostprocessChain(CommandList cmd) const
	{
		GraphicsDevice* device = wi::graphics::GetDevice();

		wi::renderer::BindCommonResources(cmd);
		wi::renderer::BindCameraCB(*camera, camera_previous, camera_reflection, cmd);

		const Texture* rt_first = nullptr; // not ping-ponged with read / write
		const Texture* rt_read = &rtMain;
		const Texture* rt_write = &rtPostprocess;

		// rtPostprocess aliasing transition:
		{
			GPUBarrier barriers[] = {
				GPUBarrier::Aliasing(&rtPrimitiveID, &rtPostprocess),
				GPUBarrier::Image(&rtPostprocess, rtPostprocess.desc.layout, ResourceState::UNORDERED_ACCESS),
			};
			device->Barrier(barriers, arraysize(barriers), cmd);
			device->ClearUAV(&rtPostprocess, 0, cmd);
			device->Barrier(GPUBarrier::Image(&rtPostprocess, ResourceState::UNORDERED_ACCESS, rtPostprocess.desc.layout), cmd);
		}

		// MODIFY (socrep): final-scene depth for depth-based custom passes. The camera depth
		// (texture_depth_index = depthBuffer_Copy) is resolved from the Z-prepass, so it never
		// contains the main colour pass's far-forest billboards / water / snow — a crown against
		// the sky read as sky (depth 0) and lost its aerial haze. Snapshot depthBuffer_Main here,
		// after light shafts / volumetrics / transparents are done with it (it sits in
		// DEPTHSTENCIL state, the same entry state TerrainDepth_Snapshot expects in the prepass).
		// Declared before the HDR block so the LDR custom loop below can hand it out too.
		bool needs_final_depth = false;
		for (auto& x : custom_post_processes)
		{
			needs_final_depth = needs_final_depth || x.needs_final_depth;
		}
		if (needs_final_depth && rtPostprocessDepth.IsValid() && depthBuffer_Main.IsValid())
		{
			wi::renderer::TerrainDepth_Snapshot(depthBuffer_Main, rtPostprocessDepth, cmd);
		}
		const Texture* final_depth =
			(needs_final_depth && rtPostprocessDepth.IsValid()) ? &rtPostprocessDepth : nullptr;

		// 1.) HDR post process chain
		{
			if (getFSR2Enabled() && fsr2Resources.IsValid())
			{
				wi::renderer::Postprocess_FSR2(
					fsr2Resources,
					*camera,
					rtFSR[1],
					*rt_read,
					depthBuffer_Copy,
					rtVelocity,
					rtFSR[0],
					cmd,
					scene->dt,
					getFSR2Sharpness()
				);

				// rebind these, because FSR2 binds other things to those constant buffers:
				wi::renderer::BindCameraCB(
					*camera,
					camera_previous,
					camera_reflection,
					cmd
				);
				wi::renderer::BindCommonResources(cmd);

				rt_read = &rtFSR[0];
				rt_write = &rtFSR[1];
			}
			else if (wi::renderer::GetTemporalAAEnabled() && !wi::renderer::GetTemporalAADebugEnabled() && temporalAAResources.IsValid())
			{
				wi::renderer::Postprocess_TemporalAA(
					temporalAAResources,
					*rt_read,
					cmd
				);
				rt_first = temporalAAResources.GetCurrent();
			}

			if (scene->weather.IsOceanEnabled())
			{
				wi::renderer::Postprocess_Underwater(
					rt_first == nullptr ? *rt_read : *rt_first,
					*rt_write,
					cmd
				);

				rt_first = nullptr;
				std::swap(rt_read, rt_write);
			}

			for (auto& x : custom_post_processes)
			{
				if (x.stage == CustomPostprocess::Stage::BeforeTonemap)
				{
					wi::renderer::Postprocess_Custom(
						x.computeshader,
						rt_first == nullptr ? *rt_read : *rt_first,
						*rt_write,
						cmd,
						x.params0,
						x.params1,
						x.name.c_str(),
						x.needs_final_depth ? final_depth : nullptr
					);

					rt_first = nullptr;
					std::swap(rt_read, rt_write);
				}
			}

			if (getDepthOfFieldEnabled() && camera->aperture_size > 0.001f && getDepthOfFieldStrength() > 0.001f && depthoffieldResources.IsValid())
			{
				wi::renderer::Postprocess_DepthOfField(
					depthoffieldResources,
					rt_first == nullptr ? *rt_read : *rt_first,
					*rt_write,
					cmd,
					getDepthOfFieldStrength()
				);

				rt_first = nullptr;
				std::swap(rt_read, rt_write);
			}

			if (getMotionBlurEnabled() && getMotionBlurStrength() > 0 && motionblurResources.IsValid())
			{
				wi::renderer::Postprocess_MotionBlur(
					scene->dt,
					motionblurResources,
					rt_first == nullptr ? *rt_read : *rt_first,
					*rt_write,
					cmd,
					getMotionBlurStrength()
				);

				rt_first = nullptr;
				std::swap(rt_read, rt_write);
			}
		}

		// 2.) Tone mapping HDR -> LDR
		{
			// Bloom and eye adaption is not part of post process "chain",
			//	because they will be applied to the screen in tonemap
			if (getEyeAdaptionEnabled())
			{
				wi::renderer::ComputeLuminance(
					luminanceResources,
					rt_first == nullptr ? *rt_read : *rt_first,
					cmd,
					getEyeAdaptionRate(),
					getEyeAdaptionKey()
				);
			}
			if (getBloomEnabled())
			{
				wi::renderer::ComputeBloom(
					bloomResources,
					rt_first == nullptr ? *rt_read : *rt_first,
					cmd,
					getBloomThreshold(),
					getExposure(),
					getEyeAdaptionEnabled() ? &luminanceResources.luminance : nullptr
				);
			}

			wi::renderer::Postprocess_Tonemap(
				rt_first == nullptr ? *rt_read : *rt_first,
				*rt_write,
				cmd,
				getExposure(),
				getBrightness(),
				getContrast(),
				getSaturation(),
				getDitherEnabled(),
				getColorGradingEnabled() ? (scene->weather.colorGradingMap.IsValid() ? &scene->weather.colorGradingMap.GetTexture() : nullptr) : nullptr,
				&rtParticleDistortion,
				getEyeAdaptionEnabled() ? &luminanceResources.luminance : nullptr,
				getBloomEnabled() ? &bloomResources.texture_bloom : nullptr,
				colorspace,
				getTonemap(),
				&distortion_overlay,
				getHDRCalibration()
			);

			rt_first = nullptr;
			std::swap(rt_read, rt_write);
		}

			// 3.) LDR post process chain
			{
				for (auto& x : custom_post_processes)
				{
					if (x.stage == CustomPostprocess::Stage::AfterTonemap)
					{
						wi::renderer::Postprocess_Custom(
							x.computeshader,
							*rt_read,
							*rt_write,
							cmd,
							x.params0,
							x.params1,
							x.name.c_str(),
							x.needs_final_depth ? final_depth : nullptr
						);

						std::swap(rt_read, rt_write);
					}
				}

			if (getSharpenFilterEnabled())
			{
				wi::renderer::Postprocess_Sharpen(*rt_read, *rt_write, cmd, getSharpenFilterAmount());

				std::swap(rt_read, rt_write);
			}

			if (getFXAAEnabled())
			{
				wi::renderer::Postprocess_FXAA(*rt_read, *rt_write, cmd);

				std::swap(rt_read, rt_write);
			}

			if (getChromaticAberrationEnabled())
			{
				wi::renderer::Postprocess_Chromatic_Aberration(*rt_read, *rt_write, cmd, getChromaticAberrationAmount());

				std::swap(rt_read, rt_write);
			}

			if (getCRTFilterEnabled())
			{
				wi::renderer::Postprocess_CRT(*rt_read, *rt_write, cmd, 0, 0, true);

				std::swap(rt_read, rt_write);
			}

			lastPostprocessRT = rt_read;

			// GUI Background blurring:
			{
				auto range = wi::profiler::BeginRangeGPU("GUI Background Blur", cmd);
				device->EventBegin("GUI Background Blur", cmd);
				bool hdrToSRGB = colorspace != ColorSpace::SRGB;
				wi::renderer::Postprocess_Downsample4x(*rt_read, rtGUIBlurredBackground[0], cmd, hdrToSRGB);
				wi::renderer::Postprocess_Downsample4x(rtGUIBlurredBackground[0], rtGUIBlurredBackground[2], cmd);
				wi::renderer::Postprocess_Blur_Gaussian(rtGUIBlurredBackground[2], rtGUIBlurredBackground[1], rtGUIBlurredBackground[2], cmd, -1, -1, true);
				device->EventEnd(cmd);
				wi::profiler::EndRange(range);
			}

			if (rtFSR[0].IsValid() && getFSREnabled())
			{
				wi::renderer::Postprocess_FSR(*rt_read, rtFSR[1], rtFSR[0], cmd, getFSRSharpness());
				lastPostprocessRT = &rtFSR[0];
			}
		}
	}

	void RenderPath3D::RenderCameraComponents(wi::jobsystem::context& ctx) const
	{
		// Render-to-texture camera components:
		for (uint32_t i = 0; i < scene->cameras.GetCount() && getSceneUpdateEnabled(); ++i)
		{
			wi::scene::CameraComponent& camera = scene->cameras[i];
			if (camera.render_to_texture.resolution.x == 0 || camera.render_to_texture.resolution.y == 0)
			{
				camera.render_to_texture = {};
				continue;
			}

			GraphicsDevice* device = GetDevice();
			CommandList cmd = device->BeginCommandList();

			if (!camera.render_to_texture.rendertarget_render.IsValid() ||
				camera.render_to_texture.rendertarget_render.desc.width != camera.render_to_texture.resolution.x ||
				camera.render_to_texture.rendertarget_render.desc.height != camera.render_to_texture.resolution.y ||
				camera.render_to_texture.rendertarget_MSAA.desc.sample_count != camera.render_to_texture.sample_count
				)
			{
				TextureDesc desc;
				desc.width = camera.render_to_texture.resolution.x;
				desc.height = camera.render_to_texture.resolution.y;
				desc.format = wi::renderer::format_rendertarget_main;
				desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
				desc.mip_levels = 0;
				bool success = device->CreateTexture(&desc, nullptr, &camera.render_to_texture.rendertarget_render);
				assert(success);
				device->SetName(&camera.render_to_texture.rendertarget_render, "CameraComponent::RenderToTexture::rendertarget_render");
				success = device->CreateTexture(&desc, nullptr, &camera.render_to_texture.rendertarget_display);
				assert(success);
				device->SetName(&camera.render_to_texture.rendertarget_display, "CameraComponent::RenderToTexture::rendertarget_display");

				for (uint32_t i = 0; i < camera.render_to_texture.rendertarget_render.desc.mip_levels; ++i)
				{
					int subresource_index;
					subresource_index = device->CreateSubresource(&camera.render_to_texture.rendertarget_render, SubresourceType::SRV, 0, 1, i, 1);
					assert(subresource_index == i);
					subresource_index = device->CreateSubresource(&camera.render_to_texture.rendertarget_display, SubresourceType::SRV, 0, 1, i, 1);
					assert(subresource_index == i);
					subresource_index = device->CreateSubresource(&camera.render_to_texture.rendertarget_render, SubresourceType::UAV, 0, 1, i, 1);
					assert(subresource_index == i);
					subresource_index = device->CreateSubresource(&camera.render_to_texture.rendertarget_display, SubresourceType::UAV, 0, 1, i, 1);
					assert(subresource_index == i);
				}

				desc.mip_levels = 1;
				if (camera.render_to_texture.sample_count > 1)
				{
					desc.sample_count = camera.render_to_texture.sample_count;
					desc.layout = ResourceState::RENDERTARGET;
					desc.bind_flags = BindFlag::RENDER_TARGET;
					success = device->CreateTexture(&desc, nullptr, &camera.render_to_texture.rendertarget_MSAA);
					assert(success);
					device->SetName(&camera.render_to_texture.rendertarget_MSAA, "CameraComponent::RenderToTexture::rendertarget_MSAA");
				}
				else
				{
					camera.render_to_texture.rendertarget_MSAA = {};
				}

				desc.format = wi::renderer::format_depthbuffer_main;
				desc.bind_flags = BindFlag::DEPTH_STENCIL | BindFlag::SHADER_RESOURCE;
				desc.layout = ResourceState::SHADER_RESOURCE;
				success = device->CreateTexture(&desc, nullptr, &camera.render_to_texture.depthstencil);
				assert(success);
				device->SetName(&camera.render_to_texture.depthstencil, "CameraComponent::RenderToTexture::depthstencil");

				if (camera.render_to_texture.sample_count > 1)
				{
					desc.sample_count = 1;
					desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
					desc.layout = ResourceState::SHADER_RESOURCE;
					desc.format = Format::R32_FLOAT;
					success = device->CreateTexture(&desc, nullptr, &camera.render_to_texture.depthstencil_resolved);
					assert(success);
					device->SetName(&camera.render_to_texture.depthstencil_resolved, "CameraComponent::RenderToTexture::depthstencil_resolved");
				}
				else
				{
					camera.render_to_texture.depthstencil_resolved = {};
				}

				wi::renderer::TiledLightResources tiledres;
				wi::renderer::CreateTiledLightResources(tiledres, camera.render_to_texture.resolution);
				camera.render_to_texture.tileCount = tiledres.tileCount;
				camera.render_to_texture.entityTiles = tiledres.entityTiles;

				camera.render_to_texture.visibility = std::make_shared<wi::renderer::Visibility>();
			}
			if (getSceneUpdateEnabled())
			{
				std::swap(camera.render_to_texture.rendertarget_render, camera.render_to_texture.rendertarget_display);
			}
			camera.width = (float)camera.render_to_texture.resolution.x;
			camera.height = (float)camera.render_to_texture.resolution.y;
			if (camera.render_to_texture.depthstencil_resolved.IsValid())
			{
				camera.texture_depth_index = device->GetDescriptorIndex(&camera.render_to_texture.depthstencil_resolved, SubresourceType::SRV);
			}
			else
			{
				camera.texture_depth_index = device->GetDescriptorIndex(&camera.render_to_texture.depthstencil, SubresourceType::SRV);
			}
			camera.buffer_entitytiles_index = device->GetDescriptorIndex(&camera.render_to_texture.entityTiles, SubresourceType::SRV);


			wi::jobsystem::Execute(ctx, [this, cmd, i](wi::jobsystem::JobArgs args) {
				GraphicsDevice* device = GetDevice();
				wi::scene::CameraComponent& camera = scene->cameras[i]; // reload, not captured in lambda (alloc)
				wi::renderer::Visibility& visibility = *(wi::renderer::Visibility*)camera.render_to_texture.visibility.get();
				visibility.layerMask = getLayerMask();
				visibility.scene = scene;
				visibility.camera = &camera;
				visibility.flags = wi::renderer::Visibility::ALLOW_OBJECTS;
				visibility.flags |= wi::renderer::Visibility::ALLOW_HAIRS;
				visibility.flags |= wi::renderer::Visibility::ALLOW_LIGHTS;
				visibility.flags |= wi::renderer::Visibility::ALLOW_DECALS;
				visibility.flags |= wi::renderer::Visibility::ALLOW_ENVPROBES;
				wi::renderer::UpdateVisibility(visibility);

				ScopedGPUProfiling("Camera Entity", cmd);
				device->EventBegin("Camera Entity", cmd);
				wi::renderer::BindCommonResources(cmd);
				wi::renderer::BindCameraCB(
					camera,
					camera,
					camera,
					cmd
				);
				Rect scissor;
				scissor.right = (int32_t)camera.render_to_texture.depthstencil.desc.width;
				scissor.bottom = (int32_t)camera.render_to_texture.depthstencil.desc.height;
				device->BindScissorRects(1, &scissor, cmd);
				Viewport vp;
				vp.width = (float)camera.render_to_texture.depthstencil.desc.width;
				vp.height = (float)camera.render_to_texture.depthstencil.desc.height;
				device->BindViewports(1, &vp, cmd);
				// prepass:
				{
					RenderPassImage rp[] = {
						RenderPassImage::DepthStencil(&camera.render_to_texture.depthstencil, RenderPassImage::LoadOp::CLEAR, RenderPassImage::StoreOp::STORE, camera.render_to_texture.depthstencil.desc.layout, ResourceState::DEPTHSTENCIL, ResourceState::SHADER_RESOURCE),
					};
					device->RenderPassBegin(rp, arraysize(rp), cmd);
					wi::renderer::DrawScene(
						visibility,
						RENDERPASS_PREPASS_DEPTHONLY,
						cmd,
						wi::renderer::DRAWSCENE_OPAQUE |
						wi::renderer::DRAWSCENE_IMPOSTOR |
						wi::renderer::DRAWSCENE_HAIRPARTICLE
					);



					device->RenderPassEnd(cmd);
				}
				if (camera.render_to_texture.depthstencil_resolved.IsValid())
				{
					wi::renderer::ResolveMSAADepthBuffer(camera.render_to_texture.depthstencil_resolved, camera.render_to_texture.depthstencil, cmd);
				}
				wi::renderer::TiledLightResources tiledres;
				tiledres.tileCount = camera.render_to_texture.tileCount;
				tiledres.entityTiles = camera.render_to_texture.entityTiles;
				wi::renderer::ComputeTiledLightCulling(tiledres, visibility, {}, cmd);
				// color pass:
				{
					RenderPassImage rp[3];
					uint32_t rp_count = 0;
					if (camera.render_to_texture.rendertarget_MSAA.IsValid())
					{
						rp[rp_count++] = RenderPassImage::RenderTarget(&camera.render_to_texture.rendertarget_MSAA, RenderPassImage::LoadOp::CLEAR, RenderPassImage::StoreOp::DONTCARE, ResourceState::RENDERTARGET, ResourceState::RENDERTARGET);
						rp[rp_count++] = RenderPassImage::Resolve(&camera.render_to_texture.rendertarget_render, ResourceState::SHADER_RESOURCE, ResourceState::SHADER_RESOURCE, 0);
					}
					else
					{
						rp[rp_count++] = RenderPassImage::RenderTarget(&camera.render_to_texture.rendertarget_render, RenderPassImage::LoadOp::CLEAR);
					}
					rp[rp_count++] = RenderPassImage::DepthStencil(&camera.render_to_texture.depthstencil, RenderPassImage::LoadOp::LOAD, RenderPassImage::StoreOp::DONTCARE, ResourceState::SHADER_RESOURCE, ResourceState::DEPTHSTENCIL, camera.render_to_texture.depthstencil.desc.layout);
					device->RenderPassBegin(rp, rp_count, cmd);
					wi::renderer::DrawScene(
						visibility,
						RENDERPASS_MAIN,
						cmd,
						wi::renderer::DRAWSCENE_OPAQUE |
						wi::renderer::DRAWSCENE_IMPOSTOR |
						wi::renderer::DRAWSCENE_HAIRPARTICLE
					);
					wi::renderer::DrawScene(
						visibility,
						RENDERPASS_MAIN,
						cmd,
						wi::renderer::DRAWSCENE_TRANSPARENT
					);
					wi::renderer::DrawSky(*scene, cmd);

					wi::renderer::DrawLightVisualizers(visibility, cmd);
					device->RenderPassEnd(cmd);

					if (camera.IsCRT() && getSceneUpdateEnabled())
					{
						wi::renderer::Postprocess_CRT(camera.render_to_texture.rendertarget_render, camera.render_to_texture.rendertarget_display, cmd, 0.2f, frameCB.time * 100, false);
						std::swap(camera.render_to_texture.rendertarget_render, camera.render_to_texture.rendertarget_display);
					}

					wi::renderer::GenerateMipChain(camera.render_to_texture.rendertarget_render, wi::renderer::MIPGENFILTER_LINEAR, cmd);
				}
				device->EventEnd(cmd);
			});
		}
	}


	void RenderPath3D::setAO(AO value)
	{
		ao = value;

		if (!rtParticleDistortion.IsValid())
			return; // ResizeBuffers hasn't been called yet

		rtAO = {};
		rtAO_Full = {};
		ssaoResources = {};
		msaoResources = {};
		rtaoResources = {};

		if (ao == AO_DISABLED)
		{
			return;
		}

		XMUINT2 internalResolution = GetInternalResolution();
		if (internalResolution.x == 0 || internalResolution.y == 0)
			return;

		TextureDesc desc;
		desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS | BindFlag::RENDER_TARGET; // render target binding for aliasing (in case resource heap tier < 2)
		desc.format = Format::R8_UNORM;
		desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;

		switch (ao)
		{
		case RenderPath3D::AO_SSAO:
		case RenderPath3D::AO_HBAO:
			desc.width = internalResolution.x / 2;
			desc.height = internalResolution.y / 2;
			break;
		case RenderPath3D::AO_MSAO:
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			break;
		case RenderPath3D::AO_RTAO:
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			break;
		default:
			break;
		}

		if (ComputeTextureMemorySizeInBytes(desc) > ComputeTextureMemorySizeInBytes(rtParticleDistortion.desc))
		{
			// There would be resource aliasing error if we proceed like this!
			//	looks like ResizeBuffers() hasn't been called yet for the current internal resolution
			//	if this happens, then ResizeBuffers() will be called next frame probably and then AO resources
			//	will be created successdully
			return;
		}

		switch (ao)
		{
		case RenderPath3D::AO_SSAO:
		case RenderPath3D::AO_HBAO:
			wi::renderer::CreateSSAOResources(ssaoResources, internalResolution);
			break;
		case RenderPath3D::AO_MSAO:
			wi::renderer::CreateMSAOResources(msaoResources, internalResolution);
			break;
		case RenderPath3D::AO_RTAO:
			wi::renderer::CreateRTAOResources(rtaoResources, internalResolution);
			break;
		default:
			break;
		}

		GraphicsDevice* device = wi::graphics::GetDevice();
		assert(ComputeTextureMemorySizeInBytes(desc) <= ComputeTextureMemorySizeInBytes(rtParticleDistortion.desc)); // aliasing check
		device->CreateTexture(&desc, nullptr, &rtAO, &rtParticleDistortion); // aliasing!
		device->SetName(&rtAO, "rtAO");

		// SSAO/HBAO write rtAO at half resolution — allocate the full-res target for the
		// joint-bilateral upsample (Postprocess_AO_Upsample) that consumers actually sample
		// via camera.texture_ao_index. MSAO/RTAO already produce full-res AO directly.
		if (ao == AO_SSAO || ao == AO_HBAO)
		{
			TextureDesc fulldesc;
			fulldesc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			fulldesc.format = Format::R8_UNORM;
			fulldesc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			fulldesc.width = internalResolution.x;
			fulldesc.height = internalResolution.y;
			device->CreateTexture(&fulldesc, nullptr, &rtAO_Full);
			device->SetName(&rtAO_Full, "rtAO_Full");
		}
	}
	void RenderPath3D::setSSREnabled(bool value)
	{
		ssrEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R16G16B16A16_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			device->CreateTexture(&desc, nullptr, &rtSSR);
			device->SetName(&rtSSR, "rtSSR");

			wi::renderer::CreateSSRResources(ssrResources, internalResolution);
		}
		else
		{
			ssrResources = {};
		}
	}
	void RenderPath3D::setSSGIEnabled(bool value)
	{
		ssgiEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R16G16B16A16_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.layout = ResourceState::SHADER_RESOURCE_COMPUTE;
			device->CreateTexture(&desc, nullptr, &rtSSGI);
			device->SetName(&rtSSGI, "rtSSGI");

			wi::renderer::CreateSSGIResources(ssgiResources, internalResolution);
		}
		else
		{
			ssgiResources = {};
		}
	}
	void RenderPath3D::setRaytracedReflectionsEnabled(bool value)
	{
		raytracedReflectionsEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R16G16B16A16_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			device->CreateTexture(&desc, nullptr, &rtSSR);
			device->SetName(&rtSSR, "rtSSR");

			wi::renderer::CreateRTReflectionResources(rtreflectionResources, internalResolution);
		}
		else
		{
			rtreflectionResources = {};
		}
	}
	void RenderPath3D::setRaytracedDiffuseEnabled(bool value)
	{
		raytracedDiffuseEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = Format::R16G16B16A16_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			device->CreateTexture(&desc, nullptr, &rtRaytracedDiffuse);
			device->SetName(&rtRaytracedDiffuse, "rtRaytracedDiffuse");

			wi::renderer::CreateRTDiffuseResources(rtdiffuseResources, internalResolution);
		}
		else
		{
			rtRaytracedDiffuse = {};
			rtdiffuseResources = {};
		}
	}
	void RenderPath3D::setFSREnabled(bool value)
	{
		fsrEnabled = value;

		if (resolutionScale < 1.0f && fsrEnabled)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			if (GetPhysicalWidth() == 0 || GetPhysicalHeight() == 0)
				return;

			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = wi::renderer::format_rendertarget_main;
			desc.width = GetPhysicalWidth();
			desc.height = GetPhysicalHeight();
			device->CreateTexture(&desc, nullptr, &rtFSR[0]);
			device->SetName(&rtFSR[0], "rtFSR[0]");
			device->CreateTexture(&desc, nullptr, &rtFSR[1]);
			device->SetName(&rtFSR[1], "rtFSR[1]");
		}
		else
		{
			if (!getFSR2Enabled())
			{
				// These are used both for FSR and FSR2
				rtFSR[0] = {};
				rtFSR[1] = {};
			}
		}
	}
	void RenderPath3D::setFSR2Enabled(bool value)
	{
		fsr2Enabled = value;

		if (fsr2Enabled)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			if (GetPhysicalWidth() == 0 || GetPhysicalHeight() == 0)
				return;

			XMUINT2 displayResolution = XMUINT2(
				std::max(GetPhysicalWidth(), GetInternalResolution().x),
				std::max(GetPhysicalHeight(), GetInternalResolution().y)
			);

			wi::renderer::CreateFSR2Resources(fsr2Resources, GetInternalResolution(), displayResolution);

			TextureDesc desc;
			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.format = wi::renderer::format_rendertarget_main;
			desc.width = displayResolution.x;
			desc.height = displayResolution.y;
			device->CreateTexture(&desc, nullptr, &rtFSR[0]);
			device->SetName(&rtFSR[0], "rtFSR[0]");
			device->CreateTexture(&desc, nullptr, &rtFSR[1]);
			device->SetName(&rtFSR[1], "rtFSR[1]");
		}
		else
		{
			fsr2Resources = {};
			if (!getFSREnabled())
			{
				// These are used both for FSR and FSR2
				rtFSR[0] = {};
				rtFSR[1] = {};
			}
		}

		// Depending on FSR2 is on/off, these either need to run at display or internal resolution:
		motionblurResources = {};
		depthoffieldResources = {};
	}
	void RenderPath3D::setFSR2Preset(FSR2_Preset preset)
	{
		wi::graphics::SamplerDesc desc = wi::renderer::GetSampler(wi::enums::SAMPLER_OBJECTSHADER)->GetDesc();
		switch (preset)
		{
		default:
		case FSR2_Preset::Quality:
			resolutionScale = 1.0f / 1.5f;
			desc.mip_lod_bias = -1.58f;
			break;
		case FSR2_Preset::Balanced:
			resolutionScale = 1.0f / 1.7f;
			desc.mip_lod_bias = -1.76f;
			break;
		case FSR2_Preset::Performance:
			resolutionScale = 1.0f / 2.0f;
			desc.mip_lod_bias = -2.0f;
			break;
		case FSR2_Preset::Ultra_Performance:
			resolutionScale = 1.0f / 3.0f;
			desc.mip_lod_bias = -2.58f;
			break;
		}
		wi::renderer::ModifyObjectSampler(desc);
	}
	void RenderPath3D::setMotionBlurEnabled(bool value)
	{
		motionBlurEnabled = value;
	}
	void RenderPath3D::setDepthOfFieldEnabled(bool value)
	{
		depthOfFieldEnabled = value;
	}
	void RenderPath3D::setEyeAdaptionEnabled(bool value)
	{
		eyeAdaptionEnabled = value;

		if (value)
		{
			wi::renderer::CreateLuminanceResources(luminanceResources, GetInternalResolution());
		}
		else
		{
			luminanceResources = {};
		}
	}
	void RenderPath3D::setReflectionsEnabled(bool value)
	{
		reflectionsEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			// MODIFY (socrep perf): sample count is reflectionSampleCount (was a hardcoded 4).
			uint32_t reflSamples = reflectionSampleCount >= 8 ? 8u : reflectionSampleCount >= 4 ? 4u
			                     : reflectionSampleCount >= 2 ? 2u : 1u;
			if (reflSamples == 1 && !wi::renderer::IsSingleSampleDepthResolveAvailable())
			{
				// The non-MSAA depth copy shader is missing (no runtime shader compiler) — keep the
				// original 4x MSAA path rather than leave the water with no reflection depth.
				reflSamples = 4;
				wi::backlog::post("[RenderPath3D::setReflectionsEnabled] single-sample reflection requested but "
					"resolveMSAADepthStencilCS_SINGLE_SAMPLE is unavailable — falling back to 4x MSAA",
					wi::backlog::LogLevel::Warning);
			}
			desc.sample_count = reflSamples;
			desc.bind_flags = BindFlag::RENDER_TARGET;
			desc.format = wi::renderer::format_rendertarget_main;
			// MODIFY: divider is configurable (was a hardcoded /4) — see reflectionResolutionDivider.
			const uint32_t reflDiv = std::max(1u, reflectionResolutionDivider);
			desc.width = std::max(1u, internalResolution.x / reflDiv);
			desc.height = std::max(1u, internalResolution.y / reflDiv);
			desc.misc_flags = ResourceMiscFlag::TRANSIENT_ATTACHMENT;
			desc.layout = ResourceState::RENDERTARGET;
			if (reflSamples > 1)
			{
				device->CreateTexture(&desc, nullptr, &rtReflection);
				device->SetName(&rtReflection, "rtReflection");
			}
			else
			{
				rtReflection = {}; // single sample: the colour pass renders straight into rtReflection_resolved
			}

			desc.misc_flags = ResourceMiscFlag::NONE;
			desc.bind_flags = BindFlag::DEPTH_STENCIL | BindFlag::SHADER_RESOURCE;
			desc.format = wi::renderer::format_depthbuffer_main;
			desc.layout = ResourceState::SHADER_RESOURCE;
			device->CreateTexture(&desc, nullptr, &depthBuffer_Reflection);
			device->SetName(&depthBuffer_Reflection, "depthBuffer_Reflection");


			desc.sample_count = 1;
			desc.format = wi::renderer::format_rendertarget_main;
			// MODIFY: mip chain on the resolved planar reflection = its per-pixel RESOLUTION LOD.
			// The mirror is rendered at ONE resolution for the whole frame, so a water pixel 2 km
			// out reads a reflection it cannot resolve — undersampling that shimmers and crawls
			// with the camera, exactly like a texture without mipmaps. waterReflectionHF's
			// WaterPlanarReflection now takes a `lod` and the water/ocean shaders ramp it with view
			// distance (oceanPlanarMaxLod / waterPlanarMaxLod). UNORDERED_ACCESS + mipgen
			// subresources are what GenerateMipChain needs — same pattern as rtSceneCopy above.
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.mip_levels = std::max(1u, std::min(5u, (uint32_t)std::log2((float)std::max(desc.width, desc.height))));
			device->CreateTexture(&desc, nullptr, &rtReflection_resolved);
			device->SetName(&rtReflection_resolved, "rtReflection_resolved");
			device->CreateMipgenSubresources(rtReflection_resolved);

			// Back to a single mip for the depth resolve target — desc is reused and a mipped
			// R16_UNORM depth copy would be both wasted memory and a wrong resolve destination.
			desc.mip_levels = 1;
			// Kept for every sample count: the reflection camera's texture_depth must NOT alias the
			// depth buffer that is bound as DSV during the reflection colour pass. With 1 sample the
			// "resolve" is a plain copy (resolveMSAADepthStencilCS_SINGLE_SAMPLE).
			desc.format = Format::R16_UNORM;
			desc.bind_flags = BindFlag::UNORDERED_ACCESS | BindFlag::SHADER_RESOURCE;
			device->CreateTexture(&desc, nullptr, &depthBuffer_Reflection_resolved);
			device->SetName(&depthBuffer_Reflection_resolved, "depthBuffer_Reflection_resolved");

			wi::renderer::CreateTiledLightResources(tiledLightResources_planarReflection, XMUINT2(depthBuffer_Reflection.desc.width, depthBuffer_Reflection.desc.height));
			wi::backlog::post("[RenderPath3D::setReflectionsEnabled] planar reflection targets " +
				std::to_string(desc.width) + "x" + std::to_string(desc.height) + " samples=" +
				std::to_string(reflSamples) + (reflSamples > 1 ? " (MSAA colour resolve)" : " (single sample, colour rendered straight into rtReflection_resolved)"),
				wi::backlog::LogLevel::Success);
		}
		else
		{
			rtReflection = {};
			depthBuffer_Reflection = {};
			tiledLightResources_planarReflection = {};
		}
	}
	// MODIFY (socrep perf): live reflection sample count, gated on an actual change like the divider.
	void RenderPath3D::setReflectionSampleCount(uint32_t value)
	{
		value = value >= 8 ? 8u : value >= 4 ? 4u : value >= 2 ? 2u : 1u;
		if (value == reflectionSampleCount)
			return;
		reflectionSampleCount = value;
		if (reflectionsEnabled)
			setReflectionsEnabled(true);
		wi::backlog::post("[RenderPath3D::setReflectionSampleCount] planar reflection samples=" +
			std::to_string(value), wi::backlog::LogLevel::Success);
	}
	// MODIFY: live planar-reflection resolution. Recreating the targets is the only way to change
	// it, so the call is gated on an actual change — the Graphics Settings apply path and the
	// debug panel both push this every time they run.
	void RenderPath3D::setReflectionResolutionDivider(uint32_t value)
	{
		// Upper bound raised 8 -> 16: the game's distance ladder multiplies this on top of the
		// quality setting (see GameState::UpdateWaterPlanarReflectionRequest), and with the
		// setting on Quarter (=4) the old cap swallowed the last two bands entirely.
		value = std::min(16u, std::max(1u, value));
		if (value == reflectionResolutionDivider)
			return;
		reflectionResolutionDivider = value;
		if (reflectionsEnabled)
		{
			setReflectionsEnabled(true); // recreates rtReflection + depth + planar tile resources
			wi::backlog::post("[RenderPath3D::setReflectionResolutionDivider] Planar reflection targets recreated at 1/" +
				std::to_string(value) + " internal resolution (" +
				std::to_string(rtReflection.desc.width) + "x" + std::to_string(rtReflection.desc.height) + ")",
				wi::backlog::LogLevel::Default);
		}
	}
	void RenderPath3D::setBloomEnabled(bool value)
	{
		bloomEnabled = value;

		if (value)
		{
			wi::renderer::CreateBloomResources(bloomResources, GetInternalResolution());
		}
		else
		{
			bloomResources = {};
		}
	}
	void RenderPath3D::setVolumeLightsEnabled(bool value)
	{
		volumeLightsEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			desc.format = Format::R16G16B16A16_FLOAT;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.width = internalResolution.x / 2;
			desc.height = internalResolution.y / 2;
			device->CreateTexture(&desc, nullptr, &rtVolumetricLights);
			device->SetName(&rtVolumetricLights, "rtVolumetricLights");
		}
		else
		{
			rtVolumetricLights = {};
		}
	}
	void RenderPath3D::setLightShaftsEnabled(bool value)
	{
		lightShaftsEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;
			desc.format = wi::renderer::format_rendertarget_main;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			desc.sample_count = getMSAASampleCount();
			device->CreateTexture(&desc, nullptr, &rtSun[0]);
			device->SetName(&rtSun[0], "rtSun[0]");

			desc.bind_flags = BindFlag::SHADER_RESOURCE | BindFlag::UNORDERED_ACCESS;
			desc.sample_count = 1;
			desc.width = internalResolution.x / 4;
			desc.height = internalResolution.y / 4;
			device->CreateTexture(&desc, nullptr, &rtSun[1]);
			device->SetName(&rtSun[1], "rtSun[1]");
			device->CreateTexture(&desc, nullptr, &rtSun[2]);
			device->SetName(&rtSun[2], "rtSun[2]");

			if (getMSAASampleCount() > 1)
			{
				desc.width = internalResolution.x;
				desc.height = internalResolution.y;
				desc.sample_count = 1;
				device->CreateTexture(&desc, nullptr, &rtSun_resolved);
				device->SetName(&rtSun_resolved, "rtSun_resolved");
			}
		}
		else
		{
			rtSun[0] = {};
			rtSun[1] = {};
			rtSun[2] = {};
			rtSun_resolved = {};
		}
	}
	void RenderPath3D::setOutlineEnabled(bool value)
	{
		outlineEnabled = value;

		if (value)
		{
			GraphicsDevice* device = wi::graphics::GetDevice();
			XMUINT2 internalResolution = GetInternalResolution();
			if (internalResolution.x == 0 || internalResolution.y == 0)
				return;

			TextureDesc desc;
			desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;
			desc.format = Format::R32_FLOAT;
			desc.width = internalResolution.x;
			desc.height = internalResolution.y;
			device->CreateTexture(&desc, nullptr, &rtOutlineSource);
			device->SetName(&rtOutlineSource, "rtOutlineSource");
		}
		else
		{
			rtOutlineSource = {};
		}
	}

	Texture RenderPath3D::CreateScreenshotWithAlphaBackground()
	{
		TextureDesc desc = rtMain_render.GetDesc();
		desc.format = Format::R8G8B8A8_UNORM;
		desc.bind_flags = BindFlag::RENDER_TARGET | BindFlag::SHADER_RESOURCE;
		Texture tex;
		GraphicsDevice* device = GetDevice();
		bool success = device->CreateTexture(&desc, nullptr, &tex);
		assert(success);

		Texture tex_resolved;
		if (desc.sample_count > 1)
		{
			desc.sample_count = 1;
			success = device->CreateTexture(&desc, nullptr, &tex_resolved);
			assert(success);
		}

		CommandList cmd = device->BeginCommandList();
		RenderPassImage rp[] = {
			RenderPassImage::RenderTarget(&tex, RenderPassImage::LoadOp::CLEAR),
			RenderPassImage::DepthStencil(GetDepthStencil()),
			RenderPassImage::Resolve(&tex_resolved),
		};
		device->RenderPassBegin(rp, tex_resolved.IsValid() ? 3 : 2, cmd);
		Viewport vp;
		vp.width = (float)desc.width;
		vp.height = (float)desc.height;
		device->BindViewports(1, &vp, cmd);
		wi::image::Params fx;
		fx.stencilComp = wi::image::STENCILMODE_NOT;
		fx.stencilRef = 0;
		fx.stencilRefMode = wi::image::STENCILREFMODE_ALL;
		fx.enableFullScreen();
		wi::image::Draw(GetLastPostprocessRT(), fx, cmd);
		device->RenderPassEnd(cmd);

		if (tex_resolved.IsValid())
			return tex_resolved;
		return tex;
	}

}
