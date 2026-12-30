"""Run all functional Workbench checks with one compiler invocation."""

from test_workbench_play_recovery import main as check_play_recovery
from test_workbench_impacts import main as check_impacts
from test_workbench_documents import main as check_documents
from test_workbench_scene_size import main as check_scene_size
from test_workbench_scene_fields import main as check_scene_fields
from test_workbench_recovery import main as check_recovery
from test_workbench_scene_safety import main as check_scene_safety
from test_workbench_revisions import main as check_revisions
from test_workbench_hierarchy import main as check_hierarchy
from test_workbench_selection import main as check_selection
from test_workbench_arrange import main as check_arrange
from test_workbench_mesh_sources import main as check_mesh_sources
from test_workbench_profiler import main as check_profiler
from test_workbench_spatial import main as check_spatial
from test_workbench_surfaces import main as check_surfaces
from test_workbench_lights import main as check_lights
from test_workbench_inspect import main as check_scene_pages
from test_workbench_playtest import main as check_playtest
from test_workbench_game_view import main as check_game_view
from test_workbench_inspector import main as check_inspector
from test_workbench_inspector_reach import main as check_inspector_reach
from test_workbench_asset_catalog import main as check_asset_catalog
from test_workbench_asset_search import main as check_asset_search
from test_workbench_glb_import import main as check_glb_import
from test_workbench_position import main as check_position
from test_workbench_rotation import main as check_rotation
from test_workbench_skin_pause import main as check_skin_pause
from test_workbench_skin_instances import main as check_skin_instances
from test_workbench_ux import main as check_ux
from test_workbench_session_metrics import main as check_session_metrics
from test_profiler_memory import main as check_profiler_memory


def main() raises:
    check_play_recovery()
    check_impacts()
    check_documents()
    check_scene_size()
    check_scene_fields()
    check_recovery()
    check_scene_safety()
    check_revisions()
    check_hierarchy()
    check_selection()
    check_arrange()
    check_mesh_sources()
    check_profiler()
    check_spatial()
    check_surfaces()
    check_lights()
    check_scene_pages()
    check_playtest()
    check_game_view()
    check_inspector()
    check_inspector_reach()
    check_asset_catalog()
    check_asset_search()
    check_glb_import()
    check_position()
    check_rotation()
    check_skin_pause()
    check_skin_instances()
    check_ux()
    check_session_metrics()
    check_profiler_memory()
    print("Workbench functional checks passed")
