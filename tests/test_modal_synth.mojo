"""Standalone verification for FEM Modal Impact Synthesis (`modules/audio/modal_synth.mojo`)."""

from std.testing import assert_true, assert_equal
from modules.audio.modal_synth import (
    ModalBank,
    ModalImpactVoice,
    GEOM_BAR_BEAM,
    GEOM_HOLLOW_CYLINDER,
    MAT_STEEL,
    MAT_BRONZE_BELL,
    MAT_OAK_WOOD,
    ZONE_CENTER,
    ZONE_EDGE,
    ZONE_CORNER,
)


def _read_file_bytes(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        var s = f.read_bytes()
        return s^


def main() raises:
    var raw = _read_file_bytes("assets/acoustics/phoenix_fem_modal_72.bin")
    var bank = ModalBank.load_bytes(raw)
    assert_equal(bank.count, 72)

    var idx_steel = bank.preset_index(GEOM_BAR_BEAM, MAT_STEEL)
    var idx_wood = bank.preset_index(GEOM_BAR_BEAM, MAT_OAK_WOOD)
    var idx_bell = bank.preset_index(GEOM_HOLLOW_CYLINDER, MAT_BRONZE_BELL)

    # Verify real physical eigenvalue separation: steel rings longer than oak wood (decay ratio > 5x)
    var d_steel = bank.presets[idx_steel].decays_s[0]
    var d_wood = bank.presets[idx_wood].decays_s[0]
    assert_true(d_wood > d_steel * Float32(5.0))

    # Synthesize 4800 samples (100 ms @ 48 kHz) for center vs edge strikes and verify distinct waveforms
    var v_center = ModalImpactVoice()
    var v_edge = ModalImpactVoice()
    v_center.strike(bank.presets[idx_bell], Float32(6.0), Float32(1.0), ZONE_CENTER)
    v_edge.strike(bank.presets[idx_bell], Float32(6.0), Float32(1.0), ZONE_EDGE)

    var e_center = Float32(0.0)
    var e_edge = Float32(0.0)
    var diff_e = Float32(0.0)
    for _ in range(4800):
        var sc = v_center.step_sample()
        var se = v_edge.step_sample()
        e_center += sc * sc
        e_edge += se * se
        var d = sc - se
        diff_e += d * d
    assert_true(e_center > Float32(0.01) and e_edge > Float32(0.01))
    assert_true(diff_e > Float32(0.001))

    # Verify steel tail retains much more energy after 200 ms than damped oak wood
    var v_st = ModalImpactVoice()
    var v_wd = ModalImpactVoice()
    v_st.strike(bank.presets[idx_steel], Float32(8.0), Float32(1.0), ZONE_CORNER)
    v_wd.strike(bank.presets[idx_wood], Float32(8.0), Float32(1.0), ZONE_CORNER)
    var tail_st = Float32(0.0)
    var tail_wd = Float32(0.0)
    for n in range(9600):
        var a = v_st.step_sample()
        var b = v_wd.step_sample()
        if n >= 7200:
            tail_st += a * a
            tail_wd += b * b
    assert_true(tail_st > tail_wd * Float32(10.0))
    print("PASS FEM MODAL SYNTH | objects=72 | steel_d0=", d_steel, "wood_d0=", d_wood, "tail_ratio=", tail_st / max(tail_wd, Float32(1e-9)))
