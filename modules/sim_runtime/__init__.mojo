"""Shared freestanding project & simulation runtime used identically by Workbench Play and Player."""

from scene.scene_animation import RagdollBone, cue_tag
from scene.scene_components import PRIM_CUBE, PRIM_SPHERE, CollisionLayers
from .clip_resource import (
    CLIP_CAPACITY,
    ClipPlay,
    ClipQueue,
    sim_bind_clip_resource,
    sim_clips,
    sim_clips_overflowed,
    sim_drain_clips,
    sim_play_clip,
    sim_play_music,
    sim_set_bus_gain,
    sim_set_bus_mute,
    sim_stop_clip,
)
from .contact_resource import BODY_CONTACT_CAPACITY, BodyContact, BodyContacts, sim_contacts
from .crossed_cue_resource import CROSSED_CUE_CAPACITY, CrossedCue, CrossedCues, sim_crossed_cues, sim_crossed_cues_overflowed
from .cue_resource import CUE_CAPACITY, CueQueue, SoundCue, sim_bind_cue_resource, sim_cues
from .frame_step import FIXED_DT, WORLD_FULL, SimClock, SimHost, sim_step_frame, sim_sync_skins, sim_tick, sim_world_full
from .gameplay import (
    GAMEPLAY_ACTION_JUMP,
    GAMEPLAY_ACTION_SPRINT,
    HUD_ACTION_ACCEPT,
    HUD_ACTION_NEXT,
    HUD_ACTION_PRESS,
    HUD_ACTION_PREVIOUS,
    HUD_AXIS_STICK,
    LocomotionState,
    ThirdPersonConfig,
    ThirdPersonController,
    ThirdPersonInput,
    make_third_person_input_map,
    third_person_input_from_map,
)
from .hud_resource import (
    HUD_OVERLAY_ANCHORS, HUD_OVERLAY_QUADS, HudBuffer, HudFrame, HudOverlay, HudWorldAnchor, sim_bind_hud_resource, sim_hud,
)
from .input_resource import sim_bind_input, sim_take_input
from .joint_resource import sim_joint_travel, sim_joints_destroy, sim_joints_refused, sim_set_joint, sim_sync_joints
from .level_colliders import (
    LevelColliderBank,
    RESOURCE_LEVEL_COLLIDERS_HASH,
    sim_level_colliders_destroy,
    sim_register_level_hull,
    sim_register_level_mesh,
    sim_set_level_collider,
)
from .live_files import LiveFiles, sim_swap_snapshot
from .mesh_assets import MeshSwap, glb_object_keys, mesh_asset_path_valid, sim_load_mesh_assets
from .motion_resource import (
    MOTION_CAPACITY,
    BodyMotion,
    MotionKind,
    MotionQueue,
    sim_apply_impulse,
    sim_bind_motion_resource,
    sim_motions,
    sim_motions_overflowed,
    sim_set_velocity,
)
from .physics_resource import sim_bind_physics_resource, sim_body_of, sim_physics
from .project_api import find_role, get_position, rotate_y, set_position, set_scale, set_yaw, translate
from .project_layout import project_layout_hash
from .project_manifest import (
    ProjectIo,
    ProjectManifest,
    parse_project_manifest,
    project_scene_path,
    read_project_manifest,
    scene_name,
)
from .project_runtime import (
    SystemsTick,
    sim_bind_host_swarm_resource,
    sim_build_physics,
    sim_drop_closed_systems,
    sim_has_body,
    sim_load_mscene,
    sim_mark_synced_positions,
    sim_misread_note,
    sim_restart_authored,
    sim_state_refused,
    sim_step_physics_with_audio,
    sim_tick_project_systems,
    sim_world_destroy,
)
from .ragdoll import sim_hand_pose, sim_ragdoll_owner, sim_ragdoll_pose
from .savegame import sim_write_save
from .scene_change import AuthoredScene, sim_enter_scene
from .scene_ids import LogText, component_note, match_scene_components, scene_note, sim_next_kept, sim_unbind_project_components
from .scene_request import (
    SaveResult, sim_change_scene, sim_load_game, sim_request_quit, sim_save_game, sim_save_requested, sim_save_result,
    sim_scene_requested, sim_take_quit_request,
)
from .session_tape import SessionTape, TapeMode
from .settings import sim_bind_settings, sim_load_settings, sim_settings_note, sim_store_settings
from .spawn import joint_holder, joint_holder_frame, sim_spawn, sim_view_projection, spawn_copy
from .swarm_resource import SwarmLink, sim_configure_voxels, sim_emit_particles, sim_release_voxels, sim_write_voxels
from .voxel_colliders import sim_set_voxel_collider
