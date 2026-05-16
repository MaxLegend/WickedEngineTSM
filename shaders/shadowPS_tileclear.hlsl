// Outputs shadow atlas clear values:
// RGB = (1,1,1) — "no tint" for transparent shadow color
// A   = 0       — secondary depth clear (matches atlas clear value)
// Depth is written by the vertex shader (screenVS outputs z=0 = reverse-Z far plane)
float4 main() : SV_TARGET
{
    return float4(1, 1, 1, 0);
}