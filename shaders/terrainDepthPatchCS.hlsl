// Patches the primitiveID-visibility depth/lineardepth chain (Visibility_Prepare's output:
// depthBuffer_Copy / rtLinearDepth, all 5 mips) with the terrain's real depth wherever the
// primitiveID resolve treated a pixel as "sky". The custom CDLOD terrain is drawn fully
// outside the primitiveID visibility system (procedural per-node heightmap displacement in
// the VS, no static per-vertex buffer a visibility-buffer decode could reference), so it never
// writes a primitiveID — every terrain pixel resolved to the background/farthest depth, and
// every screen-space effect reading rtLinearDepth (AO, SSR, SSGI) saw "nothing" there. That is
// the root cause of the black AO halo that used to appear around building silhouettes on open
// ground, and of AO/HBAO settings having no visible effect at the wall/terrain contact line.
//
// Reversed-Z convention throughout this project: nearer = larger depth value, so "patch" means
// raising the resolved depth via a plain max()-style compare — never lowering it, so a real
// registered ECS object nearer than the terrain is always left untouched.
//
// Pipeline stage: Compute Shader. Dispatched on the compute queue, right after
// Visibility_Prepare and before RenderAO/RenderSSR/RenderSSGI, reading terrainDepthSnapshot
// (populated by terrainDepthSnapshotCS.hlsl on the graphics queue earlier this same frame).
#include "globals.hlsli"

Texture2D<float> input_terrainDepth : register(t0);

RWTexture2D<float> output_depth_mip0 : register(u3);
RWTexture2D<float> output_depth_mip1 : register(u4);
RWTexture2D<float> output_depth_mip2 : register(u5);
RWTexture2D<float> output_depth_mip3 : register(u6);
RWTexture2D<float> output_depth_mip4 : register(u7);

RWTexture2D<float> output_lineardepth_mip0 : register(u8);
RWTexture2D<float> output_lineardepth_mip1 : register(u9);
RWTexture2D<float> output_lineardepth_mip2 : register(u10);
RWTexture2D<float> output_lineardepth_mip3 : register(u11);
RWTexture2D<float> output_lineardepth_mip4 : register(u12);

[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID, uint3 GTid : SV_GroupThreadID)
{
	uint2 dim;
	input_terrainDepth.GetDimensions(dim.x, dim.y);
	if (DTid.x >= dim.x || DTid.y >= dim.y)
		return;

	const uint2 pixel = DTid.xy;
	const float hwDepth  = input_terrainDepth[pixel];
	const float resolved = output_depth_mip0[pixel];

	// Nothing to patch: a real ECS object (already correctly resolved via primitiveID) is at
	// least as near as the terrain here, or this pixel is genuinely empty sky (hwDepth == 0,
	// same sentinel Visibility_Prepare uses) — leave Visibility_Prepare's result untouched.
	if (hwDepth <= resolved)
		return;

	output_depth_mip0[pixel] = hwDepth;
	if (GTid.x % 2  == 0 && GTid.y % 2  == 0) output_depth_mip1[pixel / 2]  = hwDepth;
	if (GTid.x % 4  == 0 && GTid.y % 4  == 0) output_depth_mip2[pixel / 4]  = hwDepth;
	if (GTid.x % 8  == 0 && GTid.y % 8  == 0) output_depth_mip3[pixel / 8]  = hwDepth;
	if (GTid.x % 16 == 0 && GTid.y % 16 == 0) output_depth_mip4[pixel / 16] = hwDepth;

	const float lineardepth = compute_lineardepth(hwDepth) * GetCamera().z_far_rcp;
	output_lineardepth_mip0[pixel] = lineardepth;
	if (GTid.x % 2  == 0 && GTid.y % 2  == 0) output_lineardepth_mip1[pixel / 2]  = lineardepth;
	if (GTid.x % 4  == 0 && GTid.y % 4  == 0) output_lineardepth_mip2[pixel / 4]  = lineardepth;
	if (GTid.x % 8  == 0 && GTid.y % 8  == 0) output_lineardepth_mip3[pixel / 8]  = lineardepth;
	if (GTid.x % 16 == 0 && GTid.y % 16 == 0) output_lineardepth_mip4[pixel / 16] = lineardepth;
}
