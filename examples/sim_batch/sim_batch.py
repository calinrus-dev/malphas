#!/usr/bin/env python3
"""Steps the worlds of `sim_batch.mojo` through arrays that Python, NumPy and DLPack consumers share with it."""

from __future__ import annotations

import ctypes as C
import sys
import weakref

try:
    import numpy as np
except ImportError:
    np = None

F32, U8, U32, U64, I32, I64, PTR = C.c_float, C.c_uint8, C.c_uint32, C.c_uint64, C.c_int32, C.c_int64, C.c_void_p


class SimArrays(C.Structure):
    _fields_ = [("obs", U64), ("act", U64), ("reset_mask", U64),
                ("num_envs", U32), ("obs_dim", U32), ("act_dim", U32), ("reserved", U32)]


class DLManagedTensorVersioned(C.Structure):
    """dlpack.h 1.x, with DLDevice, DLDataType and DLTensor inlined."""
    _fields_ = [("major", U32), ("minor", U32), ("manager_ctx", PTR), ("deleter", PTR), ("flags", U64), ("data", PTR),
                ("device_type", I32), ("device_id", I32), ("ndim", I32), ("code", U8), ("bits", U8), ("lanes", C.c_uint16),
                ("shape", C.POINTER(I64)), ("strides", C.POINTER(I64)), ("byte_offset", U64)]


NAME = b"dltensor_versioned"
exported: dict[int, tuple] = {}  # Keeps a tensor and its batch alive until the consumer calls the deleter
capsule_new = C.PYFUNCTYPE(C.py_object, PTR, C.c_char_p, PTR)(("PyCapsule_New", C.pythonapi))
capsule_is_valid = C.PYFUNCTYPE(C.c_int, PTR, C.c_char_p)(("PyCapsule_IsValid", C.pythonapi))
capsule_pointer = C.PYFUNCTYPE(PTR, PTR, C.c_char_p)(("PyCapsule_GetPointer", C.pythonapi))
deleter = C.CFUNCTYPE(None, PTR)(exported.__delitem__)


@C.PYFUNCTYPE(None, PTR)
def drop_unused(capsule: int) -> None:
    if capsule_is_valid(capsule, NAME):  # A consumer renames the capsule it takes
        del exported[capsule_pointer(capsule, NAME)]


for callback in (deleter, drop_unused):  # An array in a global outlives this module at exit and still calls them
    C.pythonapi.Py_IncRef(C.py_object(callback))


class SharedArray:
    """C-contiguous array inside a batch. It copies nothing and keeps the batch alive."""

    def __init__(self, batch: SimBatch, address: int, shape: tuple[int, ...], ctype: type) -> None:
        self.batch, self.address, self.shape, self.ctype = batch, address, shape, ctype
        kind = "<f4" if ctype is F32 else "|u1"
        self.__array_interface__ = {"version": 3, "data": (address, False), "shape": shape, "typestr": kind}

    def view(self):
        """A NumPy array, or without NumPy a flat ctypes one, which does not keep the batch alive."""
        flat = self.ctype * (self.shape[0] * (*self.shape[1:], 1)[0])
        return np.asarray(self) if np else flat.from_address(self.address)

    def __dlpack_device__(self) -> tuple[int, int]:
        return 1, 0  # kDLCPU

    def __dlpack__(self, *, stream=None, max_version=None, dl_device=None, copy=None):
        if copy or not max_version or max_version[0] < 1 or dl_device not in (None, (1, 0)):
            raise BufferError("only shared CPU memory, for consumers of DLPack 1.0 or later")
        rank, code, bits = len(self.shape), *((2, 32) if self.ctype is F32 else (1, 8))
        tensor = DLManagedTensorVersioned(1, 0, None, C.cast(deleter, PTR), 0, self.address, 1, 0, rank, code, bits, 1,
                                          (I64 * rank)(*self.shape), (I64 * rank)(*self.shape[1:], 1), 0)
        exported[C.addressof(tensor)] = tensor, self.batch
        return capsule_new(C.addressof(tensor), NAME, C.cast(drop_unused, PTR))


class SimBatch:
    def __init__(self, library: str, num_envs: int) -> None:
        self.lib = C.CDLL(library)
        for name, result, *arguments in (("create", PTR, U32), ("destroy", None, PTR), ("reset", U32, PTR),
                                         ("arrays", None, PTR, PTR), ("step", I32, PTR, F32, U32)):
            function = getattr(self.lib, f"sim_batch_{name}")
            function.restype, function.argtypes = result, arguments
        self.handle = self.lib.sim_batch_create(num_envs) if 0 < num_envs < 1 << 32 else None  # ctypes would wrap it
        if not self.handle:
            raise MemoryError(f"no batch of {num_envs} environments")
        # Arrays hold the batch, so it goes with the last of them, and never at exit under a live one
        weakref.finalize(self, self.lib.sim_batch_destroy, self.handle).atexit = False

    def arrays(self) -> dict[str, SharedArray]:
        at = SimArrays()
        self.lib.sim_batch_arrays(self.handle, C.byref(at))
        return {"obs": SharedArray(self, at.obs, (at.num_envs, at.obs_dim), F32),
                "act": SharedArray(self, at.act, (at.num_envs, at.act_dim), F32),
                "reset_mask": SharedArray(self, at.reset_mask, (at.num_envs,), U8)}

    def step(self, dt: float = 1 / 60, substeps: int = 2) -> None:
        if not 0 < substeps < 1 << 32 or self.lib.sim_batch_step(self.handle, dt, substeps):
            raise ValueError("dt has to be finite and above 0, substeps 1 or more")

    def reset(self) -> int:
        return self.lib.sim_batch_reset(self.handle)


def check_address(name: str, shared: SharedArray) -> None:
    """Every view has to start where the library keeps the array."""
    seen = {} if np else {"ctypes.addressof": C.addressof(shared.view())}
    for how in ("asarray", "from_dlpack") if np else ():
        array = getattr(np, how)(shared, copy=False)
        assert array.flags.c_contiguous and array.flags.writeable and array.shape == shared.shape
        seen[f"{how}.ctypes.data"] = array.ctypes.data
    assert set(seen.values()) == {shared.address} and shared.address % 64 == 0, (name, seen)
    print(f"{name}_data_ptr {shared.address:#x} ==", ", ".join(f"{how} {address:#x}" for how, address in seen.items()))


def main() -> None:
    sim, num_envs = SimBatch(sys.argv[1], 1024), 1024
    shared = sim.arrays()
    for name in shared:
        check_address(name, shared[name])
    obs, act, mask = (memoryview(a.view()).cast("B").cast("f" if a.ctype is F32 else "B") for a in shared.values())
    still, pushed = 14, 28 + 14  # X of the box in the first two environments
    act[6] = 8.0  # Pushes the ball of the second one
    for _ in range(240):
        sim.step()
    assert obs[still] == 2.0 and obs[pushed] > 2.5, "actions or observations were copied"
    assert set(mask) == {1} and sim.reset() == num_envs and obs[pushed] == 2.0
    mask[3] = 1
    assert sim.reset() == 1 and mask[3] == 0, "the reset mask was copied"
    assert [a.address for a in sim.arrays().values()] == [a.address for a in shared.values()], "the arrays moved"
    if np:
        shared["obs"].__dlpack__(max_version=(1, 0))  # Dropped unused
        alive, last = weakref.ref(sim), np.from_dlpack(shared["obs"])
        del sim, shared, obs, act, mask
        assert alive() and last[1, still] == 2.0
        del last
        assert not alive() and not exported, "a view leaked the batch"
    print(f"PASS SIM BATCH PYTHON | {num_envs} environments, {'numpy ' + np.__version__ if np else 'ctypes'}, no copies")


if __name__ == "__main__":
    main()
