"""Transient inspector input. Never serialized with the scene."""

from std.utils import StaticTuple
from ui.ui import UiColorPickerState, UiScrollState


def numeric_error_id(cid: Int, index: Int) -> UInt64:
    """The inspector owner scopes the entity. Reserve zero for no warning."""
    return (UInt64(cid + 1) << 32) | UInt64(index)


struct InspectorInput(Copyable, Movable):
    var search: StaticTuple[UInt8, 48]
    var length: Int32
    var filtering: Bool
    var changed_only: Bool
    var text_owner: UInt64
    var modified: Bool
    var error_id: UInt64
    var collapsed: StaticTuple[UInt64, 4]
    var picker: UiColorPickerState
    var color_target: UInt32
    var color_draft: UInt32
    var color_revision: UInt64
    var color_entity: UInt64
    var invalid_hex: Bool
    var role: StaticTuple[UInt8, 32]
    var role_length: Int32
    var role_open: Bool  # The user asked for the roles of an object that has none.
    var add_scroll: UiScrollState  # Of the list that + Components opens.
    var cue: StaticTuple[UInt8, 32]  # Name for the next custom cue.
    var cue_length: Int32

    def __init__(out self):
        self.search = StaticTuple[UInt8, 48](fill=0)
        self.length = 0
        self.filtering = False
        self.changed_only = False
        self.text_owner = 0
        self.modified = False
        self.error_id = 0
        self.collapsed = StaticTuple[UInt64, 4](fill=0)
        self.picker = UiColorPickerState()
        self.color_target = 0
        self.color_draft = 0
        self.color_revision = 0
        self.color_entity = 0
        self.invalid_hex = False
        self.role = StaticTuple[UInt8, 32](fill=0)
        self.role_length = 0
        self.role_open = False
        self.add_scroll = UiScrollState.init()
        self.cue = StaticTuple[UInt8, 32](fill=0)
        self.cue_length = 0

    def accept_numeric(mut self, cid: Int, first: Int = -1, count: Int = 1):
        """Dismiss only the warning covered by this field, triplet or section write."""
        if self.error_id >> 32 != UInt64(cid + 1):
            return
        var index = Int(UInt32(self.error_id))
        if first < 0 or first <= index < first + count:
            self.error_id = 0

    def accept_transform(mut self, axes: UInt8, scale: Bool, yaw: Bool):
        for i in range(3):
            if (axes & (UInt8(1) << UInt8(i))) != 0:
                self.accept_numeric(0, i)
        if scale:
            self.accept_numeric(3, 0, 3)
        if yaw:
            self.accept_numeric(3, 3)
