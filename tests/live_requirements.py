"""What a live test does when a build product or a Vulkan driver is missing."""

import os
import unittest
from typing import NoReturn


def is_strict() -> bool:
    """In CI and under MALPHAS_STRICT=1 a missing requirement is a failure, because a skip would hide it."""
    return os.environ.get("CI") == "true" or os.environ.get("MALPHAS_STRICT") == "1"


def unavailable(reason: str) -> NoReturn:
    if is_strict():
        raise AssertionError(f"{reason}. Strict runs (CI=true or MALPHAS_STRICT=1) do not skip: build or install it first")
    raise unittest.SkipTest(reason)
