"""Standalone Malphas Spatial Audio & Foley Package (`malphas_audio_spatial`, depends only on `math`).

Quick-start (no heap; the mixer lives wherever its owner puts it):
    from audio_spatial import FoleyKind, Listener3D, SpatialEmitter, SpatialMixer
    var mixer = SpatialMixer(48000)
    _ = mixer.set_listener(Listener3D(camera_position, camera_rotation, camera_velocity))
    _ = mixer.play(FoleyKind.footstep, SpatialEmitter(foot_position), 0.6, step_index)
    _ = mixer.render(block)  # Interleaved stereo Float32, 128 frames in a 256-sample Span
"""

from .dsp import SOFT_CLIP_CEILING, BiquadTile, OnePoleTile, exp2_lanes, log2_lanes, soft_clip
from .foley import FOLEY_CONTROL_FRAMES, FoleyKind, FoleyPatch, FoleyTile
from .mixer import MAX_VOICES, SpatialMixer, VoiceHandle
from .spatial import (
    MAX_ITD_S, SPEED_OF_SOUND, DistanceRolloff, EmitterLanes, Listener3D, RolloffModel, SpatialCues, SpatialEmitter,
    doppler_pitch, spatialize,
)
