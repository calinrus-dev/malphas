"""Rebuild assets/theme.wav and assets/siren.wav, two loops of triangle waves at 8 kHz."""

from pathlib import Path
import struct
import wave

ASSETS = Path(__file__).resolve().parent / "assets"
RATE = 8000
# Periods in samples. They divide 720 and 1440, so every note ends with a whole cycle and nothing clicks.
THEME = (60, 48, 40, 48, 72, 60, 48, 60, 60, 40, 48, 40, 72, 48, 60, 48)
PLUCK = ((7200, 720), (3600, 1440))  # Peak and length in samples of the two parts of a note.
SIREN = (20, 16)


def tone(period: int, peak: int, samples: int) -> list[int]:
    quarter = period // 4
    rise = [peak // quarter * i for i in range(quarter + 1)]
    half = rise + rise[-2:0:-1]
    return (half + [-s for s in half]) * (samples // period)


def loops() -> dict[str, list[int]]:
    return {
        "theme.wav": [s for period in THEME for peak, samples in PLUCK for s in tone(period, peak, samples)],
        "siren.wav": [s for period in SIREN for s in tone(period, 7200, 3200)],
    }


def main() -> None:
    ASSETS.mkdir(exist_ok=True)
    for name, samples in loops().items():
        with wave.open(str(ASSETS / name), "wb") as out:
            out.setparams((1, 2, RATE, len(samples), "NONE", ""))
            out.writeframes(struct.pack(f"<{len(samples)}h", *samples))


if __name__ == "__main__":
    main()
