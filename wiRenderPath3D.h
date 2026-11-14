#pragma once
#include "wiRenderPath2D.h"
#include "wiRenderer.h"
#include "wiGraphicsDevice.h"
#include "wiResourceManager.h"
#include "wiScene.h"
#include "wiUnorderedMap.h"

namespace wi
{

	class RenderPath3D :
		public RenderPath2D
	{
	public:
		enum AO
		{
			AO_DISABLED,	// no ambient occlusion
			AO_SSAO,		// simple brute force screen space ambient occlusion
			AO_HBAO,		// horizon based screen space ambient occlusion
			AO_MSAO,		// multi scale screen space ambient occlusion
			AO_RTAO,		// ray traced ambient occlusion
			// Don't alter order! (bound to lua manually)
		};
		enum class FSR2_Preset
		{
			// Guidelines: https://github.com/GPUOpen-Effects/FidelityFX-FSR2#scaling-modes
			Quality,
			Balanced,
			Performance,
			Ultra_Performance,
		};
	private:
		float exposure = 1.0f;
		float brightness = 0.0f;
		float contrast = 1.0f;
		float saturation = 1.0f;
		float bloomThreshold = 1.0f;
		float motionBlurStrength = 100.0f;
		float dofStrength = 10.0f;
		float sharpenFilterAmount = 0.28f;
		float outlineThreshold = 0.2f;
		float outlineThickness = 1.0f;
		XMFLOAT4 outlineColor = XMFLOAT4(0, 0, 0, 1);
		float aoRange = 1.0f;
		uint32_t aoSampleCount = 16;
		float aoPower = 1.0f;
		float chromaticAberrationAmount = 2.0f;
		uint32_t screenSpaceShadowSampleCount = 16;
		float screenSpaceShadowRange = 1;
		// MODIFY: contact-shadow shape controls (were hardcoded in screenspaceshadowCS.hlsl).
		float screenSpaceShadowThickness = 0.5f; // occluder depth extent (m)
		float screenSpaceShadowDepthBias = 0.02f; // min accepted depth delta (m)
		float screenSpaceShadowStrength = 1.0f;  // 0..1 occlusion scale
		float screenSpaceShadowNormalBias = 1.0f; // ray start offset along the normal, in depth texels
		float screenSpaceShadowJitter = 0.0f;     // 0..1 Bayer start dither (needs TAA/denoise to pay off)
		float eyeadaptionKey = 0.115f;
		float eyeadaptionRate = 1;
		float fsrSharpness = 1.0f;
		float fsr2Sharpness = 0.5f;
		float lightShaftsStrength = 0.2f;
		float raytracedDiffuseRange = 10;
		float raytracedReflectionsRange = 10000.0f;
		float reflectionRoughnessCutoff = 0.6f;
		float ssgiDepthRejection = 8;
		wi::renderer::Tonemap tonemap = wi::renderer::Tonemap::ACES;
		float hdr_calibration = 1;

		AO ao = AO_DISABLED;
		bool fxaaEnabled = false;
		bool ssrEnabled = false;
		bool ssgiEnabled = false;
		bool raytracedReflectionsEnabled = false;
		bool raytracedDiffuseEnabled = false;
		bool reflectionsEnabled = true;
		// MODIFY: planar reflection resolution = internal resolution / this. Was a hardcoded 4,
		// which on a 4K-ish internal resolution puts the reflection at ~480p and is very visible
		// once water actually reflects real geometry. Live-changeable: the setter re-runs
		// setReflectionsEnabled, which recreates rtReflection/depthBuffer_Reflection and the
		// planar tiled-light resources. NOTE the pass is 4xMSAA, so halving this divider costs
		// roughly 4x the reflection rasterisation.
		uint32_t reflectionResolutionDivider = 4;
		bool shadowsEnabled = true;
		bool bloomEnabled = true;
		bool colorGradingEnabled = true;
		bool volumeLightsEnabled = true;
		bool lightShaftsEnabled = false;
		bool lensFlareEnabled = true;
		bool motionBlurEnabled = false;
		bool depthOfFieldEnabled = true;
		bool eyeAdaptionEnabled = false;
		bool sharpenFilterEnabled = false;
		bool outlineEnabled = false;
		bool chromaticAberrationEnabled = false;
		bool ditherEnabled = true;
		bool occlusionCullingEnabled = true;
		bool sceneUpdateEnabled = true;
		bool fsrEnabled = false;
		bool fsr2Enabled = false;
		bool mesh_blend = true;
		bool crtFilterEnabled = false;

		mutable bool first_frame = true;
		mutable bool prerender_happened = false;

		void RenderCameraComponents(wi::jobsystem::context& ctx) const;



	public:
		wi::graphics::Texture rtMain;
		wi::graphics::Texture rtMain_render; // can be MSAA
		wi::graphics::Texture rtPrimitiveID;
		wi::graphics::Texture rtPrimitiveID_render; // can be MSAA
		wi::graphics::Texture rtVelocity; // optional R16G16_FLOAT
		wi::graphics::Texture rtReflection; // contains the scene rendered for planar reflections, MSAA
		wi::graphics::Texture rtReflection_resolved; // contains the scene rendered for planar reflections, single sample
		wi::graphics::Texture rtRaytracedDiffuse; // raytraced diffuse screen space texture
		wi::graphics::Texture rtSSR; // standard screen-space reflection results
		wi::graphics::Texture rtSSGI; // standard screen-space GI results
		wi::graphics::Texture rtSceneCopy; // contains the rendered scene that can be fed into transparent pass for distortion effect
		wi::graphics::Texture rtSceneCopy_tmp; // temporary for gaussian mipchain
		// MODIFY (socrep) - NEAR-FIELD WATER REFRACTION. Full internal-resolution copy of rtMain
		// (no mips) taken right before the custom ocean and the custom water passes, sampled at a
		// wave-displaced uv by waterNearRefractionHF.hlsli. rtSceneCopy is 1/4 res and read at mip 2
		// there, i.e. useless when the camera is a few metres above the water. Created lazily on
		// the first requested frame, dropped on resize; copies happen only while requested.
		mutable wi::graphics::Texture rtWaterRefraction; // mutable: (re)created inside the const RenderTransparents
		wi::graphics::Texture rtWaterRipple; // water ripple sprite normal maps are rendered into this
		wi::graphics::Texture rtParticleDistortion_render; // contains distortive particles (can be MSAA)
		wi::graphics::Texture rtParticleDistortion; // contains distortive particles
		wi::graphics::Texture rtVolumetricLights; // contains the volumetric light results
		wi::graphics::Texture rtBloom; // contains the bright parts of the image + mipchain
		wi::graphics::Texture rtBloom_tmp; // temporary for bloom downsampling
		wi::graphics::Texture rtAO; // full res AO
		wi::graphics::Texture rtAO_Full; // full-res joint-bilateral upsample of the half-res rtAO (SSAO/HBAO only); consumers sample THIS via camera.texture_ao_index when valid
		wi::graphics::Texture rtShadow; // raytraced shadows mask
		wi::graphics::Texture rtSun[3]; // 0: sun render target used for lightshafts (can be MSAA), 1: radial blurred lightshafts
		wi::graphics::Texture rtSun_resolved; // sun render target, but the resolved version if MSAA is enabled
		wi::graphics::Texture rtGUIBlurredBackground[3];	// downsampled, gaussian blurred scene for GUI
		wi::graphics::Texture rtShadingRate; // UINT8 shading rate per tile
		wi::graphics::Texture rtFSR[2]; // FSR upscaling result (full resolution LDR)
		wi::graphics::Texture rtOutlineSource; // linear depth but only the regions which have outline stencil

		wi::graphics::Texture rtPostprocess; // ping-pong with main scene RT in post-process chain

		wi::graphics::Texture depthBuffer_Main; // used for depth-testing, can be MSAA
		wi::graphics::Texture depthBuffer_Copy; // used for shader resource, single sample
		wi::graphics::Texture depthBuffer_Copy1; // used for disocclusion check
		wi::graphics::Texture depthBuffer_Reflection; // used for reflection, MSAA
		wi::graphics::Texture depthBuffer_Reflection_resolved; // used for reflection, single sample
		wi::graphics::Texture rtLinearDepth; // linear depth result + mipchain (max filter)
		wi::graphics::Texture reprojectedDepth; // prev frame depth reprojected into current, and downsampled for meshlet occlusion culling
		wi::graphics::Texture terrainDepthSnapshot; // depthBuffer_Main copy so the compute-queue visibility pipeline can see the custom CDLOD terrain (see TerrainDepth_Snapshot/TerrainDepth_Patch)
		// MODIFY (socrep): final-scene depth snapshot for custom post-processes (see CustomPostprocess::needs_final_depth).
		// depthBuffer_Copy is resolved from the Z-prepass and never sees the main colour pass, so
		// far-forest billboards / water / snow are missing from it; a depth-based custom pass
		// (aerial perspective) skipped exactly the pixels where they stand against the sky.
		wi::graphics::Texture rtPostprocessDepth;

		wi::graphics::Texture debugUAV; // debug UAV can be used by some shaders...
		wi::renderer::TiledLightResources tiledLightResources;
		wi::renderer::TiledLightResources tiledLightResources_planarReflection;
		wi::renderer::LuminanceResources luminanceResources;
		wi::renderer::SSAOResources ssaoResources;
		wi::renderer::MSAOResources msaoResources;
		wi::renderer::RTAOResources rtaoResources;
		wi::renderer::RTDiffuseResources rtdiffuseResources;
		wi::renderer::RTReflectionResources rtreflectionResources;
		wi::renderer::SSRResources ssrResources;
		wi::renderer::SSGIResources ssgiResources;
		wi::renderer::RTShadowResources rtshadowResources;
		wi::renderer::ScreenSpaceShadowResources screenspaceshadowResources;
		wi::renderer::DepthOfFieldResources depthoffieldResources;
		wi::renderer::MotionBlurResources motionblurResources;
		wi::renderer::AerialPerspectiveResources aerialperspectiveResources;
		wi::renderer::AerialPerspectiveResources aerialperspectiveResources_reflection;
		wi::renderer::VolumetricCloudResources volumetriccloudResources;
		wi::renderer::VolumetricCloudResources volumetriccloudResources_reflection;
		wi::renderer::BloomResources bloomResources;
		wi::renderer::SurfelGIResources surfelGIResources;
		wi::renderer::TemporalAAResources temporalAAResources;
		wi::renderer::VisibilityResources visibilityResources;
		wi::renderer::FSR2Resources fsr2Resources;
		wi::renderer::VXGIResources vxgiResources;
		wi::renderer::MeshBlendResources meshblendResources;

		wi::graphics::CommandList video_cmd;

		wi::graphics::Texture distortion_overlay; // optional full screen distortion from an asset

		mutable const wi::graphics::Texture* lastPostprocessRT = &rtPostprocess;
		// Post-processes are ping-ponged, this function helps to obtain the last postprocess render target that was written
		const wi::graphics::Texture* GetLastPostprocessRT() const
		{
			return lastPostprocessRT;
		}

		virtual void RenderAO(wi::graphics::CommandList cmd) const;
		virtual void RenderSSR(wi::graphics::CommandList cmd) const;
		virtual void RenderSSGI(wi::graphics::CommandList cmd) const;
		virtual void RenderOutline(wi::graphics::CommandList cmd) const;


		virtual void RenderLightShafts(wi::graphics::CommandList cmd) const;
		virtual void RenderVolumetrics(wi::graphics::CommandList cmd) const;
		virtual void RenderSceneMIPChain(wi::graphics::CommandList cmd) const;
		virtual void RenderTransparents(wi::graphics::CommandList cmd) const;
		virtual void RenderPostprocessChain(wi::graphics::CommandList cmd) const;

		void DeleteGPUResources() override;
		void ResizeBuffers() override;

		wi::scene::CameraComponent* camera = &wi::scene::GetCamera();
		wi::scene::CameraComponent camera_previous;
		wi::scene::CameraComponent camera_reflection;
		wi::scene::CameraComponent camera_reflection_previous;

		wi::scene::Scene* scene = &wi::scene::GetScene();
		wi::renderer::Visibility visibility_main;
		wi::renderer::Visibility visibility_reflection;

		FrameCB frameCB = {};

		bool visibility_shading_in_compute = false;

		// Crop parameters in logical coordinates:
		float crop_left = 0;
		float crop_top = 0;
		float crop_right = 0;
		float crop_bottom = 0;
		wi::graphics::Rect GetScissorNativeResolution() const
		{
			wi::graphics::Rect scissor;
			scissor.left = int(LogicalToPhysical(crop_left));
			scissor.top = int(LogicalToPhysical(crop_top));
			scissor.right = int(GetPhysicalWidth() - LogicalToPhysical(crop_right));
			scissor.bottom = int(GetPhysicalHeight() - LogicalToPhysical(crop_bottom));
			return scissor;
		}
		wi::graphics::Rect GetScissorInternalResolution() const
		{
			wi::graphics::Rect scissor;
			scissor.left = int(LogicalToPhysical(crop_left) * resolutionScale);
			scissor.top = int(LogicalToPhysical(crop_top) * resolutionScale);
			scissor.right = int(GetInternalResolution().x - LogicalToPhysical(crop_right) * resolutionScale);
			scissor.bottom = int(GetInternalResolution().y - LogicalToPhysical(crop_bottom) * resolutionScale);
			return scissor;
		}

		const wi::graphics::Texture* GetDepthStencil() const override { return &depthBuffer_Main; }
		const wi::graphics::Texture* GetGUIBlurredBackground() const override { return &rtGUIBlurredBackground[2]; }

		constexpr float getExposure() const { return exposure; }
		constexpr float getHDRCalibration() const { return hdr_calibration; }
		constexpr float getBrightness() const { return brightness; }
		constexpr float getContrast() const { return contrast; }
		constexpr float getSaturation() const { return saturation; }
		constexpr float getBloomThreshold() const { return bloomThreshold; }
		constexpr float getMotionBlurStrength() const { return motionBlurStrength; }
		constexpr float getDepthOfFieldStrength() const { return dofStrength; }
		constexpr float getSharpenFilterAmount() const { return sharpenFilterAmount; }
		constexpr float getOutlineThreshold() const { return outlineThreshold; }
		constexpr float getOutlineThickness() const { return outlineThickness; }
		constexpr XMFLOAT4 getOutlineColor() const { return outlineColor; }
		constexpr float getAORange() const { return aoRange; }
		constexpr uint32_t getAOSampleCount() const { return aoSampleCount; }
		constexpr float getAOPower() const { return aoPower; }
		constexpr float getChromaticAberrationAmount() const { return chromaticAberrationAmount; }
		constexpr uint32_t getScreenSpaceShadowSampleCount() const { return screenSpaceShadowSampleCount; }
		constexpr float getScreenSpaceShadowRange() const { return screenSpaceShadowRange; }
		constexpr float getScreenSpaceShadowThickness() const { return screenSpaceShadowThickness; }
		constexpr float getScreenSpaceShadowDepthBias() const { return screenSpaceShadowDepthBias; }
		constexpr float getScreenSpaceShadowStrength() const { return screenSpaceShadowStrength; }
		constexpr float getScreenSpaceShadowNormalBias() const { return screenSpaceShadowNormalBias; }
		constexpr float getScreenSpaceShadowJitter() const { return screenSpaceShadowJitter; }
		constexpr float getEyeAdaptionKey() const { return eyeadaptionKey; }
		constexpr float getEyeAdaptionRate() const { return eyeadaptionRate; }
		constexpr float getFSRSharpness() const { return fsrSharpness; }
		constexpr float getFSR2Sharpness() const { return fsr2Sharpness; }
		constexpr float getLightShaftsStrength() const { return lightShaftsStrength; }
		constexpr float getRaytracedDiffuseRange() const { return raytracedDiffuseRange; }
		constexpr float getRaytracedReflectionsRange() const { return raytracedReflectionsRange; }
		constexpr float getReflectionRoughnessCutoff() const { return reflectionRoughnessCutoff; }
		constexpr float getSSGIDepthRejection() const { return ssgiDepthRejection; }
		constexpr wi::renderer::Tonemap getTonemap() const { return tonemap; }

		constexpr bool getAOEnabled() const { return ao != AO_DISABLED; }
		constexpr AO getAO() const { return ao; }
		constexpr bool getSSREnabled() const { return ssrEnabled; }
		constexpr bool getSSGIEnabled() const { return ssgiEnabled; }
		constexpr bool getRaytracedDiffuseEnabled() const { return raytracedDiffuseEnabled; }
		constexpr bool getRaytracedReflectionEnabled() const { return raytracedReflectionsEnabled; }
		constexpr bool getShadowsEnabled() const { return shadowsEnabled; }
		constexpr bool getReflectionsEnabled() const { return reflectionsEnabled; }
		constexpr uint32_t getReflectionResolutionDivider() const { return reflectionResolutionDivider; }
		// Recreates the reflection targets when the value actually changes. Safe to call every
		// frame (no-op when unchanged) and safe mid-frame-loop: texture destruction in this engine
		// is deferred by the allocation handler.
		void setReflectionResolutionDivider(uint32_t value);
		constexpr bool getFXAAEnabled() const { return fxaaEnabled; }
		constexpr bool getBloomEnabled() const { return bloomEnabled; }
		constexpr bool getColorGradingEnabled() const { return colorGradingEnabled; }
		constexpr bool getVolumeLightsEnabled() const { return volumeLightsEnabled; }
		constexpr bool getLightShaftsEnabled() const { return lightShaftsEnabled; }
		constexpr bool getLensFlareEnabled() const { return lensFlareEnabled; }
		constexpr bool getMotionBlurEnabled() const { return motionBlurEnabled; }
		constexpr bool getDepthOfFieldEnabled() const { return depthOfFieldEnabled; }
		constexpr bool getEyeAdaptionEnabled() const { return eyeAdaptionEnabled; }
		constexpr bool getSharpenFilterEnabled() const { return sharpenFilterEnabled && getSharpenFilterAmount() > 0; }
		constexpr bool getCRTFilterEnabled() const { return crtFilterEnabled && getSharpenFilterAmount() > 0; }
		constexpr bool getOutlineEnabled() const { return outlineEnabled; }
		constexpr bool getChromaticAberrationEnabled() const { return chromaticAberrationEnabled; }
		constexpr bool getDitherEnabled() const { return ditherEnabled; }
		constexpr bool getOcclusionCullingEnabled() const { return occlusionCullingEnabled; }
		constexpr bool getSceneUpdateEnabled() const { return sceneUpdateEnabled; }
		constexpr bool getFSREnabled() const { return fsrEnabled; }
		constexpr bool getFSR2Enabled() const { return fsr2Enabled; }
		constexpr bool getVisibilityComputeShadingEnabled() const { return visibility_shading_in_compute; }
		constexpr bool getMeshBlendEnabled() const { return mesh_blend; }

		constexpr void setExposure(float value) { exposure = value; }
		constexpr void setHDRCalibration(float value) { hdr_calibration = value; }
		constexpr void setBrightness(float value) { brightness = value; }
		constexpr void setContrast(float value) { contrast = value; }
		constexpr void setSaturation(float value) { saturation = value; }
		constexpr void setBloomThreshold(float value) { bloomThreshold = value; }
		constexpr void setMotionBlurStrength(float value) { motionBlurStrength = value; }
		constexpr void setDepthOfFieldStrength(float value) { dofStrength = value; }
		constexpr void setSharpenFilterAmount(float value) { sharpenFilterAmount = value; }
		constexpr void setOutlineThreshold(float value) { outlineThreshold = value; }
		constexpr void setOutlineThickness(float value) { outlineThickness = value; }
		constexpr void setOutlineColor(const XMFLOAT4& value) { outlineColor = value; }
		constexpr void setAORange(float value) { aoRange = value; }
		constexpr void setAOSampleCount(uint32_t value) { aoSampleCount = value; }
		constexpr void setAOPower(float value) { aoPower = value; }
		constexpr void setChromaticAberrationAmount(float value) { chromaticAberrationAmount = value; }
		constexpr void setScreenSpaceShadowSampleCount(uint32_t value) { screenSpaceShadowSampleCount = value; }
		constexpr void setScreenSpaceShadowRange(float value) { screenSpaceShadowRange = value; }
		constexpr void setScreenSpaceShadowThickness(float value) { screenSpaceShadowThickness = value; }
		constexpr void setScreenSpaceShadowDepthBias(float value) { screenSpaceShadowDepthBias = value; }
		constexpr void setScreenSpaceShadowStrength(float value) { screenSpaceShadowStrength = value; }
		constexpr void setScreenSpaceShadowNormalBias(float value) { screenSpaceShadowNormalBias = value; }
		constexpr void setScreenSpaceShadowJitter(float value) { screenSpaceShadowJitter = value; }
		constexpr void setEyeAdaptionKey(float value) { eyeadaptionKey = value; }
		constexpr void setEyeAdaptionRate(float value) { eyeadaptionRate = value; }
		constexpr void setFSRSharpness(float value) { fsrSharpness = value; }
		constexpr void setFSR2Sharpness(float value) { fsr2Sharpness = value; }
		constexpr void setLightShaftsStrength(float value) { lightShaftsStrength = value; }
		constexpr void setRaytracedDiffuseRange(float value) { raytracedDiffuseRange = value; }
		constexpr void setRaytracedReflectionsRange(float value) { raytracedReflectionsRange = value; }
		constexpr void setReflectionRoughnessCutoff(float value) { reflectionRoughnessCutoff = value; }
		constexpr void setSSGIDepthRejection(float value) { ssgiDepthRejection = value; }
		constexpr void setTonemap(wi::renderer::Tonemap value) { tonemap = value; }
		constexpr void setVisibilityComputeShadingEnabled(bool value) { visibility_shading_in_compute = value; }

		void setAO(AO value);
		void setSSREnabled(bool value);
		void setSSGIEnabled(bool value);
		void setRaytracedReflectionsEnabled(bool value);
		void setRaytracedDiffuseEnabled(bool value);
		void setMotionBlurEnabled(bool value);
		void setDepthOfFieldEnabled(bool value);
		void setEyeAdaptionEnabled(bool value);
		void setReflectionsEnabled(bool value);
		void setBloomEnabled(bool value);
		void setVolumeLightsEnabled(bool value);
		void setLightShaftsEnabled(bool value);
		void setOutlineEnabled(bool value);
		constexpr void setShadowsEnabled(bool value) { shadowsEnabled = value; }
		constexpr void setFXAAEnabled(bool value) { fxaaEnabled = value; }
		constexpr void setColorGradingEnabled(bool value) { colorGradingEnabled = value; }
		constexpr void setLensFlareEnabled(bool value) { lensFlareEnabled = value; }
		constexpr void setSharpenFilterEnabled(bool value) { sharpenFilterEnabled = value; }
		constexpr void setCRTFilterEnabled(bool value) { crtFilterEnabled = value; }
		constexpr void setChromaticAberrationEnabled(bool value) { chromaticAberrationEnabled = value; }
		constexpr void setDitherEnabled(bool value) { ditherEnabled = value; }
		constexpr void setOcclusionCullingEnabled(bool value) { occlusionCullingEnabled = value; }
		constexpr void setSceneUpdateEnabled(bool value) { sceneUpdateEnabled = value; }
		constexpr void setMeshBlendEnabled(bool value) { mesh_blend = value; }
		void setFSREnabled(bool value);
		void setFSR2Enabled(bool value);
		void setFSR2Preset(FSR2_Preset preset); // this will modify resolution scaling and sampler lod bias

		// MODIFY (socrep) - set by the game each frame BEFORE Render: true = the camera is close
		// enough to visible water for the near-field refraction, so rtWaterRefraction is (re)filled
		// before the ocean / water passes. False = no copy, no cost (shaders get index -1).
		bool waterNearRefractionRequested = false;
		// Bindless SRV of rtWaterRefraction for THIS frame, or -1. Valid inside oceanUpdateCallback /
		// customWaterUpdateCallback (the copy is made right before each of them).
		mutable int waterNearRefractionIndex = -1; // mutable: published from the const RenderTransparents

		// MODIFY - callback for rendering water
		std::function<void(wi::graphics::CommandList)> customWaterRenderCallback;
		std::function<void(wi::graphics::CommandList)> customWaterUpdateCallback;
		// MODIFY - callback for rendering snow
		std::function<void(wi::graphics::CommandList)>	snowRenderCallback;
		std::function<void(wi::graphics::CommandList)> snowUpdateCallback;
		// MODIFY - callback for rendering clouds (flat-slab raymarch over sky pixels).
		// Drawn FIRST in the transparent pass so snow/water/particles composite over it.
		std::function<void(wi::graphics::CommandList)> cloudRenderCallback;
		std::function<void(wi::graphics::CommandList)> cloudUpdateCallback;
		// MODIFY - callback for rendering ocean plane
		std::function<void(wi::graphics::CommandList)> oceanRenderCallback;
		std::function<void(wi::graphics::CommandList)> oceanUpdateCallback;
		// MODIFY - CDLOD terrain rendering callbacks
		std::function<void(wi::graphics::CommandList)> cdlodTerrainRenderCallback;
		std::function<void(wi::graphics::CommandList)> cdlodTerrainShadowCallback;
		std::function<void(wi::graphics::CommandList)> cdlodTerrainPrepareCallback; // buffer uploads before RenderPass
		std::function<void(wi::graphics::CommandList)> cdlodTerrainPrepassCallback; // depth-only into depthBuffer_Main, in the Z-prepass (so AO/SSGI/SSR/VXGI see the terrain)
		// MODIFY - the same two draws, but inside the PLANAR REFLECTION passes (mirrored camera).
		// wi::renderer::DrawScene only knows ECS objects; the CDLOD terrain is drawn by a custom
		// PSO, so without these the reflection would contain buildings and sky but no land — i.e.
		// exactly the mountains the reflection exists to show. The PSOs are created without an
		// explicit RenderPassInfo, so the backend compiles a variant for the MSAA reflection
		// render pass on first use (one-off hitch) — no separate pipeline objects needed.
		std::function<void(wi::graphics::CommandList)> cdlodTerrainReflectionPrepassCallback;
		std::function<void(wi::graphics::CommandList)> cdlodTerrainReflectionRenderCallback;

		// MODIFY - custom planar reflection request. The engine raises
		// visibility_main.planar_reflection_visible only for its own ocean or for objects flagged
		// IsRequestPlanarReflection; a game with a fully custom water/ocean has neither, so the
		// planar pass never ran. Setting this (before RenderPath3D::Update) forces the request
		// with the supplied plane. See wi::renderer::SetWaterPlanarReflectionsEnabled.
		bool customPlanarReflectionEnabled = false;
		XMFLOAT4 customReflectionPlane = XMFLOAT4(0, 1, 0, 0); // XMPlaneFromPointNormal form

		// MODIFY - Terrain decal overlay rendering callbacks
		std::function<void(wi::graphics::CommandList)> terrainDecalPrepareCallback;  // PrepareFrame + UpdateMasks
		std::function<void(wi::graphics::CommandList)> terrainDecalRenderCallback;    // PrepareRender + Render
		// MODIFY - Ore overlay prepare callback (FlushMasks + PrepareFrame → binds CBSLOT_ORE_OVERLAY)
		// Must fire BEFORE RenderPassBegin, same as terrainDecalPrepareCallback.
		std::function<void(wi::graphics::CommandList)> oreOverlayPrepareCallback;
		std::function<void(wi::graphics::CommandList)> oreOverlayRenderCallback;
		// MODIFY - Vegetation impostors (socrep far forest, TreeImpostorSystem).
		// PREPARE bakes the billboard atlas and uploads the instance buffer, so it must run
		// OUTSIDE any render pass — it is issued in the main-camera prepass command list next
		// to RefreshImpostors, and rebinds the camera CB when it is done.
		// RENDER draws the billboards inside the opaque scene pass, AFTER the CDLOD terrain
		// callback: the terrain is what writes the depth that hides trees behind hills.
		std::function<void(wi::graphics::CommandList)> vegetationImpostorPrepareCallback;
		std::function<void(wi::graphics::CommandList)> vegetationImpostorRenderCallback;
		// MODIFY - Citizens instanced rendering (after ore overlay, inside scene render pass)
		std::function<void(wi::graphics::CommandList)> citizensRenderCallback;
		// MODIFY - Infrastructure GPU wire rendering (alpha-blended catenary wires, after citizens)
		std::function<void(wi::graphics::CommandList)> wireRenderCallback;
		// MODIFY - Custom visual-feedback overlay (socrep::viz): drawn after DrawDebugWorld,
		// inside the transparent render pass (camera CB bound, depth read-only).
		std::function<void(wi::graphics::CommandList)> vizRenderCallback;

		struct CustomPostprocess
		{
			std::string name = "CustomPostprocess";
			wi::graphics::Shader computeshader;
			XMFLOAT4 params0;
			XMFLOAT4 params1;
			// MODIFY (socrep): bind the post-scene depth snapshot (rtPostprocessDepth, taken AFTER
			// transparents — includes billboards / water / snow, raw reversed-Z) to t1 of the
			// dispatch. false = t1 gets a 1x1 black texture (reads 0 = reversed-Z sky).
			bool needs_final_depth = false;
			enum class Stage
			{
				BeforeTonemap, // Before tonemap and bloom in HDR color space
				AfterTonemap // After tonemap, in display color space
			} stage = Stage::AfterTonemap;
		};
		wi::vector<CustomPostprocess> custom_post_processes;

		// MODIFY (socrep perf 2026-09-24): planar reflection cost controls. Kept at the END of the
		// data members so the layout of everything above is unchanged.
		// Sample count of the reflection passes. Was a hardcoded 4 (4x MSAA): at divider 2 that is
		// as many samples as the whole main frame. With 1 the colour pass renders straight into
		// rtReflection_resolved and the shaders read depthBuffer_Reflection itself (no colour or
		// depth resolve, no rtReflection / depthBuffer_Reflection_resolved allocations).
		uint32_t reflectionSampleCount = 1;
		// ANDed with getLayerMask() for the reflection camera only: objects on a layer outside it
		// (the game puts construction sites there) skip both reflection passes.
		uint32_t reflectionLayerMask = ~0u;
		// Objects whose bounding-sphere angular size seen by the reflection camera
		// (radius / distance) is below this are not drawn into the mirror. 0 = off.
		float reflectionMinAngularSize = 0.0f;
		// Stats of the last reflection visibility pass (read by the game for its proof log).
		uint32_t reflectionStatsVisible = 0;
		uint32_t reflectionStatsCulledAngular = 0;
		// Recreates the reflection targets when the value changes (1, 2, 4 or 8).
		void setReflectionSampleCount(uint32_t value);

		// MODIFY (socrep perf 2026-09-24): per-object admission test for the planar reflection,
		// run after the frustum/layer/angular culls on the survivors only. Returning false drops
		// the object from BOTH reflection passes (Z-prepass + colour). The game uses it to keep
		// only objects whose mirror image can land on visible water; terrain, sky and clouds are
		// not scene objects and are unaffected. Empty = keep everything (stock behaviour).
		// Called on the thread that runs RenderPath3D::Update, once per surviving object.
		std::function<bool(const wi::scene::Scene&, uint32_t objectIndex)> reflectionObjectFilter;
		uint32_t reflectionStatsCulledFilter = 0;

		void PreUpdate() override;
		void Update(float dt) override;
		void PreRender() override;
		void Render() const override;
		void Compose(wi::graphics::CommandList cmd) const override;

		void Stop() override;
		void Start() override;

		// Creates screenshot of the render result and replaces background (sky) pixels with transparency
		wi::graphics::Texture CreateScreenshotWithAlphaBackground();
	};

}