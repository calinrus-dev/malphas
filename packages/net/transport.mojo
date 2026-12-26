"""Packet headers with selective acknowledgements, and the state of the link between two peers.

The caller moves the bytes and brings the clock. Packets can be lost, repeated or out of order. The link sends and
resends nothing by itself. It tells new packets from copies and reports which of its own packets arrived.

    connect(session, now_ms) on one side or on both
    receive(header, now_ms) for each packet, and answer a fresh `disconnect` with an `ack`
    in each tick, poll_timeout(now_ms, timeout_ms) and send the control_kind(), or data once connected

Unlike frames, packet numbers wrap, and RFC 1982 defines which of two is newer.
"""

from .bitstream import BitReader, BitWriter, NetStatus

comptime _PROTOCOL_TAG: UInt32 = 0x014E4C4D  # "MLN" and a last byte to raise when the bits of a packet change.


enum PacketKind(TrivialRegisterPassable, Equatable):
    case connect  # From a side that asks for the session.
    case connect_ack  # From a side that only accepts it.
    case input
    case snapshot
    case ack  # Nothing but the header, which acknowledges packets and keeps the link alive.
    case ping
    case pong
    case disconnect

    def _code(self) -> UInt32:
        match self:
            case .connect: return 0
            case .connect_ack: return 1
            case .input: return 2
            case .snapshot: return 3
            case .ack: return 4
            case .ping: return 5
            case .pong: return 6
            case .disconnect: return 7

    @staticmethod
    def _from_code(code: UInt32) -> Optional[Self]:
        match code:
            case 0: return PacketKind.connect
            case 1: return PacketKind.connect_ack
            case 2: return PacketKind.input
            case 3: return PacketKind.snapshot
            case 4: return PacketKind.ack
            case 5: return PacketKind.ping
            case 6: return PacketKind.pong
            case 7: return PacketKind.disconnect
            case _: return None


enum DisconnectReason(TrivialRegisterPassable, Equatable):
    case requested
    case timeout  # Nothing fresh arrived for too long.
    case refused  # The peer takes no more sessions.
    case protocol_mismatch  # The peers run different builds of the game.
    case peer_error  # The peer broke the rules of the game, or its state diverged.

    def _code(self) -> UInt32:
        match self:
            case .requested: return 0
            case .timeout: return 1
            case .refused: return 2
            case .protocol_mismatch: return 3
            case .peer_error: return 4

    @staticmethod
    def _from_code(code: UInt32) -> Optional[Self]:
        match code:
            case 0: return DisconnectReason.requested
            case 1: return DisconnectReason.timeout
            case 2: return DisconnectReason.refused
            case 3: return DisconnectReason.protocol_mismatch
            case 4: return DisconnectReason.peer_error
            case _: return None


enum LinkState(TrivialRegisterPassable, Equatable):
    case disconnected
    case connecting  # Until the peer acknowledges a packet of this session.
    case connected
    case disconnecting  # Until the peer acknowledges a `disconnect` or sends its own.


enum PacketResult(TrivialRegisterPassable, Equatable):
    case fresh
    case duplicate  # Already received.
    case stale  # More than 32 packets behind the newest one, so it can be a copy.
    case wrong_session  # Of another or an ended session, or acknowledges a packet that this one never sent.


def _seq_newer(a: UInt32, b: UInt32) -> Bool:
    """Whether `a` lies less than half the range of numbers ahead of `b`."""
    return a != b and a - b < 1 << 31


struct PacketSet(Boolable, Equatable, TrivialRegisterPassable):
    """Some of the 64 packets up to `newest`. Bit `i` stands for packet `newest - i`."""

    var newest: UInt32
    var bits: UInt64

    def __init__(out self, newest: UInt32 = 0, bits: UInt64 = 0):
        self.newest = newest
        self.bits = bits

    def __bool__(self) -> Bool:
        return self.bits != 0

    def __contains__(self, sequence: UInt32) -> Bool:
        var age = UInt64(self.newest - sequence)
        return age < 64 and (self.bits >> age) & 1 != 0

    def _bits_from(self, newest: UInt32) -> UInt64:
        """The bits counted from `newest`, which is not older than `self.newest`."""
        var distance = UInt64(newest - self.newest)
        return self.bits << distance if distance < 64 else 0

    def _add[window: Int](mut self, other: Self) -> Self:
        """Adds the packets of `other`, which has some, and returns the new ones. Keeps only the last `window`."""
        comptime kept = ~UInt64(0) >> UInt64(64 - window)
        var newest = self.newest
        if not self or _seq_newer(other.newest, newest):
            newest = other.newest
        var known = self._bits_from(newest) & kept
        var added = other._bits_from(newest) & kept & ~known
        self = Self(newest, known | added)
        return Self(newest, added)


@fieldwise_init
struct PacketHeader(Equatable, ImplicitlyCopyable, Movable):
    """What precedes the payload of each packet."""

    var kind: PacketKind
    var session: UInt32
    var sequence: UInt32
    var ack: Optional[UInt32]  # The newest packet that the sender has received, or None before the first.
    var ack_bits: UInt32  # Bit `i` is set if the sender also has packet `ack - 1 - i`.
    var reason: Optional[DisconnectReason]  # Travels only in a `disconnect`.

    def _acks(self) -> PacketSet:
        if not self.ack:
            return PacketSet()
        return PacketSet(self.ack.value(), UInt64(self.ack_bits) << 1 | 1)


def write_packet_header(mut w: BitWriter, header: PacketHeader):
    """Writes 101 bits, or 165 with an acknowledgement, and 3 for the reason. The payload follows in the same writer."""
    w.write_bits[32](_PROTOCOL_TAG)
    w.write_bits[4](header.kind._code())
    w.write_bits[32](header.session)
    w.write_bits[32](header.sequence)
    w.write_bool(Bool(header.ack))
    if header.ack:
        w.write_bits[32](header.ack.value())
        w.write_bits[32](header.ack_bits)
    if header.kind == PacketKind.disconnect:
        w.write_bits[3](header.reason.or_else(DisconnectReason.requested)._code())


def read_packet_header(mut r: BitReader) -> Optional[PacketHeader]:
    """Returns the header, or None with the reason in `r.status`. The payload follows in the same reader."""
    guard r.read_bits[32]() == _PROTOCOL_TAG else:
        r.fail(NetStatus.malformed)
        return None
    guard case .some(kind) = PacketKind._from_code(r.read_bits[4]()) else:
        r.fail(NetStatus.malformed)
        return None
    var header = PacketHeader(kind, r.read_bits[32](), r.read_bits[32](), None, 0, None)
    if r.read_bool():
        header.ack = r.read_bits[32]()
        header.ack_bits = r.read_bits[32]()
    if kind == PacketKind.disconnect:
        header.reason = DisconnectReason._from_code(r.read_bits[3]())
        if not header.reason:
            r.fail(NetStatus.malformed)
    if r.status != NetStatus.ok:
        return None
    return header


@fieldwise_init
struct PacketReceipt(TrivialRegisterPassable):
    """What a packet that arrived means for the link."""

    var result: PacketResult
    var acked: PacketSet  # The packets of this side that the peer acknowledges for the first time.


struct NetLink(Movable):
    """One end of a link between two peers. A server has one for each client."""

    var state: LinkState
    var reason: Optional[DisconnectReason]  # Why the last session ended.
    var session: UInt32  # The open one or the last.
    var sequence: UInt32  # Of the next packet. It goes on from one session to the next.
    var _is_opener: Bool  # Whether this side asked for the session, and not only the peer.
    var _ended: Optional[UInt32]  # The last session to end after the peer had joined it.
    var _sent: UInt64  # Packets of this session.
    var _closing: UInt32  # The number of the first `disconnect`.
    var _received: PacketSet
    var _acked: PacketSet
    var _heard_ms: UInt64

    def __init__(out self):
        self.state = LinkState.disconnected
        self.reason = None
        self.session = 0
        self.sequence = 0
        self._is_opener = False
        self._ended = None
        self._sent = 0
        self._closing = 0
        self._received = PacketSet()
        self._acked = PacketSet()
        self._heard_ms = 0

    def connect(mut self, session: UInt32, now_ms: UInt64) -> Bool:
        """Asks the peer for a session. The id must be new to both, such as a random number.

        Returns False if this side has already asked for one, and while a session is open or closing.
        """
        if self.state != LinkState.disconnected and (self.state != LinkState.connecting or self._is_opener):
            return False
        self._open(session, now_ms)
        self._is_opener = True
        return True

    def disconnect(mut self, reason: DisconnectReason):
        """Starts to close the session. It ends when the peer answers or times out."""
        if self._is_open():
            self.state = LinkState.disconnecting
            self.reason = reason
            self._closing = self.sequence

    def reset(mut self):
        """Drops the session at once. The peer notices only when it times out."""
        self._end(None)
        self.reason = None

    def poll_timeout(mut self, now_ms: UInt64, timeout_ms: UInt64) -> Bool:
        """Ends the session if nothing fresh has arrived for `timeout_ms`, and returns whether it did.

        `now_ms` is a clock that does not decrease during a session, the same one as in `connect` and `receive`.
        """
        if self.state == LinkState.disconnected or now_ms - self._heard_ms < timeout_ms:
            return False
        self._end(DisconnectReason.timeout)
        return True

    def control_kind(self) -> Optional[PacketKind]:
        """What to send in each tick to open or close the session, or None if neither is under way."""
        match self.state:
            case .connecting: return PacketKind.connect if self._is_opener else PacketKind.connect_ack
            case .disconnecting: return PacketKind.disconnect
            case _: return None

    def next_header(mut self, kind: PacketKind) -> PacketHeader:
        """The header of the next packet to send. A number that is not sent counts as a lost packet."""
        var header = PacketHeader(kind, self.session, self.sequence, None, 0, None)
        if self._received:
            header.ack = self._received.newest
            header.ack_bits = UInt32(self._received.bits >> 1)
        if kind == PacketKind.disconnect:
            header.reason = self.reason
        self.sequence += 1
        self._sent += 1
        return header

    def receive(mut self, header: PacketHeader, now_ms: UInt64) -> PacketReceipt:
        """Takes the header of a packet that arrived. Only the payload of a `fresh` one counts.

        Except for `connect` and the last `ack` and `disconnect`, packets are fresh only while the link is connected.
        """
        var acks = header._acks()
        if header.kind == PacketKind.connect and self._opens(header.session):
            self._open(header.session, now_ms)
            acks = PacketSet()  # They are of packets from before.
        elif header.session != self.session or not self._expects(header.kind, acks):
            return PacketReceipt(PacketResult.wrong_session, PacketSet())
        # No header could acknowledge a packet further back than `ack_bits` reaches.
        if not self._received._add[33](PacketSet(header.sequence, 1)):
            var is_copy = header.sequence in self._received
            return PacketReceipt(PacketResult.duplicate if is_copy else PacketResult.stale, PacketSet())
        self._heard_ms = now_ms
        var acked = PacketSet()
        if header.kind == PacketKind.disconnect:
            self._end(header.reason)
        elif acks:
            if self.state == LinkState.connecting:
                self.state = LinkState.connected
            elif self.state == LinkState.disconnecting:
                self._end(None)
            # Wider than what a header holds, because an older one can arrive after a newer one.
            acked = self._acked._add[64](acks)
        return PacketReceipt(PacketResult.fresh, acked)

    def _is_open(self) -> Bool:
        return self.state == LinkState.connecting or self.state == LinkState.connected

    def _open(mut self, session: UInt32, now_ms: UInt64):
        self.state = LinkState.connecting
        self.reason = None
        self.session = session
        self._sent = 0
        self._received = PacketSet()
        self._acked = PacketSet(self.sequence - 1, UInt64.max)  # Packets from before are no news.
        self._heard_ms = now_ms

    def _end(mut self, reason: Optional[DisconnectReason]):
        self.state = LinkState.disconnected
        self._is_opener = False
        if self._received:
            self._ended = self.session
        if not self.reason:  # Else this side closed the session first.
            self.reason = reason

    def _opens(self, session: UInt32) -> Bool:
        """Whether a `connect` from the peer starts `session` here."""
        if session == self._ended:  # It comes late.
            return False
        if self.state == LinkState.connecting:
            # If both sides ask, the higher id wins. A side that did not ask follows the peer to its latest id.
            return session > self.session if self._is_opener else session != self.session
        return self.state == LinkState.disconnected

    def _expects(self, kind: PacketKind, acks: PacketSet) -> Bool:
        """Whether a packet of this session still counts."""
        if kind == PacketKind.disconnect:  # Also after the end, because the answer to the first one can get lost.
            return True
        if not acks:
            return kind == PacketKind.connect and self._is_open()
        if self.state == LinkState.disconnecting and (kind != PacketKind.ack or _seq_newer(self._closing, acks.newest)):
            return False
        return self.state != LinkState.disconnected and UInt64(self.sequence - 1 - acks.newest) < self._sent
