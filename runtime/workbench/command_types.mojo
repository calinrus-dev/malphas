"""Shared POD types and constants for the Bilingual Human + Agent Command Bus."""

from std.utils import StaticTuple
from ecs.archetype import INVALID_ENTITY

comptime CMD_SRC_HUMAN: UInt8 = 0
comptime CMD_SRC_AGENT: UInt8 = 1
comptime CMD_SRC_TEST: UInt8 = 2

comptime CMD_NONE: UInt16 = 0
comptime CMD_SPAWN: UInt16 = 1
comptime CMD_SPAWN_CHILD: UInt16 = 2
comptime CMD_DUPLICATE: UInt16 = 3
comptime CMD_DELETE: UInt16 = 4
comptime CMD_SET_TRANSFORM: UInt16 = 5
comptime CMD_SET_FIELD_F32: UInt16 = 6
comptime CMD_TOGGLE_VELOCITY: UInt16 = 7
comptime CMD_TOGGLE_DATA: UInt16 = 8
comptime CMD_CYCLE_MATERIAL: UInt16 = 9
comptime CMD_SET_SELECTION: UInt16 = 10
comptime CMD_SET_VISIBILITY: UInt16 = 11
comptime CMD_SET_CAMERA: UInt16 = 12
comptime CMD_FOCUS_SELECTED: UInt16 = 13
comptime CMD_SET_VIEW_MODE: UInt16 = 14
comptime CMD_SET_THEME: UInt16 = 15
comptime CMD_UNDO: UInt16 = 16
comptime CMD_REDO: UInt16 = 17
comptime CMD_CHECKPOINT_SAVE: UInt16 = 18
comptime CMD_CHECKPOINT_RESTORE: UInt16 = 19
comptime CMD_PLAY_TOGGLE: UInt16 = 20  # arg0: 1 = end up paused, at tick 0 if this starts Play
comptime CMD_PLAY_STOP: UInt16 = 21
comptime CMD_SAVE_SCENE: UInt16 = 22
comptime CMD_LOAD_SCENE: UInt16 = 23
comptime CMD_SET_SIRIUS_GI: UInt16 = 24
comptime CMD_AUDIO_IMPACT: UInt16 = 25
comptime CMD_AUDIO_BAKE_FDTD: UInt16 = 26
comptime CMD_SPAWN_PRIMITIVE: UInt16 = 27
comptime CMD_ATTACH_SCENE_COMP: UInt16 = 28  # arg0: a kind of `attachment_id`, or the id of a project component
comptime CMD_SET_ANIM: UInt16 = 29
comptime CMD_SET_SCENE_CHOICE: UInt16 = 40
comptime CMD_RESET_PROPERTIES: UInt16 = 41
comptime CMD_REPARENT: UInt16 = 42
comptime CMD_GROUP: UInt16 = 43
comptime CMD_UNGROUP: UInt16 = 44
comptime CMD_ALIGN: UInt16 = 45
comptime CMD_DISTRIBUTE: UInt16 = 46
comptime CMD_REPLACE_MESH: UInt16 = 47
comptime CMD_SET_COLOR: UInt16 = 48
comptime CMD_SET_LIGHT_FLAG: UInt16 = 49
comptime CMD_NEW_SCENE: UInt16 = 50
comptime CMD_SET_MATERIAL_PREVIEW: UInt16 = 51
comptime CMD_SET_INSPECTOR_SECTION: UInt16 = 52
comptime CMD_OPEN_PROJECT: UInt16 = 53
comptime CMD_SET_SCENE_ICONS: UInt16 = 54
comptime CMD_PLAY_STEP: UInt16 = 55  # arg0: ticks, 0 = one. tag: codes of the held keys. flags: held modifiers
comptime CMD_BIND_ROLE: UInt16 = 56
comptime CMD_SET_ROTATION: UInt16 = 57
comptime CMD_ANIM_CUE: UInt16 = 58
comptime CMD_IMPORT_GLB: UInt16 = 59  # The file at EditorWorldState.import_path
comptime CMD_REMOVE_COMPONENT: UInt16 = 60  # arg0: component id
comptime CMD_UNBIND_ROLE: UInt16 = 61  # arg0, arg1: the role, as in CMD_BIND_ROLE
comptime CMD_PLAY_RECORD: UInt16 = 62  # Starts Play. arg0: 1 = paused. The file is EditorWorldState.tape_file
comptime CMD_PLAY_REPLAY: UInt16 = 63  # The same. arg1: 1 = compare the state hashes

comptime MAX_STEP_TICKS: UInt32 = 600  # Per agent request: 10 s of game time.

comptime CMD_FLAG_CREATE_ONLY: UInt8 = 1  # CMD_SAVE_SCENE
comptime CMD_FLAG_HAS_SLOT: UInt8 = 1  # CMD_SET_ANIM: `arg0` has to be the slot of the object
comptime CMD_FLAG_REPLACE: UInt8 = 2  # CMD_SAVE_SCENE: the user confirmed replacing the file
comptime CMD_FLAG_HAS_X: UInt8 = 1 << 0
comptime CMD_FLAG_HAS_Y: UInt8 = 1 << 1
comptime CMD_FLAG_HAS_Z: UInt8 = 1 << 2
comptime CMD_FLAG_HAS_SCALE: UInt8 = 1 << 3
comptime CMD_FLAG_HAS_YAW: UInt8 = 1 << 4
comptime CMD_FLAG_HAS_LIGHT: UInt8 = 1 << 5
comptime CMD_FLAG_HAS_ACCENT: UInt8 = 1 << 6
comptime CMD_FLAG_NON_UNIFORM_SCALE: UInt8 = 1 << 7

comptime CMD_ERR_NONE: UInt32 = 0
comptime CMD_ERR_WRITES_LOCKED: UInt32 = 1
comptime CMD_ERR_PIE_ACTIVE: UInt32 = 2
comptime CMD_ERR_INVALID_ENTITY: UInt32 = 3
comptime CMD_ERR_NON_FINITE: UInt32 = 4
comptime CMD_ERR_FAILED: UInt32 = 5
comptime CMD_ERR_HISTORY: UInt32 = 6
comptime CMD_ERR_UNSAVED: UInt32 = 7
comptime CMD_ERR_FILE_EXISTS: UInt32 = 8
comptime CMD_ERR_SCENE_NAME: UInt32 = 9
comptime CMD_ERR_NOT_PLAYING: UInt32 = 10
comptime CMD_ERR_TAPE_ACTIVE: UInt32 = 11


@fieldwise_init
struct EditorCommand(TrivialRegisterPassable):
    """64-byte POD command shared identically by Human UI widgets, Shortcuts, AI/IPC Agents, and Tests."""

    var kind: UInt16
    var source: UInt8
    var flags: UInt8
    var arg0: UInt32
    var arg1: UInt32
    var tag_len: UInt32
    var entity_id: UInt64
    var merge_key: UInt64
    var f0: Float32
    var f1: Float32
    var f2: Float32
    var f3: Float32
    var f4: Float32
    var f5: Float32
    var tag: StaticTuple[UInt8, 8]

    @staticmethod
    @always_inline
    def make(kind: UInt16, source: UInt8 = CMD_SRC_HUMAN) -> Self:
        return Self(
            kind, source, 0, 0, 0, 0, INVALID_ENTITY, 0,
            0.0, 0.0, 0.0, 0.0, 0.0, 0.0, StaticTuple[UInt8, 8](fill=0),
        )

    def set_camera_zoom(mut self, zoom: Float32):
        """Keep f0..f5 for orbit and target. Store zoom losslessly in the spare arg0 word."""
        var value = zoom
        self.arg0 = Pointer(to=value).unsafe_bitcast[UInt32]()[]
        self.flags |= CMD_FLAG_HAS_YAW

    def camera_zoom(self) -> Float32:
        var bits = self.arg0
        return Pointer(to=bits).unsafe_bitcast[Float32]()[]


@fieldwise_init
struct CommandResult(TrivialRegisterPassable):
    var ok: Bool
    var entity_id: UInt64
    var val_u32: UInt32
    var err_code: UInt32
    var reason: StaticString  # Why it failed, in the words of the status line, or empty. JSON takes it without escapes

    @staticmethod
    @always_inline
    def success(eid: UInt64 = INVALID_ENTITY, val: UInt32 = 0) -> Self:
        return Self(True, eid, val, CMD_ERR_NONE, "")

    @staticmethod
    @always_inline
    def fail(err: UInt32 = CMD_ERR_FAILED, reason: StaticString = "") -> Self:
        return Self(False, INVALID_ENTITY, 0, err, reason)


@always_inline
def cmd_is_scene_mutation(kind: UInt16) -> Bool:
    return (
        kind == CMD_SPAWN or kind == CMD_SPAWN_CHILD or kind == CMD_DUPLICATE
        or kind == CMD_SPAWN_PRIMITIVE or kind == CMD_ATTACH_SCENE_COMP or kind == CMD_SET_COLOR
        or kind == CMD_SET_SCENE_CHOICE or kind == CMD_RESET_PROPERTIES or kind == CMD_REPARENT
        or kind == CMD_GROUP or kind == CMD_UNGROUP or kind == CMD_SET_LIGHT_FLAG
        or kind == CMD_ALIGN or kind == CMD_DISTRIBUTE or kind == CMD_REPLACE_MESH or kind == CMD_BIND_ROLE
        or kind == CMD_IMPORT_GLB or kind == CMD_REMOVE_COMPONENT or kind == CMD_UNBIND_ROLE
        or kind == CMD_DELETE or kind == CMD_SET_TRANSFORM or kind == CMD_SET_ROTATION or kind == CMD_SET_FIELD_F32
        or kind == CMD_TOGGLE_VELOCITY or kind == CMD_TOGGLE_DATA or kind == CMD_CYCLE_MATERIAL
        or kind == CMD_SET_VISIBILITY or kind == CMD_LOAD_SCENE or kind == CMD_SAVE_SCENE
        or kind == CMD_NEW_SCENE or kind == CMD_OPEN_PROJECT
        or kind == CMD_UNDO or kind == CMD_REDO or kind == CMD_CHECKPOINT_RESTORE
    )
