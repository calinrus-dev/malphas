"""Freestanding camera rig, trigger volumes and jump timing for third-person games."""

from .camera_rig import SpringArmCamera, SpringArmConfig
from .triggers import (
    MAX_TRIGGERS, CheckpointTracker, CollectibleSet, JumpAssist, RespawnPose, TriggerContacts, TriggerSystem,
)
