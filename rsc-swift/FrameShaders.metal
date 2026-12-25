#include <metal_stdlib>
using namespace metal;

struct FrameVertex {
    float4 position [[position]];
    float2 uv;
};

// a single triangle covering the whole viewport
vertex FrameVertex frame_vertex(uint vid [[vertex_id]]) {
    float2 corner = float2((vid << 1) & 2, vid & 2);

    FrameVertex out;
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    out.uv = float2(corner.x, 1.0 - corner.y);
    return out;
}

// "sharp bilinear": each game pixel is drawn as a solid block, and only the
// screen pixels its edges fall on are blended. at a non-integer scale (about
// 2.6x on iPads) plain nearest filtering makes some pixels a screen pixel
// wider than others, which shimmers as the camera turns. needs a linear
// sampler
fragment float4 frame_fragment(FrameVertex in [[stage_in]],
                               texture2d<float> frame [[texture(0)]],
                               sampler frame_sampler [[sampler(0)]]) {
    float2 size = float2(frame.get_width(), frame.get_height());
    float2 texel = in.uv * size;

    // screen pixels per game pixel
    float2 scale = 1.0 / max(abs(float2(dfdx(texel.x), dfdy(texel.y))), 1e-5);

    float2 whole = floor(texel);
    float2 offset = texel - whole - 0.5;
    float2 solid = max(0.5 - 0.5 / scale, 0.0);
    float2 blend = (offset - clamp(offset, -solid, solid)) * scale + 0.5;

    float2 uv = (whole + blend) / size;

    // the client leaves the top byte (alpha) as 0
    return float4(frame.sample(frame_sampler, uv).rgb, 1.0);
}
