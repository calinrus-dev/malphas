"""Tweens of the slice: the beacons bob and pulse, shrink away when collected, and the HUD flashes."""

from tween import Ease, REPEAT_FOREVER, TweenDesc, TweenHandle, TweenPool

comptime MOTION_RESOURCE_HASH: UInt64 = 0x534C4943454D4F56  # "SLICEMOV"
comptime BEACONS: Int = 3
comptime BOB: Float32 = 0.1
comptime PULSE: Float32 = 1.25  # Largest size of a beacon, relative to the scene.
comptime FLASH_TIME: Float32 = 1.2


@fieldwise_init
struct BeaconPose(TrivialRegisterPassable):
    """Offset from the authored height and size relative to the scene. A size of 0 means that the beacon is gone."""

    var lift: Float32
    var size: Float32


struct SliceMotion(Movable):
    """It is a resource of the world, so a restart clears it."""

    var pool: TweenPool[16]
    var bob: Array[TweenHandle, BEACONS]
    var size: Array[TweenHandle, BEACONS]
    var leaving: Array[Bool, BEACONS]
    var score_flash: TweenHandle
    var respawn_flash: TweenHandle

    def __init__(out self):
        self.pool = TweenPool[16]()
        self.bob = Array[TweenHandle, BEACONS](fill=TweenHandle.INVALID)
        self.size = Array[TweenHandle, BEACONS](fill=TweenHandle.INVALID)
        self.leaving = Array[Bool, BEACONS](fill=False)
        self.score_flash = TweenHandle.INVALID
        self.respawn_flash = TweenHandle.INVALID
        for i in range(BEACONS):
            var delay = Float32(i) * 0.4
            self.bob[i] = self.pool.play(TweenDesc(
                -BOB, BOB, 1.2, ease=Ease.SINE_IN_OUT, delay_s=delay, repeat_count=REPEAT_FOREVER, ping_pong=True
            ))
            self.size[i] = self.pool.play(TweenDesc(
                1.0, PULSE, 0.8, ease=Ease.SINE_IN_OUT, delay_s=delay, repeat_count=REPEAT_FOREVER, ping_pong=True
            ))

    def collect(mut self, beacon: Int):
        """Starts the exit of a beacon from the size it has now. `BACK_IN` swells it before it shrinks."""
        if self.leaving[beacon]:
            return
        self.leaving[beacon] = True
        var size = self.pool.value(self.size[beacon]).or_else(1.0)
        _ = self.pool.cancel(self.size[beacon])
        self.size[beacon] = self.pool.play(TweenDesc(size, 0.0, 0.35, ease=Ease.BACK_IN))
        self.score_flash = self._flash(self.score_flash)

    def respawn(mut self):
        self.respawn_flash = self._flash(self.respawn_flash)

    def beacon(self, index: Int) -> BeaconPose:
        return BeaconPose(
            self.pool.value(self.bob[index]).or_else(0.0), max(self.pool.value(self.size[index]).or_else(0.0), 0.0)
        )

    def flash(self, handle: TweenHandle) -> Float32:
        """From 1 down to 0 after the event."""
        return self.pool.value(handle).or_else(0.0)

    def _flash(mut self, running: TweenHandle) -> TweenHandle:
        _ = self.pool.cancel(running)
        return self.pool.play(TweenDesc(1.0, 0.0, FLASH_TIME, ease=Ease.QUAD_IN))
