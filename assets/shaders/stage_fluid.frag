#version 460 core
#include <flutter/runtime_effect.glsl>

// Dynamic Fluid Background.
// Inspired by Apple Music Web / AMLL PixiRenderer’s four-layer composition and AMLL MeshGradientRenderer.

uniform float u_width;
uniform float u_height;
uniform float u_time;
uniform float u_blend;
uniform sampler2D u_from;
uniform sampler2D u_to;

out vec4 frag_color;

vec2 rotatePoint(vec2 p, float angle) {
  float s = sin(angle);
  float c = cos(angle);
  return vec2(p.x * c - p.y * s, p.x * s + p.y * c);
}

// Mirror and resample to prevent texture edges from showing on the rotated copy.
vec2 mirrorUv(vec2 uv) {
  return 1.0 - abs(mod(uv, 2.0) - 1.0);
}

// swirl (simplified of Apple Music twist).
vec2 swirl(vec2 p, float radius, float angle) {
  float dist = length(p);
  if (dist < radius) {
    float ratio = (radius - dist) / radius;
    p = rotatePoint(p, ratio * ratio * angle);
  }
  return p;
}

// Cover crossfade.
vec3 fetchCover(vec2 uv) {
  vec2 muv = mirrorUv(uv);
  vec3 toColor = texture(u_to, muv).rgb;
  if (u_blend < 0.999) {
    return mix(texture(u_from, muv).rgb, toColor, u_blend);
  }
  return toColor;
}

vec3 sampleLayer(
  vec2 p,
  vec2 center,
  float size,
  float angle,
  float twistAngle
) {
  vec2 q = p - center;
  q = swirl(q, size * 0.72, twistAngle);
  q = rotatePoint(q, angle);
  return fetchCover(q / size + 0.5);
}

vec3 renderFluid(vec2 p, float aspect, float t) {
  float maxSize = max(aspect, 1.0);
  float orbit = t * 0.32;

  // scale maintained as AMLL PixiRenderer：maxSize * (√2, 0.8, 0.5, 0.25)。
  vec2 center1 = vec2(0.0);
  vec2 center2 = vec2(-0.30 * aspect, -0.30);
  vec2 center3 = vec2(
    0.25 * aspect * cos(orbit),
    0.25 * aspect * sin(orbit)
  );
  vec2 center4 = vec2(
    0.025 * aspect * cos(t * 0.21 + 1.1),
    0.025 * aspect * sin(t * 0.17 + 0.4)
  );

  vec3 c1 = sampleLayer(
    p, center1, maxSize * 1.414, t * 0.11, 0.85 * sin(t * 0.23 + 0.3)
  );
  vec3 c2 = sampleLayer(
    p, center2, maxSize * 0.80, -t * 0.19 + 1.3, 0.95 * sin(t * 0.19 + 1.7)
  );
  vec3 c3 = sampleLayer(
    p, center3, maxSize * 0.50, t * 0.15 + 0.7, 0.75 * sin(t * 0.27 + 3.1)
  );
  vec3 c4 = sampleLayer(
    p, center4, maxSize * 0.25, -t * 0.23 + 2.1, 0.65 * sin(t * 0.31 + 4.6)
  );

  vec3 color = c1 * 0.34 + c2 * 0.28 + c3 * 0.22 + c4 * 0.16;

  // Slightly increase the saturation a bit more 
  // so that the four layers don't look grayish after blending.
  float luma = dot(color, vec3(0.299, 0.587, 0.114));
  color = mix(vec3(luma), color, 1.15);
  return color;
}

void main() {
  vec2 fragCoord = FlutterFragCoord().xy;
  vec2 size = vec2(max(u_width, 1.0), max(u_height, 1.0));
  vec2 uv = fragCoord / size;
  float aspect = size.x / size.y;
  vec2 p = vec2((uv.x - 0.5) * aspect, uv.y - 0.5);

  vec3 color = renderFluid(p, aspect, u_time * 0.5);

  // Soft radial vignetting.
  float dist = distance(uv, vec2(0.5));
  float vignette = smoothstep(0.82, 0.32, dist);
  color *= 0.84 + vignette * 0.16;

  // prevent jitter (gradient noise).
  color += vec3((fract(52.9829189 * fract(dot(fragCoord, vec2(0.06711056, 0.00583715)))) - 0.5) / 255.0);

  frag_color = vec4(clamp(color, 0.0, 1.0), 1.0);
}
