"""Input prediction, misprediction detection and rollback for peers that simulate the same frames.

The caller owns the game state and saves the one at the start of frame `f` in slot `f & (capacity - 1)` of its own ring.
It also keeps the local inputs that a peer has not acknowledged, which can be older than the ring.

    take_rollback() -> n: if n > 0, restore the state of `current_frame`. Run n frames and then the new one
    begin_frame() -> None: wait for the peers. Otherwise save the state and simulate with these inputs
    end_frame(checksum of the new state)

`add_input` can run at any point, also between `begin_frame` and `end_frame`. An input that contradicts the prediction
in use makes the next `take_rollback` run that frame again.
"""


enum InputResult(TrivialRegisterPassable, Equatable):
    case accepted
    case duplicate  # Already received. Resent inputs are normal.
    case conflict  # Another value was received for this frame. The first one stays.
    case too_far_ahead  # Outside the ring. The sender must send it again later.
    case unknown_player


enum ChecksumResult(TrivialRegisterPassable, Equatable):
    case equal
    case desync
    case not_confirmed  # Some input of the frame is still a prediction.
    case expired  # The ring no longer holds the frame.


struct RollbackSession[Input: Defaultable & Equatable & TrivialRegisterPassable, players: Int, capacity: Int](Movable):
    """Inline ring of `capacity` frames from the newest confirmed one, so any input that can roll back has a slot."""

    var current_frame: Int  # The next frame to simulate.
    var _simulating: Bool  # From `begin_frame` to `end_frame`, while the inputs of `current_frame` are in use.
    var _inputs: Array[Self.Input, Self.players * Self.capacity]
    var _received: Array[Int, Self.players * Self.capacity]  # The frame whose input arrived in this slot.
    var _received_through: Array[Int, Self.players]
    var _rollback_frame: Int  # The first mispredicted frame, or Int.max.
    var _checksums: Array[UInt64, Self.capacity]
    var _checksum_frames: Array[Int, Self.capacity]

    def __init__(out self):
        comptime assert Self.capacity > 1 and Self.capacity & (Self.capacity - 1) == 0, "capacity must be a power of two"
        self.current_frame = 0
        self._simulating = False
        self._inputs = Array[Self.Input, Self.players * Self.capacity](fill=Self.Input())
        self._received = Array[Int, Self.players * Self.capacity](fill=-1)
        self._received_through = Array[Int, Self.players](fill=-1)
        self._rollback_frame = Int.max
        self._checksums = Array[UInt64, Self.capacity](fill=0)
        self._checksum_frames = Array[Int, Self.capacity](fill=-1)

    @staticmethod
    def _slot(player: Int, frame: Int) -> Int:
        return player * Self.capacity + (frame & (Self.capacity - 1))

    def received_through(self, player: Int) -> Int:
        """The last frame with no missing input before it, or -1. Send it to `player` as the acknowledgement."""
        if player < 0 or player >= Self.players:
            return -1
        return self._received_through[player]

    def confirmed_frame(self) -> Int:
        """The last frame simulated with the real input of every player, or -1. It never rolls back."""
        var frame = min(self.current_frame, self._rollback_frame) - 1
        for p in range(Self.players):
            frame = min(frame, self._received_through[p])
        return frame

    def add_input(mut self, player: Int, frame: Int, input: Self.Input) -> InputResult:
        """Stores a local or remote input. Inputs can arrive early, late, repeated and in any order."""
        if player < 0 or player >= Self.players:
            return InputResult.unknown_player
        var confirmed = self.confirmed_frame()
        if frame < confirmed or frame < 0:
            return InputResult.duplicate
        if frame - max(confirmed, 0) >= Self.capacity:
            return InputResult.too_far_ahead
        var slot = Self._slot(player, frame)
        var differs = self._inputs[slot] != input
        if self._received[slot] == frame:
            return InputResult.conflict if differs else InputResult.duplicate
        if differs and frame < self.current_frame + Int(self._simulating):
            self._rollback_frame = min(self._rollback_frame, frame)
        self._inputs[slot] = input
        self._received[slot] = frame
        var through = self._received_through[player]
        while self._received[Self._slot(player, through + 1)] == through + 1:
            through += 1
        self._received_through[player] = through
        return InputResult.accepted

    def take_rollback(mut self) -> Int:
        """Rewinds `current_frame` to the first mispredicted frame and returns how many to simulate again, or 0."""
        var replay_count = self.current_frame - self._rollback_frame
        if replay_count <= 0:  # The frame in progress is not over yet, so its misprediction stays noted.
            return 0
        self.current_frame -= replay_count
        self._rollback_frame = Int.max
        self._simulating = False
        return replay_count

    def begin_frame(mut self) -> Optional[Array[Self.Input, Self.players]]:
        """Returns the inputs of `current_frame`, or None if the ring is full. A missing input repeats the last one."""
        var frame = self.current_frame
        if frame - max(self.confirmed_frame(), 0) >= Self.capacity:
            return None
        var inputs = Array[Self.Input, Self.players](fill=Self.Input())
        for p in range(Self.players):
            var slot = Self._slot(p, frame)
            if self._received[slot] != frame:
                self._inputs[slot] = self._inputs[Self._slot(p, frame - 1)] if frame > 0 else Self.Input()
            inputs[p] = self._inputs[slot]
        self._simulating = True
        return inputs^

    def end_frame(mut self, checksum: UInt64):
        """Records the checksum of the state after `current_frame` and moves to the next frame."""
        var slot = self.current_frame & (Self.capacity - 1)
        self._checksums[slot] = checksum
        self._checksum_frames[slot] = self.current_frame
        self.current_frame += 1
        self._simulating = False

    def compare_checksum(self, frame: Int, checksum: UInt64) -> ChecksumResult:
        """Compares the state after a confirmed frame with the checksum that a peer sent for it."""
        if frame > self.confirmed_frame():
            return ChecksumResult.not_confirmed
        var slot = frame & (Self.capacity - 1)
        if frame < 0 or self._checksum_frames[slot] != frame:
            return ChecksumResult.expired
        return ChecksumResult.equal if self._checksums[slot] == checksum else ChecksumResult.desync
