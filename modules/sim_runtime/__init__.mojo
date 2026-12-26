"""Shared freestanding project & simulation runtime used identically by Workbench Play and Player."""

from .cue_resource import CUE_CAPACITY, CueQueue, SoundCue, sim_bind_cue_resource, sim_cues
from .gameplay import (
    GAMEPLAY_ACTION_JUMP,
    GAMEPLAY_ACTION_SPRINT,
    GAMEPLAY_TRIGGER_TAG_SHIFT,
    GameplayStepReport,
    GameplayTriggerKind,
    LocomotionState,
    SanctumDemoArena,
    ThirdPersonCameraRig,
    ThirdPersonConfig,
    ThirdPersonController,
    ThirdPersonInput,
    controller_emit_audio,
    encode_trigger_entity_tag,
    gameplay_trigger_from_u32,
    gameplay_trigger_to_u32,
    locomotion_state_to_u32,
    make_third_person_input_map,
    sanctum_demo_destroy,
    sanctum_demo_init,
    sanctum_demo_state_hash,
    sanctum_demo_step,
    third_person_input_from_map,
)
from .hud_resource import HUD_OVERLAY_QUADS, HudBuffer, HudOverlay, sim_bind_hud_resource, sim_hud
from .physics_resource import sim_bind_physics_resource, sim_body_of, sim_physics
from .project_layout import project_layout_hash
from .project_manifest import (
    ProjectIo,
    ProjectManifest,
    parse_project_manifest,
    project_first_scene_path,
    read_project_manifest,
)
from .project_runtime import (
    SystemsTick,
    make_gameplay_input_map,
    sim_bind_host_swarm_resource,
    sim_build_physics,
    sim_load_mscene,
    sim_mark_synced_positions,
    sim_restart_authored,
    sim_step_physics_with_audio,
    sim_tick_project_systems,
)
from .scene_ids import match_scene_components
