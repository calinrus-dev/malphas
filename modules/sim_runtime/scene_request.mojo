"""The scene or the end of the game that a project system asks for, as an ECS resource. The host acts after the tick."""

from std.sys import size_of
from ecs import World
from ecs.world import ecs_register_resource
from scene.gpu_slots import scene_resource
from sim_runtime.project_manifest import _valid_ident, scene_name

comptime RESOURCE_SCENE_REQUEST_HASH: UInt64 = 0x4D4C504853434E45  # "MLPHSCNE"


enum SaveResult(TrivialRegisterPassable, Equatable):
    """What became of the last `sim_save_game` in a world."""
    case none  # No answer yet
    case done
    case failed


@fieldwise_init
struct SceneRequest(TrivialRegisterPassable):
    """Two scene names of at most 31 bytes that end in 0. An empty one is none."""

    var name: SIMD[DType.uint8, 32]
    var refused: SIMD[DType.uint8, 32]  # The last one that the host could not load in this world
    var save: SIMD[DType.uint8, 32]  # Slot of a saved game to write
    var refused_slot: SIMD[DType.uint8, 32]
    var quit: Bool
    var load: Bool  # `name` is the slot of a saved game
    var result: UInt8  # Of the last save: 0 none, 1 failed, 2 done


def sim_change_scene(mut world: World, name: StringSpan) -> Bool:
    """Asks for a scene in the `scenes` of `malphas.project`, also for the one that runs. The last call of a tick counts.

    The tick goes on, and then the host replaces the world. Only resources with the `SessionState` trait go over. Returns
    False for a name with other characters than in the manifest, and for one that this world has already failed to load.
    """
    return _ask_to_load(world, name, False)


def sim_load_game(mut world: World, slot: StringSpan) -> Bool:
    """Asks for the game that `sim_save_game` wrote to `slot`, as `sim_change_scene` does for a scene. The last call of
    either counts. The values of the file replace the `SessionState` resources of the same name."""
    return _ask_to_load(world, slot, True)


def _valid_slot(slot: Span[UInt8, _]) -> Bool:
    """Whether the name is valid and Windows does not keep it for a device, with any extension."""
    if not _valid_ident(slot): return False
    var low = SIMD[DType.uint8, 4](0)
    for i in range(min(len(slot), 4)): low[i] = slot[i] | 32
    var word = low.cast[DType.uint32](); var stem = word[0] | word[1] << 8 | word[2] << 16
    if len(slot) == 3: return stem != 0x6E6F63 and stem != 0x6E7270 and stem != 0x787561 and stem != 0x6C756E  # con, prn, aux, nul
    return len(slot) != 4 or not (49 <= slot[3] <= 57) or (stem != 0x6D6F63 and stem != 0x74706C)  # com1 to com9, lpt1 to lpt9


def _ask_to_load(mut world: World, name: StringSpan, load: Bool) -> Bool:
    if not (_valid_slot(name.as_bytes()) if load else _valid_ident(name.as_bytes())) or not _reserve(world): return False
    var wanted = scene_name(name.as_bytes()); ref request = _request(world).value()[]
    if (request.refused_slot if load else request.refused).eq(wanted).reduce_and():
        return False
    request.name = wanted
    request.load = load
    return True


def sim_save_game(mut world: World, slot: StringSpan) -> Bool:
    """Asks the host to write the running game to `slot`, with the rules for the name of a scene and no Windows device name
    such as `con`. The game is as after this tick. True only means that the host will try: `sim_save_result` tells from the
    next tick on whether it could. If it could not, a quit or a load of the same tick is cancelled."""
    if not _valid_slot(slot.as_bytes()) or not _reserve(world): return False
    ref request = _request(world).value()[]
    request.save = scene_name(slot.as_bytes()); request.result = 0
    return True


def sim_save_result(world: World) -> SaveResult:
    """Whether the last `sim_save_game` in this world wrote its file. `none` before that, also in a game just loaded."""
    var request = _request(world)
    if not request or request.value()[].result == 0: return SaveResult.none
    return SaveResult.done if request.value()[].result == 2 else SaveResult.failed


def _reserve(mut world: World) -> Bool:
    return Bool(_request(world)) or ecs_register_resource(world.raw_mut(), RESOURCE_SCENE_REQUEST_HASH, size_of[SceneRequest]()) >= 0


def sim_request_quit(mut world: World):
    """Asks the host to end the game: the Player closes its window, and Workbench stops Play.

    The tick goes on, and no other one runs. It wins over every `sim_change_scene` of the same tick.
    """
    if not _reserve(world):
        return  # The host logs it, see `sim_state_refused`.
    _request(world).value()[].quit = True


def _request(ref world: World) -> Optional[Pointer[SceneRequest, origin_of(world)]]:
    return scene_resource[SceneRequest](world, RESOURCE_SCENE_REQUEST_HASH)


def sim_scene_requested(world: World) -> Bool:
    var request = _request(world)
    return Bool(request) and request.value()[].name[0] != 0


def sim_save_requested(world: World) -> SIMD[DType.uint8, 32]:
    """The slot to write, empty without a request."""
    var request = _request(world)
    return request.value()[].save if request else SIMD[DType.uint8, 32](0)


def sim_answer_save(mut world: World, done: Bool):
    """The host calls it once it has written the file, or has failed to. A slot with a new file can load again. A
    failure cancels the quit and the load of that tick, which would lose the game."""
    ref request = _request(world).value()[]
    if done and request.refused_slot.eq(request.save).reduce_and(): request.refused_slot = SIMD[DType.uint8, 32](0)
    request.save = SIMD[DType.uint8, 32](0); request.result = 2 if done else 1
    if not done: request.quit = False; request.name = SIMD[DType.uint8, 32](0)


def sim_quit_requested(world: World) -> Bool:
    var request = _request(world)
    return Bool(request) and request.value()[].quit


def sim_take_quit_request(mut world: World) -> Bool:
    """Whether the last tick asked to quit. The host calls it before it looks for a scene, which a quit cancels."""
    if not sim_quit_requested(world):
        return False
    ref request = _request(world).value()[]
    request.quit = False
    request.name = SIMD[DType.uint8, 32](0)
    return True


def sim_take_scene_request(mut world: World) -> Tuple[SIMD[DType.uint8, 32], Bool]:
    """The name to load, and whether it is a saved game. It counts as refused from now on, and a scene that loads brings a
    world without requests."""
    ref request = _request(world).value()[]
    var name = request.name
    if request.load: request.refused_slot = name
    else: request.refused = name
    request.name = SIMD[DType.uint8, 32](0)
    return (name, request.load)
