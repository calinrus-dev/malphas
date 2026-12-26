"""Standalone Malphas Navigation Package (`malphas_nav`, depends only on `math`).

Quick-start (all storage belongs to the caller; no call allocates):
    from math import Vec3f
    from nav import NavAgentShape, NavGrid, NavNode, NavScratch, nav_find_path
    var cells = List[UInt32](length=64 * 64, fill=0)
    var nodes = List[NavNode](length=64 * 64, fill=NavNode.empty())
    var turns = List[Vec3f](length=32, fill=Vec3f(0.0, 0.0, 0.0))
    var grid = NavGrid(Span(cells), 64, 64, Vec3f(-16.0, 0.0, -16.0), 0.5)
    grid.block_aabb(Vec3f(-1.0, 0.0, -8.0), Vec3f(1.0, 2.0, 8.0), NavAgentShape(0.4, 1.8, 0.3))
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var path = nav_find_path(grid, scratch, Vec3f(-8.0, 0.0, 0.0), Vec3f(8.0, 0.0, 0.0), Span(turns))
"""

from .grid import NAV_MAX_SIDE, NavAgentShape, NavError, NavGrid
from .pathfind import NavNode, NavPath, NavPathStatus, NavScratch, nav_find_path
from .crowd import NAV_MAX_NEIGHBORS, NavCrowd, nav_crowd_step, nav_crowd_storage
from .obstacles import NavCover, NavObstacle, NavObstacleHandle, NavObstacles
