#include <metal_stdlib>
using namespace metal;

kernel void equirectangular_map(texture2d<float, access::read> inTexture [[texture(0)]],
                                texture2d<float, access::write> outTexture [[texture(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outTexture.get_width() || gid.y >= outTexture.get_height()) {
        return;
    }
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = float2(gid) / float2(outTexture.get_width(), outTexture.get_height());
    float4 color = inTexture.read(gid);
    outTexture.write(color, gid);
}
