#version 440
// Soft shadow of the Dock's label and the desktop's sheets (DockGlassPanel.qml). Drawn in two passes, one per direction, over the alpha of `shape`.
//
// It is the blur behind the Canvas shadowBlur it replaces: three box blurs of 2 * radius + 1 px, one after the other. Three equal boxes in a
// row are one filter of 6 * radius + 1 taps whose weights are known exactly, and a box is separable, so the picture is the same one.
layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;

layout(std140, binding = 0) uniform buf {
    mat4 qt_Matrix;
    float qt_Opacity;
    float radius;       // half of the Canvas shadowBlur, a whole number of px (at most 22)
    vec2 texel;         // 1 / item size
    float down;         // shadow offset, px (second pass)
    float strength;     // shadow opacity (second pass)
    float compose;      // 0 = first pass: blur sideways; 1 = second pass: blur up and down, then keep only what lies outside the shape
};

layout(binding = 1) uniform sampler2D shape;       // the bubble, hard edged
layout(binding = 2) uniform sampler2D blurred;     // what the first pass drew (the first pass gets the shape here)

float c2(float m) { return m < 2.0 ? 0.0 : m * (m - 1.0) * 0.5; }
// share of the taps that land i px from the centre after three boxes of n = 2r + 1
float weight(float i, float r)
{
    float n = 2.0 * r + 1.0, j = i + 3.0 * r;
    return (c2(j + 2.0) - 3.0 * c2(j - n + 2.0) + 3.0 * c2(j - 2.0 * n + 2.0)) / (n * n * n);
}

void main()
{
    vec2 dir = compose > 0.5 ? vec2(0.0, texel.y) : vec2(texel.x, 0.0);
    float s = 0.0;
    for (int i = -66; i <= 66; ++i) {
        float f = float(i);
        if (abs(f) <= 3.0 * radius)
            s += weight(f, radius) * texture(blurred, qt_TexCoord0 + dir * (f - down)).a;
    }
    if (compose > 0.5) {
        // shadow, the black shape over it, then the shape cut out again (what the Canvas did with "destination-out")
        float a = texture(shape, qt_TexCoord0).a;
        s *= strength;
        s = (a + s * (1.0 - a)) * (1.0 - a);
    }
    fragColor = vec4(0.0, 0.0, 0.0, s) * qt_Opacity;
}
