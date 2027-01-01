"""One joint table for all the skins and animated nodes of a pack, because a clip names a joint only by its index."""

from __future__ import annotations

import functools
import itertools
import math
import struct
from collections import Counter, defaultdict
from typing import NamedTuple

from .constants import ASSET_VERSION, MAX_ANIMATED_MESHES, MAX_MESH_ASSETS, MAX_SKIN_JOINTS, MSKIN_MAGIC
from .gltf_math import _mat4_from_node, _mat4_ident, _mat4_inverse, _mat4_mul, _mat4_points, _mat4_to_row3x4

Point = tuple[float, ...]


class Part(NamedTuple):
    """A primitive of a placed mesh. Parts with an equal `mesh` share the baked one."""
    mesh: tuple
    skin: int  # -1 without one
    node: int
    morphed: bool


class Skin(NamedTuple):
    order: list[int]  # Joint nodes, parents first
    slots: list[int]  # Place in `order` of each joint that the glTF skin lists
    above: list[float]  # Transform above its root joints


class RigidPose(NamedTuple):
    """A mesh that follows one joint. Its vertices are baked where the node rests under `above`."""
    joint: int
    inverse: list[float]
    rest: list[float]
    above: list[float]


def _influence(joints: tuple[float, ...], weights: tuple[float, ...], slots: list[int]) -> tuple[list[int], list[float]]:
    """The four joints of a vertex as `slots` maps them, with weights that add up to 1."""
    j4 = [slots[max(0, min(len(slots) - 1, int(joints[c])))] if c < len(joints) else 0 for c in range(4)]
    w4 = [max(0.0, min(1.0, float(weights[c]))) if c < len(weights) else 0.0 for c in range(4)]
    wsum = sum(w4)
    return j4, [x / wsum for x in w4] if wsum > 1e-6 else [1.0, 0.0, 0.0, 0.0]


class PackRig:
    """The first skin has the first entries, in its own order. Each later entry comes after its parent."""

    def __init__(self, nodes: list[dict], parents: dict[int, int], animated: set[int], skins: dict[int, Skin], parts: list[Part]):
        self.nodes, self.parents = nodes, parents
        self.first: set[int] = set()
        self.moving = animated.union(*(skin.order for skin in skins.values()))
        self.index: dict[int, int] = {}  # Table index of each joint node
        self.table: list[tuple[int, int]] = []  # Node and index of the parent, or -1
        self.placements: dict[int, list[float]] = {}  # Of each skin that is in the table
        self.rigid: dict[int, RigidPose] = {}
        self.warnings: list[str] = []
        resting: defaultdict[str, list[str]] = defaultdict(list)
        too_many = f"the scene exceeds {MAX_ANIMATED_MESHES} animated meshes"

        taken = {part.mesh for part in parts if part.morphed}
        for s_idx, skin in skins.items():
            meshes = taken | {part.mesh for part in parts if part.skin == s_idx}
            if not self.table:
                self.first = set(skin.order)
            reason = too_many if len(meshes) > MAX_ANIMATED_MESHES else self._add(skin.order)
            if reason:
                resting[reason].append(f"skin {s_idx}")
                continue
            taken = meshes
            chain = self._chain(skin.order[0])
            self.placements[s_idx] = self._above(chain) if len(chain) > 1 else skin.above
            if len(self.placements) == 1 and not animated.isdisjoint(self._path(skin.order[0])[1:]):
                self.warnings.append(f"skin {s_idx} does not follow the animated nodes above its joints")
        if not self.table:
            self.first = set()

        users = Counter(part.mesh for part in parts)
        rows, slots = len(users), len(taken)
        rigid: defaultdict[int, list[Part]] = defaultdict(list)
        for part in parts:
            if animated and part.skin < 0 <= part.node:
                rigid[part.node].append(part)
        for node, own in rigid.items():
            chain = self._chain(node)
            depth = max((i for i, above in enumerate(chain) if above in animated), default=-1)
            if depth < 0:
                continue
            # A mesh that other nodes show too needs a copy for this one.
            copies = sum(users[part.mesh] > 1 for part in own)
            added = sum(users[part.mesh] > 1 or not part.morphed for part in own)
            inverse, rest = _mat4_inverse(self._rest(chain[:depth + 1])), self._rest(chain)
            if slots + added > MAX_ANIMATED_MESHES:
                reason = too_many
            elif rows + copies > MAX_MESH_ASSETS:
                reason = f"the scene exceeds {MAX_MESH_ASSETS} meshes"
            elif inverse is None or _mat4_inverse(rest) is None:
                reason = "its scale at rest is 0"
            else:
                reason = self._add([chain[depth]])
            if reason:
                resting[reason].append(f"node {node} ({nodes[node].get('name', 'unnamed')})")
                continue
            slots += added
            rows += copies
            users.subtract(part.mesh for part in own)
            self.rigid[node] = RigidPose(self.index[chain[depth]], inverse, rest, self._above(chain))
        self.warnings += [f"{', '.join(names)} keep the rest pose: {reason}" for reason, names in resting.items()]

    def _path(self, node: int) -> list[int]:
        path = [node]
        while path[-1] in self.parents:
            path.append(self.parents[path[-1]])
        return path

    def _chain(self, node: int) -> list[int]:
        """From the highest node that can move `node` down to it. It stops at a root of the first skin, which has no room
        before its own joints."""
        path = self._path(node)
        tops = self.moving if self.first.isdisjoint(path) else self.first
        return path[max((i for i, above in enumerate(path) if above in tops), default=0)::-1]

    def _rest(self, chain: list[int]) -> list[float]:
        return functools.reduce(_mat4_mul, (_mat4_from_node(self.nodes[node]) for node in chain), _mat4_ident())

    def _above(self, chain: list[int]) -> list[float]:
        world = _mat4_ident()
        for node in self._path(chain[0])[1:]:
            world = _mat4_mul(_mat4_from_node(self.nodes[node]), world)
        return world

    def _add(self, joints: list[int]) -> str:
        """Puts joints and what moves them in the table. If they do not fit, adds nothing and returns the reason."""
        chains = [self._chain(joint) for joint in joints]
        new = [node for node in dict.fromkeys(node for chain in chains for node in chain) if node not in self.index]
        if any("matrix" in self.nodes[node] for node in new):
            return "a node that moves it stores a matrix"
        # The roots of the first skin have no parent in the table, so a joint added above them would not move them.
        moved = {node for chain in chains for node in chain}
        if not {node for chain in chains for node in self._path(chain[0])[1:]}.isdisjoint(moved):
            return "it has a joint above those of the first skin"
        above = [self._above(chain) for chain in {chain[0]: chain for chain in chains}.values()]
        if any(abs(a - b) > 1e-6 for m in above for a, b in zip(m, above[0])):
            return "its joints move under different transforms"
        if len(self.table) + len(new) > MAX_SKIN_JOINTS:
            return f"the scene exceeds {MAX_SKIN_JOINTS} joints"
        for node in new:
            self.index[node] = len(self.table)
            self.table.append((node, self.index.get(self.parents.get(node), -1)))
        return ""

    def swept_box(self, pose: RigidPose, positions: list[Point], ranges: dict[tuple[int, str], tuple[Point, Point]]) -> list[Point]:
        """Corners of a box around a rigid mesh in every frame of a clip, from the least and greatest key of each channel.
        A joint that turns sweeps a sphere, as the arc between two keys can leave the box around both. `ball` carries its
        radius up the chain, because a box around it at each joint would grow by the root of 3."""
        def corners(low: Point, high: Point) -> list[Point]:
            return list(itertools.product(*zip(low, high)))

        axes = list(zip(*positions))
        points = _mat4_points(pose.inverse, corners(tuple(map(min, axes)), tuple(map(max, axes))))
        joint, ball = pose.joint, 0.0
        while joint >= 0:
            node, parent = self.table[joint]
            move, turn, scale = (
                ranges.get((joint, path), (self.nodes[node].get(path, rest),) * 2)
                for path, rest in (("translation", (0, 0, 0)), ("rotation", (0, 0, 0, 1)), ("scale", (1, 1, 1)))
            )
            points = [(x * a, y * b, z * c) for x, y, z in points for a, b, c in corners(*scale)]
            ball *= max(abs(value) for key in scale for value in key)
            if turn[0] == turn[1]:
                points = _mat4_points(_mat4_from_node({"rotation": turn[0]}), points)
            else:
                ball += max(math.hypot(*point) for point in points)
                points = [(0.0, 0.0, 0.0)]
            axes = list(zip(*points))
            points = corners(tuple(min(a) + t for a, t in zip(axes, move[0])), tuple(max(a) + t for a, t in zip(axes, move[1])))
            joint = parent
        axes = list(zip(*points))
        return corners(tuple(min(a) - ball for a in axes), tuple(max(a) + ball for a in axes))

    def skin_slots(self, skin: Skin) -> list[int]:
        """Table index of each joint that the glTF skin lists."""
        return [self.index[skin.order[slot]] for slot in skin.slots]

    def skin_blob(
        self, mesh_id: int, slots: list[int], inverses: list[list[float]], joints: list[tuple[float, ...]],
        weights: list[tuple[float, ...]],
    ) -> bytes:
        """MSKIN001 with the table up to the last of `slots`. The joints of other skins before it have no weight here."""
        table = self.table[:max(slots) + 1]
        rows = [_mat4_to_row3x4(_mat4_ident())] * len(table)
        for slot, inverse in zip(slots, inverses):
            rows[slot] = _mat4_to_row3x4(inverse)
        vcount = min(len(joints), len(weights))
        buf = bytearray(struct.pack("<Q6I", MSKIN_MAGIC, ASSET_VERSION, mesh_id, len(table), vcount, 0, 0))
        buf += struct.pack(f"<{len(table)}i", *(parent for _, parent in table))
        for row in rows:
            buf += struct.pack("<12f", *row)
        for node, _ in table:
            desc = self.nodes[node]
            buf += struct.pack("<10f", *desc.get("translation", (0, 0, 0))[:3], *desc.get("rotation", (0, 0, 0, 1))[:4],
                               *desc.get("scale", (1, 1, 1))[:3])
        for vertex in zip(joints, weights):
            j4, w4 = _influence(*vertex, slots)
            buf += struct.pack("<8H", *j4, *(max(0, min(65535, int(round(x * 65535.0)))) for x in w4))
        return bytes(buf)

    def rest_matrices(
        self, skin: Skin, inverses: list[list[float]], joints: list[tuple[float, ...]], weights: list[tuple[float, ...]],
    ) -> list[list[float]]:
        """What the rest pose of a skin outside the table does to each vertex."""
        world: dict[int, list[float]] = {}
        for node in skin.order:
            world[node] = _mat4_mul(world.get(self.parents.get(node), _mat4_ident()), _mat4_from_node(self.nodes[node]))
        binds = [_mat4_mul(world[skin.order[slot]], inverse) for slot, inverse in zip(skin.slots, inverses)]
        out = []
        for vertex in zip(joints, weights):
            j4, w4 = _influence(*vertex, range(len(binds)))
            out.append([sum(w * binds[j][k] for j, w in zip(j4, w4)) for k in range(16)])
        return out
