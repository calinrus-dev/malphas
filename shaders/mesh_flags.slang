#pragma once
// Match MMSH and GpuMeshBounds32. Instance bits 0 and 1 are active and alpha blend.
static const uint MESH_SPHERE_PROXY = 4u;
static const uint MESH_SKYLIGHT = 8u;
static const uint MESH_HULL = 64u; // in open_faces
// Derived from the assigned instance material, independent of the mesh default.
static const uint INSTANCE_EMPTY_COVERAGE = 16u;
static const uint INSTANCE_ALPHA_TEST = 32u;
