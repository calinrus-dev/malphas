"""Binary fixtures for the optional Android SPIR-V pass."""

import struct
import unittest

from scripts.android_spirv import lower_forward_pointers


def module(*declarations):
    # SPIR-V 1.5 compute shader. The name, member decoration and function body
    # must survive byte-for-byte, even when the named pointer moves.
    words = [0x07230203, 0x10500, 0x70000, 33, 0]
    for op, *args in (
        (17, 1), (17, 5347), (14, 5348, 1),  # PhysicalStorageBuffer64
        (15, 5, 6, 0x6E69616D, 0), (16, 6, 17, 1, 1, 1),
        (5, 32, ord("p")), (72, 10, 0, 35, 0),
        *declarations,
        (19, 1), (33, 2, 1), (54, 1, 6, 0, 2), (248, 7), (253,), (56,),
    ):
        words.append((len(args) + 1) << 16 | op)
        words.extend(args)
    return struct.pack(f"<{len(words)}I", *words)


FORWARD = (39, 32, 5349)
DEPENDENTS = ((30, 10, 32), (32, 11, 5349, 10))
# Both the integer width and the literal constant equal the forward ID.
DEFINITIONS = ((21, 3, 32, 0), (43, 3, 4, 32), (30, 12, 3), (32, 32, 5349, 12))


class AndroidSpirvTests(unittest.TestCase):
    def test_only_dependent_types_move(self):
        before = module(FORWARD, *DEPENDENTS, *DEFINITIONS)
        expected = module(*DEFINITIONS, *DEPENDENTS)
        self.assertEqual(lower_forward_pointers(before), expected)
        self.assertEqual(lower_forward_pointers(expected), expected)

    def test_recursive_type_requires_forward_declaration(self):
        recursive = module(FORWARD, (30, 10, 32), (32, 32, 5349, 10))
        with self.assertRaisesRegex(ValueError, "Recursive"):
            lower_forward_pointers(recursive)

    def test_invalid_inputs(self):
        for data in (
            module(FORWARD, *DEPENDENTS),  # No matching OpTypePointer
            module(FORWARD, *DEPENDENTS, (32, 32, 7, 10)),  # Wrong storage class
            module(FORWARD, *DEPENDENTS, (1, 10, 15), *DEFINITIONS),  # Early OpUndef
            module()[:20] + bytes(4),  # Zero instruction size
            module()[:24],  # Truncated OpCapability
            bytes(20),  # Wrong magic
        ):
            with self.subTest(data=data), self.assertRaises(ValueError):
                lower_forward_pointers(data)


if __name__ == "__main__":
    unittest.main()
