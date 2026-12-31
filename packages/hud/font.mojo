"""Built-in 5x7 bitmap font for printable ASCII and Latin-1."""

from std.builtin.globals import global_constant

# Glyphs 32 to 126, then 160 to 255. Bit `row * 5 + column` is set where the glyph has ink, from the top left.
comptime _GLYPHS: Array[UInt64, 191] = [
    0x000000000, 0x100421084, 0x00000294A, 0x295F57D4A, 0x11F4717C4,  # space ! " # $
    0x632222263, 0x593511526, 0x000001084, 0x208210888, 0x088842082,  # % & ' ( )
    0x009575480, 0x0084F9080, 0x088C00000, 0x0000F8000, 0x18C000000,  # * + , - .
    0x002222200, 0x3A33AE62E, 0x3884210C4, 0x7C444422E, 0x3A304111F,  # / 0 1 2 3
    0x211F4A988, 0x3A3083C3F, 0x3A317844C, 0x08422221F, 0x3A317462E,  # 4 5 6 7 8
    0x1910F462E, 0x00C6018C0, 0x0886018C0, 0x208208888, 0x001F07C00,  # 9 : ; < =
    0x088882082, 0x10044422E, 0x3AB5B422E, 0x4631FC62E, 0x3E317C62F,  # > ? @ A B
    0x3A210862E, 0x1D318C527, 0x7C217843F, 0x04217843F, 0x7A31E862E,  # C D E F G
    0x4631FC631, 0x38842108E, 0x19284211C, 0x452519531, 0x7C2108421,  # H I J K L
    0x4631AD771, 0x4639ACE31, 0x3A318C62E, 0x04217C62F, 0x59358C62E,  # M N O P Q
    0x45257C62F, 0x3E107043E, 0x10842109F, 0x3A318C631, 0x11518C631,  # R S T U V
    0x2AB5AC631, 0x462A22A31, 0x108454631, 0x7C222221F, 0x38421084E,  # W X Y Z [
    0x020820820, 0x39084210E, 0x000004544, 0x7C0000000, 0x000002082,  # \ ] ^ _ `
    0x7A3E83800, 0x3E319B421, 0x3A210B800, 0x7A31CDA10, 0x383F8B800,  # a b c d e
    0x084238A4C, 0x3A1E8C7C0, 0x46319B421, 0x388421804, 0x192843008,  # f g h i j
    0x24A32A421, 0x388421086, 0x4635AAC00, 0x46319B400, 0x3A318B800,  # k l m n o
    0x042F8BC00, 0x421ECD800, 0x04219B400, 0x3E0E0B800, 0x324211C42,  # p q r s t
    0x5B318C400, 0x11518C400, 0x2AB58C400, 0x454454400, 0x3A1E8C400,  # u v w x y
    0x7C4447C00, 0x208411088, 0x108421084, 0x088441082, 0x0008A8800,  # z { | } ~
    # Latin-1 Supplement, by the code of the first glyph of each row
    0x000000000, 0x108421004, 0x11D5295C4, 0x7C4238A4C, 0x022E53A20,  # A0
    0x109F27D51, 0x108401084, 0x3E0E8B83E, 0x00000000A, 0x3A3DAF62E,  # A5
    0x001E0714C, 0x028A2AA80, 0x0210F8000, 0x000070000, 0x3A3BBEEEE,  # AA
    0x00000001F, 0x000001144, 0x7C0427C84, 0x000E11106, 0x000641906,  # AF
    0x000000888, 0x06E94A400, 0x5294B5EFE, 0x000020000, 0x188000000,  # B4
    0x000E210C4, 0x000E01144, 0x00AAA28A0, 0x439511531, 0x610D11531,  # B9
    0x439511D53, 0x3A2111004, 0x463F8B882, 0x463F8B888, 0x463F8B944,  # BE
    0x463F8B954, 0x463F8B80A, 0x463F8B94E, 0x74A5F94BE, 0x188E8862E,  # C3
    0x7C2F0FC82, 0x7C2F0FC88, 0x7C2F0FD44, 0x7C2F0FC0A, 0x388423882,  # C8
    0x388423888, 0x388423944, 0x38842380A, 0x3A52BCA4E, 0x47359C554,  # CD
    0x3A318C5C2, 0x3A318C5C8, 0x3A318C5C4, 0x3A318C5D6, 0x3A318C5D1,  # D2
    0x000A22800, 0x3E75AD73E, 0x3A318C482, 0x3A318C488, 0x3A318C544,  # D7
    0x3A318C40A, 0x108454488, 0x042F8C5E1, 0x15292A526, 0x7A3E83882,  # DC
    0x7A3E83888, 0x7A3E83944, 0x7A3E83954, 0x7A3E8380A, 0x7A3E8394E,  # E1
    0x68BFA2C00, 0x188E085C0, 0x383F8B882, 0x383F8B888, 0x383F8B944,  # E6
    0x383F8B80A, 0x388421882, 0x388421888, 0x388421944, 0x38842180A,  # EB
    0x3A3E8288A, 0x46319B554, 0x3A318B882, 0x3A318B888, 0x3A318B944,  # F0
    0x3A318B954, 0x3A318B80A, 0x0080F8080, 0x3E75CF800, 0x5B318C482,  # F5
    0x5B318C488, 0x5B318C544, 0x5B318C40A, 0x3A1E8C488, 0x042F8BC21,  # FA
    0x3A1E8C40A,  # FF
]

# Side of the quad of a glyph in font pixels: its cell in the font atlas, with an em of 10.
comptime HUD_GLYPH_CELL: Float32 = 14.0

# Advances of the same glyphs in sixteenths of a font pixel, from the header of `ui_atlas.mui`. Latin-1 takes those of its
# base letters. tests/test_text_latin1.py compares them.
comptime _ADVANCES: Array[UInt8, 191] = [
    45, 41, 70, 89, 89, 138, 122, 39, 55, 55, 74, 95, 41, 95, 41, 86,  # 20
    95, 95, 95, 95, 95, 95, 95, 95, 95, 95, 41, 41, 85, 85, 85, 78,  # 30
    167, 96, 101, 94, 107, 88, 81, 105, 111, 50, 53, 101, 84, 128, 111, 114,  # 40
    98, 114, 101, 93, 88, 108, 93, 137, 93, 95, 88, 54, 86, 54, 91, 86,  # 50
    54, 90, 97, 79, 98, 91, 58, 89, 95, 47, 47, 88, 50, 138, 95, 96,  # 60
    97, 98, 66, 79, 63, 94, 84, 121, 83, 84, 74, 54, 65, 54, 83,  # 70
    45, 41, 79, 95, 95, 95, 65, 79, 54, 167, 74, 85, 95, 95, 167, 54,  # A0
    74, 95, 74, 74, 54, 94, 95, 41, 54, 74, 74, 85, 138, 138, 138, 78,  # B0
    96, 96, 96, 96, 96, 96, 137, 94, 88, 88, 88, 88, 50, 50, 50, 50,  # C0
    107, 111, 114, 114, 114, 114, 114, 95, 114, 108, 108, 108, 108, 95, 98, 97,  # D0
    90, 90, 90, 90, 90, 90, 121, 79, 91, 91, 91, 91, 47, 47, 47, 47,  # E0
    96, 95, 96, 96, 96, 96, 96, 95, 96, 94, 94, 94, 94, 84, 97, 84,  # F0
]


@always_inline
def _glyph_index(code: UInt8) -> Int:
    """Place of a glyph in the tables, or -1 for a control code."""
    if code < 32 or (code > 126 and code < 160):
        return -1
    return Int(code) - (32 if code < 127 else 65)


@always_inline
def hud_glyph_bits(code: UInt8) -> UInt64:
    """The 35 bits of a glyph, row by row from the top left. No bits for a control code."""
    var index = _glyph_index(code)
    return global_constant[_GLYPHS]()[index] if index >= 0 else 0


@always_inline
def hud_glyph_advance(code: UInt8) -> Float32:
    """Distance to the next glyph in font pixels. 0 for a control code."""
    var index = _glyph_index(code)
    return Float32(global_constant[_ADVANCES]()[index]) / 16.0 if index >= 0 else Float32(0.0)
