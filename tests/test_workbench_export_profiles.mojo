"""Export profile validation, EXP1 round trips with corruption, and pack arguments."""

from std.testing import assert_equal, assert_false, assert_true
from abi.host import MALPHAS_ABI_VERSION
from vfs.archive import vfs_fnv1a_64_span
from workbench.export_profiles import (
    CHECKSUM_LINE_BYTES,
    EXPORT_CONFIG_BYTES,
    EXPORT_PACK_ARGS_BYTES,
    EXPORT_PROFILE_CAPACITY,
    ExportBuildMode,
    ExportProfile,
    ExportProfileSet,
    ExportTarget,
    ExportValidationError,
    format_pack_args,
    valid_path_component,
)


def make_profile(
    name: String, output_dir: String = "dist/game", scene: String = "main.mscene",
    package_id: String = "com.studio.game", target: ExportTarget = ExportTarget.android_arm64,
) -> Tuple[ExportProfile, ExportValidationError]:
    var profile = ExportProfile(target, ExportBuildMode.release)
    var status = profile.set_text(name.as_bytes(), output_dir.as_bytes(), scene.as_bytes(), package_id.as_bytes())
    return (profile^, status)


def check_status(got: ExportValidationError, expected: ExportValidationError, label: String) raises:
    assert_true(got == expected, label)


def serialize(profiles: ExportProfileSet) raises -> List[UInt8]:
    var data = List[UInt8](length=EXPORT_CONFIG_BYTES, fill=0)
    var size = profiles.serialize(Span(data))
    assert_true(size > 0)
    data.shrink(size)
    return data^


def seal(body: String) -> List[UInt8]:
    """Add a valid checksum, so that only the parser can reject `body`."""
    var hash = vfs_fnv1a_64_span(body.as_bytes())
    var text = body + "fnv1a="
    var digits = "0123456789abcdef".as_bytes()
    for i in range(16):
        text += chr(Int(digits[Int((hash >> UInt64(60 - 4 * i)) & 15)]))
    text += "\n"
    return List[UInt8](text.as_bytes())


def pack_args(profile: ExportProfile) raises -> String:
    var buf = Array[UInt8, EXPORT_PACK_ARGS_BYTES](fill=0)
    var size = format_pack_args(profile, Span(buf))
    if size < 0: return "unsupported"
    return String(from_utf8=Span(buf)[:size])


def check_defaults() raises:
    var profiles = ExportProfileSet.with_defaults()
    assert_equal(len(profiles), 3)
    var linux = profiles.at(profiles.find("linux-x64".as_bytes())).value().copy()
    var win64 = profiles.at(profiles.find("win64-x64".as_bytes())).value().copy()
    var android = profiles.at(profiles.find("android-arm64".as_bytes())).value().copy()
    assert_true(linux.target == ExportTarget.linux_x64)
    assert_true(win64.target == ExportTarget.win64_x64)
    assert_true(android.target == ExportTarget.android_arm64)
    assert_equal(linux.abi_version, MALPHAS_ABI_VERSION)
    assert_false(Bool(profiles.at(3)))
    assert_false(Bool(profiles.at(-1)))


def check_paths() raises:
    var rejected = [
        String(""), "../evil", "a/../evil", "a/..", "..", ".", "./a", "/etc/passwd", "a//b", "a/", "a\\b",
        "C:/out", "a; rm -rf", "a;b", "a b", "$(id)", "`id`", "a|b", "a&b", "a>b", "a*", "a?", "~/a", "a'b",
        "a\"b", "a\nb", "a\x00b", "a\x7fb", "\xc3\xa1", "-rf", "a/--out", "a.", "nul", "a/COM1.txt", "lpt9",
    ]
    for path in rejected:
        check_status(make_profile("p", output_dir=path)[1], ExportValidationError.invalid_path_chars, path)
        if path.byte_length() > 0:
            check_status(make_profile("p", scene=path)[1], ExportValidationError.invalid_path_chars, path)
            check_status(make_profile(path)[1], ExportValidationError.invalid_path_chars, path)
    for path in [String("dist"), "Dist/game_1.0/linux-x64", ".cache/out", "console/com10", "a..b"]:
        check_status(make_profile("p", output_dir=path)[1], ExportValidationError.ok, path)

    check_status(make_profile("")[1], ExportValidationError.empty_name, "empty name")
    for scene in [String(""), "main", "main.txt", ".mscene"]:
        check_status(make_profile("p", scene=scene)[1], ExportValidationError.missing_entry_scene, scene)
    check_status(make_profile("a" * 32, "b" * 128)[1], ExportValidationError.ok, "texts at their limit")
    check_status(make_profile("a" * 33)[1], ExportValidationError.capacity_full, "long name")
    check_status(make_profile("p", "b" * 129)[1], ExportValidationError.capacity_full, "long path")


def check_package_ids() raises:
    for id in [
        String(""), "123.bad", "nodot", "Upper.Case", "com.Upper", "com..game", ".com.game", "com.game.",
        "com.1game", "com._game", "com.my-game", "com.game;id", "com.ga me", "com.game\n",
    ]:
        check_status(make_profile("p", package_id=id)[1], ExportValidationError.invalid_package_id, id)
        var expected = ExportValidationError.ok if id.byte_length() == 0 else ExportValidationError.invalid_package_id
        check_status(make_profile("p", package_id=id, target=ExportTarget.linux_x64)[1], expected, id)
    for id in [String("a.b"), "com.studio_2.game3"]:
        check_status(make_profile("p", package_id=id)[1], ExportValidationError.ok, id)


def check_set() raises:
    var profiles = ExportProfileSet()
    for i in range(EXPORT_PROFILE_CAPACITY):
        check_status(profiles.add(make_profile("p" + String(i))[0]), ExportValidationError.ok, "add")
    check_status(profiles.add(make_profile("p3")[0]), ExportValidationError.duplicate_profile, "duplicate")
    check_status(profiles.add(make_profile("extra")[0]), ExportValidationError.capacity_full, "full")
    check_status(profiles.add(make_profile("bad", "../evil")[0]), ExportValidationError.invalid_path_chars, "invalid")
    assert_true(profiles.remove("p3".as_bytes()))
    assert_false(profiles.remove("p3".as_bytes()))
    assert_equal(len(profiles), EXPORT_PROFILE_CAPACITY - 1)
    assert_equal(profiles.find("p4".as_bytes()), 3)
    assert_equal(profiles.find("p15".as_bytes()), 14)
    check_status(profiles.add(make_profile("extra")[0]), ExportValidationError.ok, "reuse the free slot")


def check_round_trip() raises:
    var profiles = ExportProfileSet.with_defaults()
    var custom = make_profile("custom", "out/a.b", "levels/one.mscene")[0].copy()
    custom.build_mode = ExportBuildMode.shipping
    custom.strip_editor_symbols = False
    custom.sign_release = True
    custom.abi_version = 0xFFFFFFFF
    check_status(profiles.add(custom), ExportValidationError.ok, "custom")
    var data = serialize(profiles)

    var loaded = ExportProfileSet()
    check_status(loaded.deserialize(Span(data)), ExportValidationError.ok, "round trip")
    assert_true(serialize(loaded) == data)
    var got = loaded.at(3).value().copy()
    assert_true(got.target == ExportTarget.android_arm64 and got.build_mode == ExportBuildMode.shipping)
    assert_equal(String(from_utf8=got.name.as_bytes()), "custom")
    assert_equal(String(from_utf8=got.output_dir.as_bytes()), "out/a.b")
    assert_equal(String(from_utf8=got.entry_scene.as_bytes()), "levels/one.mscene")
    assert_equal(String(from_utf8=got.package_id.as_bytes()), "com.studio.game")
    assert_true(not got.strip_editor_symbols and got.compress_mpak and got.include_shaders and got.sign_release)
    assert_equal(got.abi_version, 0xFFFFFFFF)

    var empty = serialize(ExportProfileSet())
    check_status(loaded.deserialize(Span(empty)), ExportValidationError.ok, "empty set")
    assert_equal(len(loaded), 0)

    var full = ExportProfileSet()
    for i in range(EXPORT_PROFILE_CAPACITY):
        var profile = make_profile(
            "n" * 30 + String(10 + i), "d" * 128, "s" * 121 + ".mscene", "a." + "b" * 126)[0].copy()
        profile.build_mode = ExportBuildMode.shipping
        profile.abi_version = 0xFFFFFFFF
        check_status(full.add(profile), ExportValidationError.ok, "largest profile")
    var largest = serialize(full)
    assert_equal(len(largest), 9125)
    check_status(loaded.deserialize(Span(largest)), ExportValidationError.ok, "largest set")
    assert_true(serialize(loaded) == largest)


def check_corruption() raises:
    var data = serialize(ExportProfileSet.with_defaults())
    var kept = ExportProfileSet()
    _ = kept.add(make_profile("kept")[0])
    for i in range(len(data)):
        var original = data[i]
        for delta in range(1, 256):
            data[i] = original ^ UInt8(delta)
            if kept.deserialize(Span(data)) != ExportValidationError.corrupt_config:
                raise Error("accepted a changed byte at ", i)
        data[i] = original
        if kept.deserialize(Span(data)[:i]) != ExportValidationError.corrupt_config:
            raise Error("accepted a config cut at ", i)
        var small = List[UInt8](length=i, fill=0)
        assert_equal(ExportProfileSet.with_defaults().serialize(Span(small)), -1)
    data.append(10)
    check_status(kept.deserialize(Span(data)), ExportValidationError.corrupt_config, "trailing byte")
    assert_equal(len(kept), 1)
    assert_equal(kept.find("kept".as_bytes()), 0)


def check_resealed() raises:
    """A valid checksum does not bypass the profile rules or the canonical form."""
    var profiles = ExportProfileSet()
    _ = profiles.add(make_profile("p")[0])
    var data = serialize(profiles)
    var text = String(from_utf8=Span(data)[:len(data) - CHECKSUM_LINE_BYTES])
    var profile_text = String(text.removeprefix("EXP1\ncount=1\n"))
    var loaded = ExportProfileSet()
    check_status(loaded.deserialize(Span(seal(text))), ExportValidationError.ok, "sealed as written")
    for edit in [
        ("EXP1", "EXP2"), ("count=1", "count=0"), ("count=1", "count=2"), ("count=1", "count=01"),
        ("count=1", "count=17"), ("count=1", "count="), ("target=android_arm64", "target=wasm"),
        ("mode=release", "mode=fast"), ("name=p", "name="), ("dist/game", "../evil"), ("dist/game", "/etc/passwd"),
        ("dist/game", "a;id"), ("dist/game", "d" * 129), ("main.mscene", ""), ("com.studio.game", "nodot"),
        ("sign_release=0", "sign_release=2"), ("abi=1", "abi=4294967296"), ("abi=1", "abi=-1"), ("abi=1\n", ""),
        ("name=p\noutput=dist/game", "output=dist/game\nname=p"), ("\n", "\r\n"),
    ]:
        var changed = text.replace(edit[0], edit[1])
        assert_true(changed != text, edit[0])
        check_status(loaded.deserialize(Span(seal(changed))), ExportValidationError.corrupt_config, edit[1])
    var twice = seal("EXP1\ncount=2\n" + profile_text + profile_text)
    check_status(loaded.deserialize(Span(twice)), ExportValidationError.corrupt_config, "duplicate name")


def check_pack_args() raises:
    var profile = ExportProfileSet.default_linux()
    assert_equal(pack_args(profile), ". --profile release --out dist/linux-x64")
    profile.build_mode = ExportBuildMode.shipping
    assert_equal(pack_args(profile), ". --profile release --out dist/linux-x64")
    profile.build_mode = ExportBuildMode.debug
    assert_equal(pack_args(profile), "unsupported")
    profile.compress_mpak = False
    assert_equal(pack_args(profile), ". --profile debug --out dist/linux-x64")

    var small = Array[UInt8, 37](fill=0)
    assert_equal(format_pack_args(profile, Span(small)), -1)
    assert_true(profile.output_dir.assign(("d" * 128).as_bytes()))
    assert_equal(pack_args(profile), ". --profile debug --out " + "d" * 128)
    assert_true(profile.output_dir.assign("../evil".as_bytes()))
    assert_equal(pack_args(profile), "unsupported")

    assert_equal(pack_args(ExportProfileSet.default_win64()), "unsupported")
    assert_equal(pack_args(ExportProfileSet.default_android()), "unsupported")
    var signed = ExportProfileSet.default_linux()
    signed.sign_release = True
    assert_equal(pack_args(signed), "unsupported")
    var stale = ExportProfileSet.default_linux()
    stale.abi_version += 1
    assert_equal(pack_args(stale), "unsupported")


def check_adversarial() raises:
    # set_text must remain atomic when any field exceeds capacity.
    var p = ExportProfileSet.default_android()
    for bad in [
        ("n2", "d" * 129, "other.mscene", "org.x.y"),
        ("n2", "dist/b", "s" * 129, "org.x.y"),
        ("n2", "dist/b", "other.mscene", "p" * 129),
    ]:
        check_status(
            p.set_text(bad[0].as_bytes(), bad[1].as_bytes(), bad[2].as_bytes(), bad[3].as_bytes()),
            ExportValidationError.capacity_full, "atomic set_text",
        )
        assert_equal(String(from_utf8=p.name.as_bytes()), "android-arm64")
        assert_equal(String(from_utf8=p.output_dir.as_bytes()), "dist/android-arm64")
        assert_equal(String(from_utf8=p.entry_scene.as_bytes()), "main.mscene")
        assert_equal(String(from_utf8=p.package_id.as_bytes()), "com.example.game")

    # valid_path_component rejects options, Windows devices, trailing dots, backslashes and high bytes.
    for bad_name in ["-flag", "CON.mscene", "com1.txt", "foo.", "dir\\sub"]:
        assert_false(valid_path_component(bad_name.as_bytes()), bad_name)
    var high_byte = [UInt8(0xC1)]
    assert_false(valid_path_component(Span(high_byte)))

    # Sealed corrupt profiles (.mscene bare suffix, dup name, count=17, trailing newline, count=01).
    var one = ExportProfileSet()
    _ = one.add(make_profile("p")[0])
    var raw = serialize(one)
    var body_len = len(raw) - CHECKSUM_LINE_BYTES
    var text = String(from_utf8=Span(raw)[:body_len])
    var p_text = String(text.removeprefix("EXP1\ncount=1\n"))
    var loaded = ExportProfileSet()
    for sealed_bad in [
        text.replace("scene=main.mscene", "scene=.mscene"),
        "EXP1\ncount=2\n" + p_text + p_text,
        text.replace("count=1", "count=17"),
        text + "\n",
        text.replace("count=1", "count=01"),
    ]:
        check_status(loaded.deserialize(Span(seal(sealed_bad))), ExportValidationError.corrupt_config, sealed_bad)

    # serialize boundary sizes: 0, body-1, body, body+22 fail; body+23 succeeds.
    for sz in [0, body_len - 1, body_len, body_len + 22]:
        var small = List[UInt8](length=sz, fill=0)
        assert_equal(one.serialize(Span(small)), -1)
    var exact = List[UInt8](length=body_len + 23, fill=0)
    assert_equal(one.serialize(Span(exact)), body_len + 23)


def main() raises:
    check_defaults()
    check_paths()
    check_package_ids()
    check_set()
    check_round_trip()
    check_corruption()
    check_resealed()
    check_pack_args()
    check_adversarial()
    print("PASS workbench export profiles")
