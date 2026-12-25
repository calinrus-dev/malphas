// GPU particles: ring-buffer emission, integration with SDF and floor bounce, and additive billboards.
#include "scene_common.slang"
#include "sdf_sample.slang"

struct Particle64 {
    float3 pos;
    float  age;
    float3 vel;
    float  lifetime;
    float3 color;
    float  size;
    float  gravity;
    float  drag;
    float  floor_y;
    uint   restitution_stretch; // two halves
};

struct ParticleEmitter80 {
    float3 pos;
    float  radius;
    float3 dir;
    float  speed;
    float3 color;
    float  size;
    float  spread;
    float  lifetime;
    float  gravity;
    float  drag;
    float  restitution;
    float  floor_y;
    float  stretch;
    uint   count;
};

struct DrawIndirectCommand {
    uint vertex_count;
    uint instance_count;
    uint first_vertex;
    uint first_instance;
};

struct ParticlePush128 {
    Particle64*          particles;
    uint*                alive;
    DrawIndirectCommand* draw;
    uint64_t             scene; // step: SDF clipmap, 0 when the renderer traces rays instead. draw: camera.
    ParticleEmitter80    emitter;
    uint                 first_slot;
    uint                 slot_count; // emit: ring size. step: slots written so far.
    uint                 seed;
    float                dt;
};

[[vk::push_constant]]
ConstantBuffer<ParticlePush128> pc;

float rand01(inout uint state) {
    state = state * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return float(((word >> 22u) ^ word) >> 8u) * (1.0f / 16777216.0f);
}

float3 rand_unit(inout uint state) {
    float z = rand01(state) * 2.0f - 1.0f;
    float phi = rand01(state) * (2.0f * PI);
    return float3(sqrt(max(1.0f - z * z, 0.0f)) * float2(cos(phi), sin(phi)), z).xzy;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_particles_emit(uint3 id : SV_DispatchThreadID) {
    if (id.x < pc.emitter.count) {
        ParticleEmitter80 e = pc.emitter;
        uint rng = (id.x + 1u) * 0x9E3779B9u ^ pc.seed * 0x85EBCA6Bu;
        rand01(rng);

        Particle64 p;
        p.pos      = e.pos + rand_unit(rng) * (e.radius * pow(rand01(rng), 1.0f / 3.0f));
        p.age      = 0.0f;
        float3 dir = lerp(e.dir, rand_unit(rng), e.spread);
        p.vel      = dir * (rsqrt(max(dot(dir, dir), 1e-8f)) * e.speed * lerp(0.5f, 1.0f, rand01(rng)));
        p.lifetime = e.lifetime * lerp(0.5f, 1.0f, rand01(rng));
        p.color    = e.color;
        p.size     = e.size;
        p.gravity  = e.gravity;
        p.drag     = e.drag;
        p.floor_y  = e.floor_y;
        p.restitution_stretch = f32tof16(e.restitution) | (f32tof16(e.stretch) << 16u);
        pc.particles[(pc.first_slot + id.x) % pc.slot_count] = p;
    }
}

// Moves the particle out of the surface and reflects the velocity that goes into it.
void bounce(inout Particle64 p, float3 n, float depth) {
    p.pos += n * depth;
    float into = dot(p.vel, n);
    if (into < 0.0f) p.vel -= n * (into * (1.0f + f16tof32(p.restitution_stretch & 0xFFFFu)));
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_particles_step(uint3 id : SV_DispatchThreadID) {
    bool alive = false;
    if (id.x < pc.slot_count) {
        Particle64 p = pc.particles[id.x];
        p.age += pc.dt;
        alive = p.age < p.lifetime;
        p.vel.y -= p.gravity * pc.dt;
        p.vel   *= exp(-p.drag * pc.dt);
        p.pos   += p.vel * pc.dt;
        if (pc.scene != 0ULL) {
            SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)pc.scene;
            if (hdr[0].flags != 0u) {
                uint cascade;
                float d = sample_sdf(sdf_field(pc.scene), p.pos, cascade);
                if (d < p.size) bounce(p, sample_sdf_normal(pc.scene, p.pos), p.size - d);
            }
        }
        float under = p.floor_y + p.size - p.pos.y;
        if (under > 0.0f) bounce(p, float3(0.0f, 1.0f, 0.0f), under);
        pc.particles[id.x].pos = p.pos;
        pc.particles[id.x].age = p.age;
        pc.particles[id.x].vel = p.vel;
    }

    uint first = 0u;
    uint count = WaveActiveCountBits(alive);
    uint lane  = WavePrefixCountBits(alive);
    if (WaveIsFirstLane()) InterlockedAdd(pc.draw[0].instance_count, count, first);
    first = WaveReadLaneFirst(first);
    if (alive) pc.alive[first + lane] = id.x;
}

struct ParticleVSOut {
    float4 sv_pos : SV_Position;
    float2 uv     : TEXCOORD0;
    nointerpolation float3 color : TEXCOORD1;
};

// The quad faces the camera with its long side on the velocity, stretched by the distance covered in `stretch` seconds.
[shader("vertex")]
ParticleVSOut vs_particles(uint vid : SV_VertexID, uint inst : SV_VulkanInstanceID) {
    Particle64  p   = pc.particles[pc.alive[inst]];
    CameraData* cam = (CameraData*)pc.scene;
    static const float2 corners[6] = {
        float2(-1.0f, -1.0f), float2(1.0f, -1.0f), float2(1.0f, 1.0f),
        float2(-1.0f, -1.0f), float2(1.0f, 1.0f), float2(-1.0f, 1.0f)
    };
    float2 uv = corners[vid];

    float3 view  = normalize(cam[0].cam_local_m - p.pos);
    float3 along = p.vel - view * dot(p.vel, view);
    float  speed = length(along);
    float3 side  = cross(view, abs(view.y) < 0.99f ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f));
    float3 up    = (speed > 1e-3f) ? along / speed : normalize(cross(side, view));
    float  half_length = p.size + 0.5f * speed * f16tof32(p.restitution_stretch >> 16u);
    float3 wp = p.pos + cross(up, view) * (uv.x * p.size) + up * (uv.y * half_length);

    float t = saturate(p.age / p.lifetime);
    ParticleVSOut o;
    o.sv_pos = mul(cam[0].view_proj, float4(wp, 1.0f));
    o.uv     = uv;
    o.color  = p.color * (1.0f - t * t);
    return o;
}

[shader("fragment")]
float4 fs_particles(ParticleVSOut input) : SV_Target0 {
    float falloff = saturate(1.0f - dot(input.uv, input.uv));
    return float4(input.color * (falloff * falloff), 0.0f);
}
