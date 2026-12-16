#ifndef MALPHAS_PROBE_DISPATCH_H
#define MALPHAS_PROBE_DISPATCH_H
#include <stdint.h>
#include <stddef.h>

typedef void (*ProbeDispatch)(const void *push, uint32_t x, uint32_t y, uint32_t z);
extern const size_t scene_bytes;
extern const uint32_t push_bytes;
int probe_scene(void *mapped, uint64_t address, ProbeDispatch dispatch);
#endif
