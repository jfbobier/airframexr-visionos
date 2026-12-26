//
//  Shaders.metal
//

// File for Metal kernel and shader functions

#include <metal_stdlib>
#include <simd/simd.h>

// Including header shared between this Metal shader code and Swift/C code executing Metal API commands
#import "ShaderTypes.h"

using namespace metal;

constant float CAS_SHARPNESS = 0.5f;
constant float CAS_BLEND = 0.25f;

typedef struct
{
    float3 position [[attribute(VertexAttributePosition)]];
    float2 texCoord [[attribute(VertexAttributeTexcoord)]];
} Vertex;

typedef struct
{
    float3 position [[attribute(VertexAttributePosition)]];
} VertexPosOnly;

typedef struct
{
    float4 position [[position]];
    float4 viewPosition;
    float4 color;
    float2 texCoord;
    float planeDoProximity;
} ColorInOutPlane;

typedef struct
{
    float4 position [[position]];
    float2 texCoord;
    float eyeStart [[flat]]; // Left or right half of the side-by-side video, even at u == 0.5.
} ColorInOut;

vertex ColorInOutPlane vertexShader(Vertex in [[stage_in]],
                               ushort amp_id [[amplification_id]],
                               constant UniformsArray & uniformsArray [[ buffer(BufferIndexUniforms) ]],
                               constant PlaneUniform & planeUniform [[ buffer(BufferIndexPlaneUniforms) ]])
{
    ColorInOutPlane out;

    Uniforms uniforms = uniformsArray.uniforms[uniformsArray.firstView + amp_id];
    
    float4 position = float4(in.position, 1.0);
    out.position = uniforms.projectionMatrix * uniforms.modelViewMatrix * planeUniform.planeTransform * position;
    out.viewPosition = uniforms.modelViewMatrix * planeUniform.planeTransform * position;
    out.texCoord = in.texCoord;
    out.color = planeUniform.planeColor;
    out.planeDoProximity = planeUniform.planeDoProximity;

    return out;
}

fragment float4 fragmentShader(ColorInOutPlane in [[stage_in]])
{
    float4 color = in.color;
    if (in.planeDoProximity >= 0.5) {
        float cameraDistance = ((-in.viewPosition.z / in.viewPosition.w));
        float cameraX = (in.viewPosition.x);
        float cameraY = (in.viewPosition.y);
        float distFromCenterOfCamera = clamp((2.0 - sqrt(cameraX*cameraX+cameraY*cameraY)) / 2.0, 0.0, 0.9);
        cameraDistance = clamp((1.5 - sqrt(cameraDistance))/1.5, 0.0, 1.0);
        
        color *= pow(distFromCenterOfCamera * cameraDistance, 2.2);
        color.a = in.color.a;
    }
    
    if (color.a <= 0.0) {
        discard_fragment();
        return float4(0.0, 0.0, 0.0, 0.0);
    }
    return color;
}

vertex ColorInOut hudVertexShader(Vertex in [[stage_in]],
                                  ushort amp_id [[amplification_id]],
                                  constant UniformsArray & uniformsArray [[ buffer(BufferIndexUniforms) ]],
                                  constant PlaneUniform & planeUniform [[ buffer(BufferIndexPlaneUniforms) ]])
{
    ColorInOut out;
    Uniforms uniforms = uniformsArray.uniforms[uniformsArray.firstView + amp_id];
    float4 position = float4(in.position, 1.0);
    out.position = uniforms.projectionMatrix * uniforms.modelViewMatrix * planeUniform.planeTransform * position;
    out.texCoord = in.texCoord;
    out.eyeStart = 0.0f;
    return out;
}

fragment half4 hudFragmentShader(ColorInOut in [[stage_in]],
                                 texture2d<half> in_tex [[texture(TextureIndexColor)]])
{
    constexpr sampler s(mag_filter::linear, min_filter::linear);
    return in_tex.sample(s, in.texCoord);
}

// from ALVR

// FFR_COMMON_SHADER_FORMAT

constant bool FFR_ENABLED [[ function_constant(ALVRFunctionConstantFfrEnabled) ]];
constant float2 EYE_SIZE_RATIO [[ function_constant(ALVRFunctionConstantFfrCommonShaderEyeSizeRatio) ]];
constant float2 CENTER_SIZE [[ function_constant(ALVRFunctionConstantFfrCommonShaderCenterSize) ]];
constant float2 CENTER_SHIFT [[ function_constant(ALVRFunctionConstantFfrCommonShaderCenterShift) ]];
constant float2 EDGE_RATIO [[ function_constant(ALVRFunctionConstantFfrCommonShaderEdgeRatio) ]];
constant bool CHROMAKEY_ENABLED [[ function_constant(ALVRFunctionConstantChromaKeyEnabled) ]];
constant float3 CHROMAKEY_COLOR [[ function_constant(ALVRFunctionConstantChromaKeyColor) ]];
constant float2 CHROMAKEY_LERP_DIST_RANGE [[ function_constant(ALVRFunctionConstantChromaKeyLerpDistRange) ]];
constant uint CHROMAKEY_MODE [[ function_constant(ALVRFunctionConstantChromaKeyMode) ]]; // 0: client key color, 1: streamer RGB, 2: streamer HSV
constant float4 CHROMAKEY_CHANNEL_0 [[ function_constant(ALVRFunctionConstantChromaKeyChannel0) ]];
constant float4 CHROMAKEY_CHANNEL_1 [[ function_constant(ALVRFunctionConstantChromaKeyChannel1) ]];
constant float4 CHROMAKEY_CHANNEL_2 [[ function_constant(ALVRFunctionConstantChromaKeyChannel2) ]];
constant float2 VRR_SCREEN_SIZE [[ function_constant(ALVRFunctionConstantVRRScreenSize) ]];
constant float2 VRR_PHYS_SIZE [[ function_constant(ALVRFunctionConstantVRRPhysSize) ]];
constant float ENCODING_GAMMA [[ function_constant(ALVRFunctionConstantEncodingGamma) ]];
constant float4 ENCODING_YUV_TRANSFORM_0 [[ function_constant(ALVRFunctionConstantEncodingYUVTransform0) ]];
constant float4 ENCODING_YUV_TRANSFORM_1 [[ function_constant(ALVRFunctionConstantEncodingYUVTransform1) ]];
constant float4 ENCODING_YUV_TRANSFORM_2 [[ function_constant(ALVRFunctionConstantEncodingYUVTransform2) ]];
constant float4 ENCODING_YUV_TRANSFORM_3 [[ function_constant(ALVRFunctionConstantEncodingYUVTransform3) ]];

// Inverse of the streamer's axis-aligned quadratic. Measured from the
// nearest edge of the unit-slope center, d = z + r*(r-1)*z*z/edge.
// The rationalized root stays finite at the join and for a unit ratio.
static float2 videoUV(float2 uv, float eyeStart) {
    if (!FFR_ENABLED) return uv;
    const bool right = eyeStart > 0.0f;
    const float2 p = float2(2.0f * (right ? 1.0f - uv.x : uv.x), uv.y);
    const float2 r = EDGE_RATIO;
    const float2 lo = 0.5f * (1.0f - CENTER_SIZE) * (1.0f + CENTER_SHIFT);
    const float2 hi = lo + CENTER_SIZE;
    const float2 mid = clamp(p, lo, hi);
    const float2 d = p - mid;
    const float2 edge = max(select(1.0f - hi, lo, d < 0.0f), float2(1.0e-7f));
    const float2 z = 2.0f * d / (1.0f + sqrt(1.0f + 4.0f * r * (r - 1.0f) * abs(d) / edge));
    const float2 q = ((mid - lo + z) * r + lo) * EYE_SIZE_RATIO / (1.0f + (r - 1.0f) * CENTER_SIZE);
    return float2(right ? 1.0f - q.x * 0.5f : q.x * 0.5f, q.y);
}

// The last partial texel can include padding. Both eyes pack from the outside in.
static float2 videoLimit(float2 size) {
    const float2 eye = float2(size.x * 0.5f, size.y);
    return FFR_ENABLED ? max(float2(1.0f), floor(eye * EYE_SIZE_RATIO)) : eye;
}


// VERTEX_SHADER

ColorInOut videoFrameVertexShaderCommon(ushort vertexID [[vertex_id]],
                               int which,
                               matrix_float4x4 projectionMatrix,
                               matrix_float4x4 modelViewMatrixFrame,
                               simd_float4 tangents)
{
    ColorInOut out;

    float2 uv = float2(float((vertexID << ushort(1)) & 2u) * 0.5, 1.0 - (float(vertexID & ushort(2)) * 0.5));
    float4 position = float4((uv * float2(2.0, -2.0)) + float2(-1.0, 1.0), -500.0, 1.0);

    if (position.x < 1.0) {
        position.x *= tangents[0] * 500.0;
    }
    else {
        position.x *= tangents[1] * 500.0;
    }
    if (position.y < 1.0) {
        position.y *= tangents[3] * 500.0;
    }
    else {
        position.y *= tangents[2] * 500.0;
    }
    out.position = projectionMatrix * modelViewMatrixFrame * position;
    out.eyeStart = which == 0 ? 0.0f : 0.5f;
    out.texCoord = float2(uv.x * 0.5 + out.eyeStart, uv.y);

    return out;
}

vertex ColorInOut videoFrameVertexShader(ushort vertexID [[vertex_id]],
                               ushort amp_id [[amplification_id]],
                               constant UniformsArray & uniformsArray [[ buffer(BufferIndexUniforms) ]])
{
    int which = uniformsArray.firstView + amp_id;
    Uniforms uniforms = uniformsArray.uniforms[which];
    
    return videoFrameVertexShaderCommon(vertexID, which, uniforms.projectionMatrix, uniforms.modelViewMatrixFrame, uniforms.tangents);
}

// The ring between the declared frame and the edge of the view: 10 vertices, a triangle strip of 4 quads around the frame quad. Inner vertices sit on the
// frame quad's corners, outer ones far outside the view. Both carry the corner's texCoord and eye to extend the edge without overdrawing the frame.
// A dedicated eye uses a single invocation, so amplification_id alone cannot select its half.
vertex ColorInOut videoFrameBorderVertexShader(ushort vertexID [[vertex_id]],
                               ushort amp_id [[amplification_id]],
                               constant UniformsArray & uniformsArray [[ buffer(BufferIndexUniforms) ]])
{
    int which = uniformsArray.firstView + amp_id;
    Uniforms uniforms = uniformsArray.uniforms[which];
    // corners in strip order: top-left, top-right, bottom-right, bottom-left, top-left (same uv as the frame quad's vertices 0..3)
    const float2 cornerUV[5] = { float2(0.0, 1.0), float2(1.0, 1.0), float2(1.0, 0.0), float2(0.0, 0.0), float2(0.0, 1.0) };
    float2 uv = cornerUV[vertexID >> ushort(1)];
    bool outer = (vertexID & ushort(1)) == 0;

    // the frame quad's own extents (tangents: left, right, top, bottom), pushed out by 4 (tan 76 degrees) for the outer vertices
    float4 t = uniforms.tangents + (outer ? 4.0 : 0.0);
    float x = (uv.x < 0.5 ? -t[0] : t[1]) * 500.0;
    float y = (uv.y > 0.5 ? -t[3] : t[2]) * 500.0;

    ColorInOut out;
    out.position = uniforms.projectionMatrix * uniforms.modelViewMatrixFrame * float4(x, y, -500.0, 1.0);
    out.eyeStart = which == 0 ? 0.0f : 0.5f;
    out.texCoord = float2(uv.x * 0.5 + out.eyeStart, uv.y);
    return out;
}

float3 NonlinearToLinearRGB(float3 color) {
    const float DIV12 = 1. / 12.92;
    const float DIV1 = 1. / 1.055;
    const float THRESHOLD = 0.04045;
    const float3 GAMMA = float3(2.4);
        
    float3 condition = float3(color.r < THRESHOLD, color.g < THRESHOLD, color.b < THRESHOLD);
    float3 lowValues = color * DIV12;
    float3 highValues = pow((color + 0.055) * DIV1, GAMMA);
    return condition * lowValues + (1.0 - condition) * highValues;
}

float3 EncodingNonlinearToLinearRGB(float3 color, float gamma) {
    float3 ret;
    ret.r = color.r < 0.0 ? color.r : pow(color.r, gamma);
    ret.g = color.g < 0.0 ? color.g : pow(color.g, gamma);
    ret.b = color.b < 0.0 ? color.b : pow(color.b, gamma);
    return ret;
}

half3 NonlinearToLinearRGB_half(half3 color) {
    const half DIV12 = 1. / 12.92;
    const half DIV1 = 1. / 1.055;
    const half THRESHOLD = 0.04045;
    const half GAMMA = 2.4;
      
    return half3(color.r < THRESHOLD ? (color.r * DIV12) : pow((color.r + 0.055h) * DIV1, GAMMA), color.g < THRESHOLD ? (color.g * DIV12) : pow((color.g + 0.055h) * DIV1, GAMMA), color.b < THRESHOLD ? (color.b * DIV12) : pow((color.b + 0.055h) * DIV1, GAMMA));
}

half3 EncodingNonlinearToLinearRGB_half(half3 color, half gamma) {
    half3 ret;
    ret.r = color.r < 0.0 ? color.r : pow(color.r, gamma);
    ret.g = color.g < 0.0 ? color.g : pow(color.g, gamma);
    ret.b = color.b < 0.0 ? color.b : pow(color.b, gamma);
    return ret;
}

half colorclose_hsv(half3 hsv, half3 keyHsv, half2 tol)
{
    // Saturation or value too low, don't consider it at all.
    if (hsv.b < 0.001 || hsv.g < 0.001) {
        return 1.0;
    }
    half3 weights = half3(4., 1., 2.);
    half tmp = length(weights * (keyHsv - hsv));
    if (tmp < tol.x)
      return 0.0;
   	else if (tmp < tol.y)
      return (tmp - tol.x)/(tol.y - tol.x);
   	else
      return 1.0;
}

half3 rgb2hsv(half3 rgb) {
    half Cmax = max(rgb.r, max(rgb.g, rgb.b));
    half Cmin = min(rgb.r, min(rgb.g, rgb.b));
    half delta = Cmax - Cmin;
    half3 hsv = half3(0., 0., Cmax);

    if(Cmax > Cmin) {
        hsv.y = delta / Cmax;

        if(rgb.r == Cmax) {
            hsv.x = (rgb.g - rgb.b) / delta;
        } else {
            if (rgb.g == Cmax) {
                hsv.x = 2. + (rgb.b - rgb.r) / delta;
            } else {
                hsv.x = 4. + (rgb.r - rgb.g) / delta;
            }
        }
        hsv.x = fract(hsv.x / 6.);
    }
    
    return hsv;
}

// Smoothstep from edge0 to edge1 where edge0 may be above edge1 (a falling ramp)
float3 chromaKeyRamp(float3 edge0, float3 edge1, float3 x) {
    float3 span = edge1 - edge0;
    float3 t = saturate((x - edge0) / select(span, float3(1.0), span == 0.0));
    t = select(t, step(edge0, x), span == 0.0);
    return t * t * (3.0 - 2.0 * t);
}

// The streamer's chroma key (ALVR video.passthrough, same math as the standalone clients):
// opacity is the max over the three channels of the rising ramp below the key range
// (start) and above it (end); 0 means keyed out.
half chromaKeyMaskFromStreamer(half3 rgb) {
    float3 current = float3(rgb);
    if (CHROMAKEY_MODE == 2) {
        current = float3(rgb2hsv(rgb));
    }
    float3 startMax = float3(CHROMAKEY_CHANNEL_0.x, CHROMAKEY_CHANNEL_1.x, CHROMAKEY_CHANNEL_2.x);
    float3 startMin = float3(CHROMAKEY_CHANNEL_0.y, CHROMAKEY_CHANNEL_1.y, CHROMAKEY_CHANNEL_2.y);
    float3 endMin = float3(CHROMAKEY_CHANNEL_0.z, CHROMAKEY_CHANNEL_1.z, CHROMAKEY_CHANNEL_2.z);
    float3 endMax = float3(CHROMAKEY_CHANNEL_0.w, CHROMAKEY_CHANNEL_1.w, CHROMAKEY_CHANNEL_2.w);
    float3 startMask = chromaKeyRamp(startMin, startMax, current);
    float3 endMask = chromaKeyRamp(endMin, endMax, current);
    return half(max(max(startMask.x, max(startMask.y, startMask.z)), max(endMask.x, max(endMask.y, endMask.z))));
}

half4 videoFrameFragmentShader_common(half3 color_in, half3 key_in) {
    half3 color = EncodingNonlinearToLinearRGB_half(color_in, ENCODING_GAMMA);
    // The unsharpened picture always drives opacity, including the border ring.
    const half3 keyColor = CHROMAKEY_ENABLED ? EncodingNonlinearToLinearRGB_half(key_in, ENCODING_GAMMA) : color;
    
    half4 colorOut = half4(color.rgb, 1.0);
    // Keyed pixels are WRITTEN transparent (premultiplied zero), not discarded: a discarded fragment would leave whatever the render pass cleared
    // to in place. This pipeline does not blend, so the zero replaces the pixel and the compositor shows the room there: between games (the idle
    // colour), around the desktop mirror (its background is the idle colour), never in a game, which paints its own picture.
    if (CHROMAKEY_ENABLED && CHROMAKEY_MODE != 0) {
        half mask = chromaKeyMaskFromStreamer(keyColor);
        // Premultiplied alpha, as the compositor expects
        return half4(colorOut.rgb * mask, colorOut.a * mask);
    }
    else if (CHROMAKEY_ENABLED) {
        half4 chromaKeyHSV = half4(rgb2hsv(half3(CHROMAKEY_COLOR)), 1.0);
        half4 newHSV = half4(rgb2hsv(keyColor), 1.0);
        half mask = colorclose_hsv(newHSV.rgb, chromaKeyHSV.rgb, half2(CHROMAKEY_LERP_DIST_RANGE));
        if (mask <= 0.0) {
            return half4(0.0h);
        }
        
        colorOut = half4((colorOut.rgb * mask) - (half3(CHROMAKEY_COLOR) * (1.0 - mask)), colorOut.a * mask);
        return colorOut;
        //return float4(color.rgb, mask);
    }
    else {
        return colorOut;
    }
    
    // Brighten the scene to examine blocking artifacts/smearing
    //color = pow(color, 1.0 / 2.4);

    /*const float3x3 linearToDisplayP3 = {
        float3(1.2249, -0.0420, -0.0197),
        float3(-0.2247, 1.0419, -0.0786),
        float3(0.0, 0.0, 1.0979),
    };*/
    
    //technically not accurate, since sRGB is below 1.0, but it makes colors pop a bit
    //color = linearToDisplayP3 * color;
}

half4 videoFrameFragmentShader_common(half3 color) {
    return videoFrameFragmentShader_common(color, color);
}

// The correction on a flat side of a step would draw a halo. Bound it by
// half the smaller contrast to the two outer taps, reusing the same reads.
static half2 limitedCorrection(half2 center, half2 lo, half2 hi, half phase, half gain, half amount) {
    const half2 delta = gain * (center - mix(lo, hi, half2(phase)));
    if (amount == 0.0h) return delta;
    const half2 limit = 0.5h * min(abs(center - lo), abs(center - hi));
    return mix(delta, clamp(delta, -limit, limit), half2(amount));
}

static half2 sampleVideoPlane(texture2d<half> tex, float2 uv, float eyeStart, float2 uvFootprint2, bool chroma) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear, mip_filter::none);
    const float2 size = float2(tex.get_width(), tex.get_height());
    const float2 footprint2 = uvFootprint2 * size * size;
    // Fade the cubic lobes independently around the old 0.9 threshold. When
    // either axis is undersampled, taper the whole kernel back to bilinear.
    const float largest = max(footprint2.x, footprint2.y);
    const float fade = 1.0f - smoothstep(1.0f, 1.125f * 1.125f, largest);
    // For unkeyed video, keep full cubic colour at the optical centre of
    // the 4:2:0 profiles and retire the outer taps earlier in the periphery.
    // A key must always see the same reconstruction for the frame and ring.
    const float low = chroma ? 0.55f : 0.85f;
    const float high = chroma ? 0.70f : 0.95f;
    const float2 strength = fade * (1.0f - smoothstep(float2(low * low), float2(high * high), footprint2));

    // Texture clamp alone allows taps to cross the internal eye boundary.
    const float2 limit = videoLimit(size);
    const float first = (eyeStart > 0.0f ? size.x - limit.x : 0.0f) + 0.5f;
    const float last = (eyeStart > 0.0f ? size.x : limit.x) - 0.5f;
    const float2 pos = clamp(uv * size, float2(first, 0.5f), float2(last, limit.y - 0.5f));
    if (all(strength == 0.0f)) return tex.sample(s, pos).rg;

    // Preserve full cubic in both axes. Limit new lobes as we approach
    // the old switch to bilinear, where a halo would be a regression.
    const float limitEnd = chroma ? 0.60f : 0.90f;
    const half amount = half(smoothstep(low * low, limitEnd * limitEnd, largest));
    const float2 base = floor(pos - 0.5f) + 0.5f;
    const float2 f = pos - base;
    // Blend the 1D Catmull-Rom weights with linear weights before combining
    // the two inner taps. The outer weights sum to -a on each axis.
    const float2 a = 0.5f * strength * f * (1.0f - f);
    const float2 middle = 1.0f + a;
    float2 center = base + (f + a * (3.0f * f - 1.0f)) / middle;
    center = clamp(center, float2(first, 0.5f), float2(last, limit.y - 0.5f));
    const half2 value = tex.sample(s, center).rg;
    half2 correction = half2(0.0h);
    if (strength.x > 0.0f) {
        const float2 lo = float2(max(first, base.x - 1.0f), center.y);
        const float2 hi = float2(min(last, base.x + 2.0f), center.y);
        correction += limitedCorrection(value, tex.sample(s, lo).rg, tex.sample(s, hi).rg,
                                        half(f.x), half(a.x * middle.y), amount);
    }
    if (strength.y > 0.0f) {
        const float2 lo = float2(center.x, max(0.5f, base.y - 1.0f));
        const float2 hi = float2(center.x, min(limit.y - 0.5f, base.y + 2.0f));
        correction += limitedCorrection(value, tex.sample(s, lo).rg, tex.sample(s, hi).rg,
                                        half(f.y), half(a.y * middle.x), amount);
    }
    // Five-tap weight sum after dropping the four corners.
    return value + correction / half(1.0f - a.x * a.y);
}

// Luma adaptation of AMD FidelityFX CAS, Copyright (c) 2017-2019 Advanced Micro Devices, Inc.
// MIT license in LICENSE. Reuse the reconstructed center and approximate linear light with Y' squared.
static float casLuma(float c, float n, float s, float w, float e) {
    const float lo = min(c, min(min(n, s), min(w, e)));
    const float hi = max(c, max(max(n, s), max(w, e)));
    if (lo <= 0.0f || hi >= 1.0f || hi == lo) return c;
    const float amplitude = sqrt(min(lo * lo, 1.0f - hi * hi) / max(hi * hi, 1.0e-6f));
    const float weight = -amplitude / (8.0f - 3.0f * CAS_SHARPNESS);
    const float linear = (c*c + weight * (n*n + s*s + w*w + e*e)) / (1.0f + 4.0f * weight);
    return clamp(sqrt(max(0.0f, linear)), lo, hi);
}

static half sharpenVideo(texture2d<half> tex, float2 uv, float eyeStart, float2 uvFootprint2, half luma) {
    constexpr sampler samp(coord::pixel, address::clamp_to_edge, filter::linear, mip_filter::none);
    const float2 size = float2(tex.get_width(), tex.get_height());
    const float2 footprint2 = uvFootprint2 * size * size;
    // Avoid amplifying aliasing where the compositor keeps fewer samples than the stream supplies.
    const float fade = 1.0f - smoothstep(1.0f, 1.125f * 1.125f, max(footprint2.x, footprint2.y));
    if (fade <= 0.0f) return luma;
    const float2 limit = videoLimit(size);
    const float first = (eyeStart > 0.0f ? size.x - limit.x : 0.0f) + 0.5f;
    const float last = (eyeStart > 0.0f ? size.x : limit.x) - 0.5f;
    const float2 p = clamp(uv * size, float2(first, 0.5f), float2(last, limit.y - 0.5f));
    const float n = tex.sample(samp, p - float2(0.0f, 1.0f)).r;
    const float s = tex.sample(samp, float2(p.x, min(limit.y - 0.5f, p.y + 1.0f))).r;
    const float w = tex.sample(samp, float2(max(first, p.x - 1.0f), p.y)).r;
    const float e = tex.sample(samp, float2(min(last, p.x + 1.0f), p.y)).r;
    return half(mix(float(luma), casLuma(float(luma), n, s, w, e), CAS_BLEND * fade));
}

half4 videoFrameBiPlanar(float2 texCoord, float eyeStart, texture2d<half> in_tex_y, texture2d<half> in_tex_uv, bool sharpen) {
    const float2 uv = videoUV(texCoord, eyeStart);
    // Differentiate the packed UV before clamping. Each plane measures its own footprint.
    const float2 dx = dfdx(uv), dy = dfdy(uv);
    const float2 uvFootprint2 = dx * dx + dy * dy;
    const half y = sampleVideoPlane(in_tex_y, uv, eyeStart, uvFootprint2, false).r;
    const bool subsampled = in_tex_uv.get_width() * 2u == in_tex_y.get_width() &&
                            in_tex_uv.get_height() * 2u == in_tex_y.get_height();
    const half2 cbcr = sampleVideoPlane(in_tex_uv, uv, eyeStart, uvFootprint2, subsampled && !CHROMAKEY_ENABLED);
    half4 ycbcr = half4(y, cbcr, 1.0h);

    const matrix_half4x4 transform = matrix_half4x4(
        half4(ENCODING_YUV_TRANSFORM_0),
        half4(ENCODING_YUV_TRANSFORM_1),
        half4(ENCODING_YUV_TRANSFORM_2),
        half4(ENCODING_YUV_TRANSFORM_3)
    );
    
    if (sharpen) {
        // Keyed transparency uses the original sample. The extra color
        // conversion drops out when the pipeline has no key.
        const half3 keyColor = CHROMAKEY_ENABLED ? NonlinearToLinearRGB_half((transform * ycbcr).rgb) : half3(0.0h);
        ycbcr.r = sharpenVideo(in_tex_y, uv, eyeStart, uvFootprint2, ycbcr.r);
        return videoFrameFragmentShader_common(NonlinearToLinearRGB_half((transform * ycbcr).rgb), keyColor);
    }
    return videoFrameFragmentShader_common(NonlinearToLinearRGB_half((transform * ycbcr).rgb));
}

half3 videoFrameSampleSecretYpCbCrFormats(float2 texCoord, float eyeStart, texture2d<half> tex) {
    constexpr sampler s(mip_filter::none, mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    const float2 size = float2(tex.get_width(), tex.get_height());
    const float2 limit = videoLimit(size);
    const float2 origin = float2(eyeStart > 0.0f ? size.x - limit.x : 0.0f, 0.0f);
    const float2 p = clamp(videoUV(texCoord, eyeStart) * size, origin + 0.5f, origin + limit - 0.5f);
    return tex.sample(s, p / size).rgb;
}

fragment half4 videoFrameFragmentShader_YpCbCrBiPlanar(ColorInOut in [[stage_in]], texture2d<half> in_tex_y, texture2d<half> in_tex_uv,
                                                      constant uint &sharpen [[buffer(BufferIndexVideoOptions)]]) {
    return videoFrameBiPlanar(in.texCoord, in.eyeStart, in_tex_y, in_tex_uv, sharpen != 0u);
}

fragment half4 videoFrameFragmentShader_SecretYpCbCrFormats(ColorInOut in [[stage_in]], texture2d<half> in_tex_y) {
    return videoFrameFragmentShader_common(videoFrameSampleSecretYpCbCrFormats(in.texCoord, in.eyeStart, in_tex_y));
}

// The ring outside the declared frame (videoFrameBorderVertexShader): the same pixel's key mask, but black. Opaque black where the frame's edge is
// picture (a game), transparent where it is the key colour (the idle frame, the desktop mirror's background): the room shows all the way out.
// Without a chroma key the common function returns alpha 1, so the ring is opaque black, as the clear colour already is.
fragment half4 videoFrameBorderFragmentShader_YpCbCrBiPlanar(ColorInOut in [[stage_in]], texture2d<half> in_tex_y, texture2d<half> in_tex_uv) {
    return half4(0.0h, 0.0h, 0.0h, videoFrameBiPlanar(in.texCoord, in.eyeStart, in_tex_y, in_tex_uv, false).a);
}

fragment half4 videoFrameBorderFragmentShader_SecretYpCbCrFormats(ColorInOut in [[stage_in]], texture2d<half> in_tex_y) {
    return half4(0.0h, 0.0h, 0.0h, videoFrameFragmentShader_common(videoFrameSampleSecretYpCbCrFormats(in.texCoord, in.eyeStart, in_tex_y)).a);
}

// In-pass depth reset for the wireframe and proximity overlays. Amplification routes the
// same clip-space triangle to each eye. The pipeline has no fragment function.
vertex float4 clearDepthVertexShader(uint vertexID [[vertex_id]],
                                     constant float &depth [[buffer(BufferIndexDepthClear)]]) {
    const float2 corners[3] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
    return float4(corners[vertexID], depth, 1.0f);
}

struct CopyVertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex CopyVertexOut copyVertexShader(constant VertexPosOnly* inArr [[buffer(BufferIndexMeshPositions)]], uint vertexID [[vertex_id]], constant rasterization_rate_map_data &vrr [[buffer(BufferIndexVRR)]]) {
    CopyVertexOut out;
    rasterization_rate_map_decoder map(vrr);
    
    // generate vertices in-shader, not sure if fast or slow tbh
    /*const uint gridSize = 128;

    ushort x = (vertexID >> 1) % gridSize;
    ushort y = (vertexID & 1) + (((vertexID >> 1) / gridSize) % (gridSize-1));
    ushort idx = (vertexID >= (gridSize-1)*gridSize*2) ? 1 : 0;
    float otherEye = idx ? 1.0 : 0.0;

    // Normalize coordinates to the range [0, 1]
    float2 uv = float2(
        (float(x) / float(gridSize - 1)),
        (float(y) / float(gridSize - 1))
    );

    // Normalize coordinates to the range [-1, 1]ish
    out.position = float4((uv * float2(2.0, -1.0)) + float2(-1.0, otherEye), otherEye, 1.0);
    out.uv = map.map_screen_to_physical_coordinates(uv * VRR_SCREEN_SIZE, idx);*/
    
    float2 uv = inArr[vertexID].position.xy;
    float otherEye = inArr[vertexID].position.z;
    ushort idx = (otherEye != 0.0) ? 1.0 : 0.0;
    out.position = float4((uv * float2(2.0, -1.0)) + float2(-1.0, otherEye), otherEye, 1.0);
    out.uv = map.map_screen_to_physical_coordinates(uv * VRR_SCREEN_SIZE, idx);
    
    return out;
}

//constant rasterization_rate_map_data &vrr [[buffer(BufferIndexVRR)]]
fragment half4 copyFragmentShader(CopyVertexOut in [[stage_in]], texture2d_array<half> in_tex) {
    constexpr sampler colorSampler(coord::pixel,
                    address::clamp_to_edge,
                    filter::linear);
    ushort idx = in.position.z != 0.0 ? 1 : 0;
    
    half4 color = in_tex.sample(colorSampler, in.uv, idx);
    //half4 color = half4(in.uv.x, in.uv.y, 0.0, 1.0);

    return color;
}
