from std.math import inf, isfinite, nan
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from ecs.planar_meta import PlanarSchema, UiAngleTag, UiColorTag, UiReadOnlyTag
from ecs.reflect_ui import (
    MAX_UI_COMPONENTS,
    UI_FIELD_LOG_SCALE,
    UI_FIELD_READ_ONLY,
    UI_FIELD_RESETTABLE,
    ComponentUiMeta,
    FieldUiMeta,
    UiGroupKind,
    UiMetaRegistry,
    UiMetaStatus,
    UiWidgetHint,
    _ui_home_slot,
    ui_field_hash,
    ui_label,
    ui_unit,
)
from ecs.registry import CompNameEntry


@fieldwise_init
struct Offset3(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@__annotation(UiColorTag(1))
@fieldwise_init
struct LinearRgb(TrivialRegisterPassable):
    var r: Float32
    var g: Float32
    var b: Float32


@__annotation(UiColorTag(1))
@fieldwise_init
struct Rgba8(TrivialRegisterPassable):
    var r: UInt8
    var g: UInt8
    var b: UInt8
    var a: UInt8


@__annotation(UiAngleTag(1))
@fieldwise_init
struct Heading(TrivialRegisterPassable):
    var radians: Float32


@__annotation(UiReadOnlyTag(1))
@fieldwise_init
struct ShotStats(TrivialRegisterPassable):
    var fired: UInt32


@fieldwise_init
struct TurretMount(TrivialRegisterPassable):
    var muzzle: Offset3
    var glow: LinearRgb
    var rim: LinearRgb
    var decal: Rgba8
    var heading: Heading
    var yaw: Float32
    var range_m: Float32
    var charge_percent: Float32
    var armed: Bool
    var burst: UInt8
    var team: Int32
    var seed: UInt64
    var recoil: SIMD[DType.float32, 4]
    var tint: UInt32
    var stats: ShotStats


@fieldwise_init
struct ExpectedField(TrivialRegisterPassable):
    var name: StaticString
    var label: StaticString
    var widget: UiWidgetHint
    var min_val: Float32
    var max_val: Float32
    var unit: StaticString


def assert_text(entry: CompNameEntry, expected: StringSpan) raises:
    var b = expected.as_bytes()
    assert_equal(entry.name_len(), len(b))
    for i in range(len(b)):
        assert_equal(entry.name_byte(i), b[i])


def test_derive_from_planar_schema() raises:
    comptime BIG: Float32 = 3.4028234663852886e38
    comptime TWO_PI: Float32 = 6.28318530717959
    var meta = ComponentUiMeta.from_planar_schema[TurretMount](UiGroupKind.gameplay)
    assert_equal(meta.schema_hash, PlanarSchema[TurretMount].SCHEMA_HASH)
    assert_true(meta.group == UiGroupKind.gameplay)
    assert_text(meta.title, "Turret Mount")
    assert_equal(meta.field_count, PlanarSchema[TurretMount].LEAF_COUNT)

    var expected = [
        ExpectedField("muzzle.x", "Muzzle x", UiWidgetHint.vec3_xyz, -BIG, BIG, ""),
        ExpectedField("muzzle.z", "Muzzle z", UiWidgetHint.vec3_xyz, -BIG, BIG, ""),
        ExpectedField("glow.r", "Glow r", UiWidgetHint.color_rgb, 0, 1, ""),
        ExpectedField("rim.b", "Rim b", UiWidgetHint.color_rgb, 0, 1, ""),
        ExpectedField("decal.a", "Decal a", UiWidgetHint.color_rgba, 0, 255, ""),
        ExpectedField("heading.radians", "Heading radians", UiWidgetHint.angle_deg, -TWO_PI, TWO_PI, "deg"),
        ExpectedField("yaw", "Yaw", UiWidgetHint.angle_deg, -TWO_PI, TWO_PI, "deg"),
        ExpectedField("range_m", "Range", UiWidgetHint.drag_f32, -BIG, BIG, "m"),
        ExpectedField("charge_percent", "Charge", UiWidgetHint.slider_f32, 0, 100, "%"),
        ExpectedField("armed", "Armed", UiWidgetHint.checkbox, 0, 1, ""),
        ExpectedField("burst", "Burst", UiWidgetHint.slider_i32, 0, 255, ""),
        ExpectedField("team", "Team", UiWidgetHint.auto_dtype, -2147483648.0, 2147483648.0, ""),
        ExpectedField("seed", "Seed", UiWidgetHint.auto_dtype, 0, 18446744073709551616.0, ""),
        ExpectedField("recoil", "Recoil", UiWidgetHint.read_only, -BIG, BIG, ""),
        ExpectedField("tint", "Tint", UiWidgetHint.color_rgba, 0, 4294967296.0, ""),
        ExpectedField("stats.fired", "Stats fired", UiWidgetHint.auto_dtype, 0, 4294967296.0, ""),
    ]
    for e in expected:
        var i = meta.find_field(ui_field_hash(e.name))
        assert_true(i >= 0, e.name)
        var f = meta.fields[i]
        assert_true(f.is_valid(), e.name)
        assert_true(f.widget == e.widget, e.name)
        assert_equal(f.min_val, e.min_val)
        assert_equal(f.max_val, e.max_val)
        assert_equal(f.unit, ui_unit(e.unit))
        assert_text(f.label, e.label)
        assert_equal(f.is_read_only(), e.name == "recoil" or e.name == "stats.fired")
    assert_equal(meta.find_field(ui_field_hash("muzzle.x")), 0)
    assert_equal(meta.find_field(ui_field_hash("missing")), -1)
    assert_almost_equal(meta.fields[meta.find_field(ui_field_hash("yaw"))].display_scale(), 57.29578, atol=1e-4)


def test_clamp_and_snap() raises:
    var f = FieldUiMeta.ranged("gain", "Gain", UiWidgetHint.slider_f32, -2, 3, 0.25, 0.5)
    var requested = [
        Float32(0.6), 0.63, -9, 9, -1.9, nan[DType.float32](), inf[DType.float32](), -inf[DType.float32]()
    ]
    var snapped = [Float32(0.5), 0.75, -2, 3, -2, 0.5, 0.5, 0.5]
    for i in range(len(requested)):
        assert_equal(f.snap_step(requested[i]), snapped[i])
    assert_equal(f.clamp_f32(0.6), 0.6)
    assert_equal(f.clamp_f32(nan[DType.float32]()), 0.5)
    assert_equal(f.clamp_i32(-7), -2)

    # Unbounded derived fields keep their step, and Int32 limits survive the Float32 bounds.
    var mount = ComponentUiMeta.from_planar_schema[TurretMount]()
    assert_almost_equal(mount.fields[0].snap_step(12.344), 12.34, atol=1e-5)
    var team = mount.fields[mount.find_field(ui_field_hash("team"))]
    var value: Int32 = 0
    for limit in [Int32.min, Int32(16777217), Int32.max]:
        assert_true(team.edit_i32(value, limit))
        assert_equal(value, limit)
    team.step = 1000
    assert_true(team.edit_i32(value, Int32.max - 1000))
    assert_equal(value, 2147483000)


def test_log_slider_roundtrip() raises:
    var f = FieldUiMeta.ranged(
        "intensity", "Intensity", UiWidgetHint.slider_f32, 0.01, 10000, 0, 1, flags=UI_FIELD_LOG_SCALE
    )
    assert_almost_equal(f.to_slider(10), 0.5, atol=1e-6)
    assert_equal(f.from_slider(0), Float32(0.01))
    assert_equal(f.from_slider(1), 10000)
    assert_equal(f.from_slider(nan[DType.float32]()), 1)
    for v in [Float32(0.01), 0.37, 1, 42, 999, 10000]:
        assert_almost_equal(f.from_slider(f.to_slider(v)), v, rtol=1e-5)
    f.flags = 0
    assert_almost_equal(f.from_slider(f.to_slider(2500)), 2500, rtol=1e-6)


def test_read_only_and_invalid_fields_are_rejected() raises:
    var meta = ComponentUiMeta(7, ui_label("Weapon"))
    var f = FieldUiMeta.ranged("heat", "Heat", UiWidgetHint.slider_f32, 0, 10, 1, 2, "kg", UI_FIELD_READ_ONLY)
    var value: Float32 = 4
    var integer: Int32 = 4
    assert_false(f.edit_f32(value, 9))
    assert_false(f.edit_i32(integer, 9))
    assert_equal(value, 4)
    assert_equal(integer, 4)
    f.flags = UI_FIELD_RESETTABLE
    assert_true(f.edit_f32(value, 8.7))
    assert_equal(value, 9)
    assert_true(meta.set_field(f) == UiMetaStatus.ok)

    var bad = [f, f, f, f, f]
    bad[0].min_val = 11
    bad[1].max_val = inf[DType.float32]()
    bad[2].step = nan[DType.float32]()
    bad[3].default_val = nan[DType.float32]()
    bad[4].flags = UI_FIELD_LOG_SCALE
    for b in bad:
        assert_true(meta.set_field(b) == UiMetaStatus.invalid_range)
    assert_equal(meta.field_count, 1)

    f.max_val = 20
    assert_true(meta.set_field(f) == UiMetaStatus.ok)
    assert_equal(meta.field_count, 1)
    assert_equal(meta.fields[0].max_val, 20)
    for i in range(1, 32):
        f.field_name_hash = UInt64(i)
        assert_true(meta.set_field(f) == UiMetaStatus.ok)
    f.field_name_hash = 99
    assert_true(meta.set_field(f) == UiMetaStatus.capacity)


def test_registry_collisions_and_capacity() raises:
    var reg = UiMetaRegistry()
    # Half of the keys share the last slot, so their probe run wraps around the table.
    var hashes = List[UInt64]()
    var h: UInt64 = 1
    while len(hashes) < MAX_UI_COMPONENTS:
        if len(hashes) >= MAX_UI_COMPONENTS // 2 or _ui_home_slot(h) == 255:
            hashes.append(h)
        h += 2
    for i in range(MAX_UI_COMPONENTS):
        assert_equal(reg.find_component_index(hashes[i]), -1)
        assert_true(reg.register_component_meta(ComponentUiMeta(hashes[i], ui_label("C"))) == UiMetaStatus.ok)
    for i in range(MAX_UI_COMPONENTS):
        assert_equal(reg.find_component_index(hashes[i]), i)

    assert_false(Bool(reg.find_component_meta(h)))
    assert_true(reg.register_component_meta(ComponentUiMeta(h, ui_label("D"))) == UiMetaStatus.capacity)
    assert_true(reg.register_component_meta(ComponentUiMeta(0, ui_label("D"))) == UiMetaStatus.invalid_hash)
    assert_true(reg.register_component_meta(ComponentUiMeta(hashes[9], ui_label("New"))) == UiMetaStatus.ok)
    assert_equal(reg.count, MAX_UI_COMPONENTS)
    assert_equal(reg.find_component_index(hashes[9]), 9)
    assert_text(reg.find_component_meta(hashes[9]).value()[].title, "New")


def test_registry_derive_keeps_custom_section() raises:
    var reg = UiMetaRegistry()
    comptime HASH = PlanarSchema[TurretMount].SCHEMA_HASH
    assert_false(Bool(reg.find_component_meta(HASH)))
    assert_true(reg.derive_from_planar_schema[TurretMount](UiGroupKind.gameplay) == UiMetaStatus.ok)
    var custom = reg.find_component_meta(HASH).value()[].copy()
    assert_true(custom.group == UiGroupKind.gameplay)
    custom.title = ui_label("Turret")
    assert_true(reg.register_component_meta(custom) == UiMetaStatus.ok)
    assert_true(reg.derive_from_planar_schema[TurretMount]() == UiMetaStatus.ok)
    assert_equal(reg.count, 1)
    assert_text(reg.find_component_meta(HASH).value()[].title, "Turret")



@fieldwise_init
struct LongPrefixColors(TrivialRegisterPassable):
    var very_long_shared_prefix_for_colors_one: LinearRgb
    var very_long_shared_prefix_for_colors_two: LinearRgb


@fieldwise_init
struct Scalar35(TrivialRegisterPassable):
    var f00: Float32; var f01: Float32; var f02: Float32; var f03: Float32; var f04: Float32
    var f05: Float32; var f06: Float32; var f07: Float32; var f08: Float32; var f09: Float32
    var f10: Float32; var f11: Float32; var f12: Float32; var f13: Float32; var f14: Float32
    var f15: Float32; var f16: Float32; var f17: Float32; var f18: Float32; var f19: Float32
    var f20: Float32; var f21: Float32; var f22: Float32; var f23: Float32; var f24: Float32
    var f25: Float32; var f26: Float32; var f27: Float32; var f28: Float32; var f29: Float32
    var f30: Float32; var f31: Float32; var f32: Float32; var f33: Float32; var f34: Float32


def test_log_slider_near_f32_max_does_not_overflow() raises:
    comptime BIG: Float32 = 3.4028234663852886e38
    var f = FieldUiMeta.ranged(
        "big", "Big", UiWidgetHint.slider_f32, Float32(1.0e37), BIG, 0, Float32(1.0e37), flags=UI_FIELD_LOG_SCALE
    )
    var p_mid = f.from_slider(0.5)
    var p_a = f.from_slider(Float32(0.99999988))
    var p_b = f.from_slider(Float32(0.99999994))
    assert_true(isfinite(p_mid) and isfinite(p_a) and isfinite(p_b))
    assert_true(f.min_val < p_mid and p_mid < p_a and p_a <= p_b and p_b <= f.max_val)
    assert_true(p_b > Float32(3.0e38))
    assert_almost_equal(f.to_slider(BIG), Float32(1.0), atol=1e-6)
    assert_almost_equal(f.to_slider(Float32(1.0e38)), Float32(0.6528089), atol=1e-5)


def test_long_prefix_colors_leaf_cap_and_clamp_i32_edge() raises:
    # FieldDesc truncates leaf names at 24 bytes, so adjacent RGB structs sharing a >24B prefix merge to 6 siblings.
    var colors = ComponentUiMeta.from_planar_schema[LongPrefixColors]()
    assert_equal(colors.field_count, 6)
    var h0 = colors.fields[0].field_name_hash
    for i in range(6):
        assert_equal(colors.fields[i].field_name_hash, h0)
        assert_true(colors.fields[i].widget == UiWidgetHint.slider_f32)

    # More than 32 scalar leaves cap cleanly at MAX_SCHEMA_LEAVES without OOB writes.
    var m35 = ComponentUiMeta.from_planar_schema[Scalar35]()
    assert_equal(m35.field_count, 32)
    var extra = FieldUiMeta.ranged("extra", "Extra", UiWidgetHint.drag_f32, 0, 1, 0, 0)
    assert_true(m35.set_field(extra) == UiMetaStatus.capacity)

    # Empty integer interval 0.2..0.8 deterministically yields 0; non-finite bounds preserve input without Int32(NaN) UB.
    var frac = FieldUiMeta.ranged("frac", "Frac", UiWidgetHint.slider_i32, Float32(0.2), Float32(0.8), 0, Float32(0.5))
    assert_equal(frac.clamp_i32(-5), Int32(0))
    assert_equal(frac.clamp_i32(0), Int32(0))
    assert_equal(frac.clamp_i32(1), Int32(0))
    var nan_f = FieldUiMeta.ranged("nanf", "NanF", UiWidgetHint.slider_i32, nan[DType.float32](), Float32(1.0), 0, Float32(0.0))
    assert_equal(nan_f.clamp_i32(5), Int32(5))

    # *_percent suffix currently derives slider_f32 (0..100, display_scale=1) rather than unit_percent (0..1, display_scale=100).
    var mount = ComponentUiMeta.from_planar_schema[TurretMount]()
    var charge = mount.fields[mount.find_field(ui_field_hash("charge_percent"))]
    assert_true(charge.widget == UiWidgetHint.slider_f32)
    assert_equal(charge.display_scale(), Float32(1.0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
