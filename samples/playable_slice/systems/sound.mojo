"""Recorded sounds of the slice: a theme that loops, a siren while the drone chases and a key that mutes everything."""

from audio import AudioBus
from ecs import World
from input import InputActionMap
from sim_runtime import ClipPlay, sim_play_clip, sim_play_music, sim_set_bus_gain, sim_set_bus_mute, sim_stop_clip

# From build_sounds.py.
comptime THEME: StaticString = "assets/theme.wav"
comptime SIREN: StaticString = "assets/siren.wav"
comptime THEME_GAIN: Float32 = 0.35
comptime SIREN_GAIN: Float32 = 0.25
comptime DUCKED: Float32 = 0.3  # Gain of the music bus during a chase.
comptime DUCK_MS: Float32 = 250.0


struct SliceSound(Copyable, Movable):
    """What plays now. It is part of `SlicePlayer`, so a restart clears it."""

    var theme: ClipPlay
    var siren: ClipPlay
    var chased: Bool
    var muted: Bool
    var mute_held: Bool

    def __init__(out self):
        self.theme = ClipPlay.NONE
        self.siren = ClipPlay.NONE
        self.chased = False
        self.muted = False
        self.mute_held = False

    def tick(mut self, mut world: World, keys: InputActionMap, chased: Bool):
        """Keeps the theme on, and turns it down under the siren of a chase. Prints a line at each change. M mutes."""
        var theme = sim_play_music(world, THEME, THEME_GAIN)
        if theme.number != self.theme.number:
            print("CUE theme", flush=True)
        self.theme = theme

        if chased and not self.chased:
            self.siren = sim_play_clip(world, SIREN, SIREN_GAIN, looping=True)
            _ = sim_set_bus_gain(world, AudioBus.music, DUCKED, DUCK_MS)
            print("CUE siren", flush=True)
        elif self.chased and not chased:
            _ = sim_stop_clip(world, self.siren, DUCK_MS)
            _ = sim_set_bus_gain(world, AudioBus.music, 1.0, DUCK_MS)
            print("CUE calm", flush=True)
        self.chased = chased

        var mute = keys.is_key_down(UInt32(ord("M")))
        if mute and not self.mute_held:
            self.muted = not self.muted
            _ = sim_set_bus_mute(world, AudioBus.master, self.muted)
        self.mute_held = mute
