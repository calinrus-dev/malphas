"""Host ABI integer constants mirrored from `pal/malphas_abi.h`."""

comptime MALPHAS_ABI_VERSION: UInt32 = 6
comptime MESH_POOL_BUILTIN: UInt32 = 1  # GpuTelemetry.reserved0, independent of telemetry_valid
comptime PLATFORM_WIN64: UInt32 = 1
comptime PLATFORM_LINUX: UInt32 = 2
comptime PLATFORM_MACOS: UInt32 = 3
comptime PLATFORM_ANDROID: UInt32 = 4

comptime EVENT_NONE: UInt32 = 0
comptime EVENT_POINTER_MOV: UInt32 = 1
comptime EVENT_POINTER_BTN: UInt32 = 2
comptime EVENT_KEY: UInt32 = 3
comptime EVENT_RESIZE: UInt32 = 4
comptime EVENT_TEXT_CHAR: UInt32 = 5
comptime EVENT_POINTER_SCROLL: UInt32 = 6
comptime EVENT_KEY_UP: UInt32 = 7
comptime EVENT_FOCUS_LOST: UInt32 = 8
comptime EVENT_GAMEPAD_BTN: UInt32 = 9
comptime EVENT_GAMEPAD_AXIS: UInt32 = 10
comptime EVENT_GAMEPAD_CONN: UInt32 = 11
comptime EVENT_POINTER_DELTA: UInt32 = 12

comptime KEY_NONE: UInt32 = 0
comptime KEY_ESC: UInt32 = 1
comptime KEY_ENTER: UInt32 = 2
comptime KEY_BACKSPACE: UInt32 = 3
comptime KEY_DELETE: UInt32 = 4
comptime KEY_TAB: UInt32 = 5
comptime KEY_SPACE: UInt32 = 6
comptime KEY_LEFT: UInt32 = 7
comptime KEY_RIGHT: UInt32 = 8
comptime KEY_UP: UInt32 = 9
comptime KEY_DOWN: UInt32 = 10
comptime KEY_HOME: UInt32 = 11
comptime KEY_END: UInt32 = 12
comptime KEY_F1: UInt32 = 13
comptime KEY_F11: UInt32 = 14
comptime KEY_F12: UInt32 = 15
comptime KEY_F5: UInt32 = 16

comptime MOD_SHIFT: UInt32 = 1
comptime MOD_CTRL: UInt32 = 2
comptime MOD_ALT: UInt32 = 4

comptime MOUSE_LEFT: UInt32 = 1
comptime MOUSE_MIDDLE: UInt32 = 2
comptime MOUSE_RIGHT: UInt32 = 3
comptime MOUSE_RELEASE_BIT: UInt32 = 0x100

comptime CURSOR_DEFAULT: UInt32 = 0
comptime CURSOR_POINTER: UInt32 = 1
comptime CURSOR_TEXT: UInt32 = 2
comptime CURSOR_RESIZE_EW: UInt32 = 3
comptime CURSOR_RESIZE_NS: UInt32 = 4
comptime CURSOR_GRAB: UInt32 = 5
comptime CURSOR_GRABBING: UInt32 = 6
comptime CURSOR_CROSSHAIR: UInt32 = 7

comptime AI_STATE_IDLE: UInt32 = 0
comptime AI_STATE_THINKING: UInt32 = 1
comptime AI_STATE_STREAMING: UInt32 = 2
comptime AI_STATE_TOOL_WAIT: UInt32 = 3
comptime AI_STATE_ERROR: UInt32 = 4

comptime AI_SUBMIT_QUEUE: UInt32 = 0
comptime AI_SUBMIT_STEER: UInt32 = 1
comptime AI_SUBMIT_CANCEL: UInt32 = 2
comptime AI_SUBMIT_CLEAR: UInt32 = 3
comptime AI_SUBMIT_HOST_OP: UInt32 = 4

comptime FRAME_FLAG_PROJECT: UInt32 = 16
comptime FRAME_FLAG_CLOSE_REQUEST: UInt32 = 64
comptime FRAME_FLAG_CLOSE_APPROVED: UInt32 = 128
comptime FRAME_FLAG_CAMERA_WRITTEN: UInt32 = 1
comptime FRAME_FLAG_SHOW_GUIDES_OVERLAY: UInt32 = 2
comptime FRAME_FLAG_SIM_RUNNING: UInt32 = 4
comptime FRAME_FLAG_SCENE_WRITTEN: UInt32 = 8
comptime FRAME_FLAG_POINTER_CAPTURE: UInt32 = 512
comptime FRAME_FLAG_TOGGLE_FULLSCREEN: UInt32 = 1024

comptime VK_CAP_UMA_COHERENT: UInt32 = 1
comptime VK_CAP_REBAR: UInt32 = 2
comptime VK_CAP_ASYNC_TRANSFER: UInt32 = 4

comptime SWARM_MODE_ORBIT: UInt32 = 0
comptime SWARM_MODE_FIELD: UInt32 = 1
comptime SWARM_MODE_EXTERNAL_VOXEL: UInt32 = 2

comptime VOXEL_FLAG_HIDDEN: UInt32 = 1
comptime VOXEL_FLAG_EMISSIVE: UInt32 = 2
comptime VOXEL_META_FLAG_ARGB: UInt32 = 64
comptime VOXEL_META_FLAG_EMISSIVE: UInt32 = 128
comptime RESOURCE_HOST_SWARM_HASH: UInt64 = 0x4D4C50485357524D  # "MLPHSWRM"

comptime STREAM_BACKEND_NONE: UInt32 = 0
comptime STREAM_BACKEND_IO_URING: UInt32 = 1
comptime STREAM_BACKEND_POSIX: UInt32 = 2
comptime STREAM_BACKEND_WIN32: UInt32 = 3
