// GpuVertexAttr32 stores negative handedness at half length. Decode at the
// vertices: even three positive unit tangents can interpolate to zero.
float4 unpack_tangent(float3 t) {
    return dot(t, t) < 0.5625f ? float4(t * 2.0f, -1.0f) : float4(t, 1.0f);
}

float3 frame_normal(float3x4 m, float3 n, out float hand) {
    float3 c0 = float3(m[0][0], m[1][0], m[2][0]);
    float3 c1 = float3(m[0][1], m[1][1], m[2][1]);
    float3 c2 = float3(m[0][2], m[1][2], m[2][2]);
    float3 n0 = cross(c1, c2);
    hand = dot(c0, n0) < 0.0f ? -1.0f : 1.0f;
    float3 wn = (n0 * n.x + cross(c2, c0) * n.y + cross(c0, c1) * n.z) * hand;
    float l2 = dot(wn, wn);
    return l2 > 1e-30f ? wn * rsqrt(l2) : float3(0, 1, 0);
}

void transform_frame(float3x4 m, float3 normal, float4 tangent,
                     out float3 n, out float3 t, out float sign_b) {
    float hand;
    n = frame_normal(m, normal, hand);
    sign_b = tangent.w < 0.0f ? -hand : hand;
    t = mul(m, float4(tangent.xyz, 0.0f));
    t -= n * dot(t, n);
    float l2 = dot(t, t);
    if (l2 > 1e-10f) {
        t *= rsqrt(l2);
    } else {
        float3 up = abs(n.y) < 0.9f ? float3(0, 1, 0) : float3(1, 0, 0);
        t = normalize(cross(up, n));
    }
}

void interpolate_frame(float3x4 m, GpuVertexAttr32 a, GpuVertexAttr32 b, GpuVertexAttr32 c,
                       float3 w, out float3 n, out float3 t, out float sign_b) {
    float3 normal = a.normal * w.x + b.normal * w.y + c.normal * w.z;
    float4 tangent = unpack_tangent(a.tangent) * w.x + unpack_tangent(b.tangent) * w.y
                   + unpack_tangent(c.tangent) * w.z;
    if (dot(tangent.xyz, tangent.xyz) < 1e-12f) {
        // Choose the fallback in object space so a mirrored instance mirrors it too.
        float3 up = abs(normal.y) < 0.9f ? float3(0, 1, 0) : float3(1, 0, 0);
        tangent.xyz = cross(up, normal);
    }
    transform_frame(m, normal, tangent, n, t, sign_b);
}
