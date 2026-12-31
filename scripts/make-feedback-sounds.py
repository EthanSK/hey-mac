#!/usr/bin/env python3
"""Reproduce Hey Mac's short original cues. No speech synthesis or playback.

Usage: make-feedback-sounds.py [output-directory]   (default: Resources/Sounds)
FeedbackSounds.swift maps each command to a cue. The seven original chimes below are
unchanged. For the rest, the instrument says what is affected and the gesture says what happens:

  Voice call     two-note sine chimes; the combined Chat cues use both channels' notes at once
  Video          retro square      pause bars, press play, counted rewinds, an on-screen level bar
  Music          plucked string    strum, choke, skip, growing plucks
  Windows, apps  slides and tiles  left falls low, right rises high, top flies up, bottom bounces
  Devices        a plug clicks in halfway through, between the old sound and the new one
  Agent Flow     nasal tape deck   its button clunk starts or ends every cue
  Lights         glass             "on" cues finish with glass, "off" cues start with it and close
  Notifications  quiet except for the rising send sound at normal command level

Opposites mirror each other. Before adding a cue, check that no other cue shares both its rhythm and
its instrument: different pitches alone are hard to learn. Most sounds mark the start of a command. Rewind waits for a measured result.
"""
import math
from pathlib import Path
import random
import struct
import sys
import wave

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / "Resources" / "Sounds"
root.mkdir(parents=True, exist_ok=True)
rate = 44100
for name, notes in [("Wake", (659.25, 987.77)), ("Ended", (659.25, 439.99)),
                    ("MicrophoneDetected", (784.0,)),
                    ("MicrophoneMuted", (523.25, 349.23)),
                    ("MicrophoneUnmuted", (349.23, 523.25)),
                    ("SpeakersMuted", (440.0, 293.66)),
                    ("SpeakersUnmuted", (293.66, 440.0))]:
    values = []
    for index in range(int(rate * 0.36)):
        t = index / rate
        value = 0.0
        for offset, frequency in zip((0.0, 0.105), notes):
            age = t - offset
            if age >= 0:
                envelope = min(1, age / 0.008) * math.exp(-age * 18)
                value += 0.22 * envelope * (math.sin(2 * math.pi * frequency * age) + 0.15 * math.sin(2 * math.pi * frequency * 2 * age))
        # A short tail fade keeps the end click-free.
        value *= min(1, (0.36 - t) / 0.025)
        values.append(struct.pack('<h', round(max(-1, min(1, value)) * 32767)))
    with wave.open(str(root / f"{name}.wav"), 'wb') as out:
        out.setparams((1, 2, rate, 0, 'NONE', 'not compressed'))
        out.writeframes(b''.join(values))

# Command cues ---------------------------------------------------------------------------------
SQUAREISH = ((1, 1.0), (3, 0.3), (5, 0.12))  # Soft retro square: video.
WOOD = ((1, 1.0), (2.76, 0.45), (5.4, 0.15))  # Inharmonic knock: switching.
SPRING = ((1, 1.0), (2, 0.35), (3, 0.1))     # Springy: opening.
SWEEP = ((1, 1.0), (2, 0.2))                 # Smooth glide: zoom.
BUBBLE = ((1, 1.0), (1.5, 0.24))             # Hollow bubble: alternate speaker silence.
PURE = ((1, 1.0), (2, 0.12))                 # Whistles, pops and soft falls.

# Struck instruments for strike(): (ratio, level, damping), so bright partials can die first.
RETRO = ((1, 1.0, 1), (3, 0.3, 1), (5, 0.12, 1))                      # SQUAREISH as separate notes.
STRING = ((1, 1.0, 1), (2, 0.55, 1.5), (3, 0.38, 2.1), (4, 0.25, 2.8), (5, 0.17, 3.6), (6, 0.1, 4.5))
GLASS = ((1, 1.0, 1), (2.32, 0.35, 1.7), (4.25, 0.16, 2.8))
CLAY = ((1, 1.0, 1), (1.51, 0.45, 1.8), (2.38, 0.3, 2.6))             # A dry tile landing.
MELLOW = ((1, 1.0, 1), (2, 0.3, 1.5), (3, 0.12, 2))
FELT = ((1, 1.0, 1), (4, 0.1, 5))                                     # Quiet notification mallet.
DOORBELL = ((1, 1.0, 1), (0.5, 0.3, 0.7), (2, 0.3, 1.8), (3, 0.15, 2.6))


def loudness(samples):
    """Loudest 100 ms RMS, so short and long cues sit at the same level as the chimes."""
    window = int(rate * 0.1)
    return max(math.sqrt(sum(v * v for v in samples[start:start + window]) / window)
               for start in range(0, max(1, len(samples) - window + 1), window // 4))


with wave.open(str(root / "MicrophoneMuted.wav"), 'rb') as reference:
    data = reference.readframes(reference.getnframes())
target = loudness([v / 32767 for v in struct.unpack(f'<{len(data) // 2}h', data)])


def voice(duration, frequency, partials, envelope):
    """frequency(t) and envelope(t) shape one voice; phase is accumulated so glides stay smooth."""
    phase, samples = 0.0, []
    for index in range(int(rate * duration)):
        t = index / rate
        phase += frequency(t) / rate
        samples.append(envelope(t) * sum(level * math.sin(2 * math.pi * multiple * phase) for multiple, level in partials))
    return samples


def hits(duration, starts, frequencies, partials, decay, length):
    """Short separate notes, such as the two pause bars or a tick-tock."""
    samples = []
    for index in range(int(rate * duration)):
        t, value = index / rate, 0.0
        for start, frequency in zip(starts, frequencies):
            age = t - start
            if 0 <= age < length:
                shape = min(1, age / 0.002, (length - age) / 0.012) * math.exp(-age * decay)
                value += shape * sum(level * math.sin(2 * math.pi * frequency * multiple * age) for multiple, level in partials)
        samples.append(value)
    return samples


def steady(value):
    return lambda t: value


def glide(start, end, seconds, curve=1):
    """A path from start to end that then holds; a curve above 1 speeds up as it goes."""
    return lambda t: start * (end / start) ** (min(1, t / seconds) ** curve)


def arc(attack, hold, decay):
    """Rise over attack, stay up until hold, then fall away."""
    return lambda t: min(1, t / attack) * math.exp(-max(0.0, t - hold) * decay)


def strike(frequency, length, partials, decay):
    """One struck or plucked note. A length shorter than its ring damps it like a hand."""
    return [sum(level * math.exp(-index / rate * decay * damping) * math.sin(2 * math.pi * frequency * ratio * index / rate)
                for ratio, level, damping in partials) for index in range(int(rate * length))]


def run(partials, decay, *notes):
    """Struck notes, each (start, frequency, level, length), as parts for mix()."""
    return [(start, level, strike(frequency, length, partials, decay)) for start, frequency, level, length in notes]


def pop(frequency, length, bend, decay):
    """A bubble: the pitch bends by this factor over its length. Above 1 pops, below 1 gulps."""
    return voice(length, lambda t: frequency * bend ** (t / length), PURE, lambda t: math.exp(-t * decay))


def air(length, centre, width, envelope, seed):
    """Unit-level noise in a band that follows centre(t); width is a fraction of the centre.
    Each call owns a seeded generator, so every run writes the same bytes."""
    noise, samples, last, older = random.Random(seed), [], 0.0, 0.0
    for index in range(int(rate * length)):
        t = index / rate
        square = math.exp(-2 * math.pi * width * centre(t) / rate)
        turn = 2 * math.sqrt(square) * math.cos(2 * math.pi * centre(t) / rate)
        gain = math.sqrt(3 * (1 - square) * ((1 + square) ** 2 - turn * turn) / (1 + square))
        last, older = gain * (2 * noise.random() - 1) + turn * last - square * older, last
        samples.append(envelope(t) * last)
    return samples


def click(centre, decay, seed, length=0.06):
    """A dry mechanical contact: a key, latch, plug or button."""
    return air(length, steady(centre), 0.6, lambda t: math.exp(-t * decay), seed)


def reed(length, frequency, ratio, bite, envelope):
    """A frequency-modulated tone; bite(t) sets how nasal it is."""
    phase, samples = 0.0, []
    for index in range(int(rate * length)):
        t = index / rate
        phase += frequency(t) / rate
        samples.append(envelope(t) * math.sin(2 * math.pi * phase + bite(t) * math.sin(2 * math.pi * ratio * phase)))
    return samples


def vowel(length, pitch, mouth, envelope):
    """A wordless hum whose resonance opens or closes with mouth(t). It never forms speech."""
    phase, samples = 0.0, []
    for index in range(int(rate * length)):
        t = index / rate
        tone, centre = pitch(t), mouth(t)
        phase += tone / rate
        samples.append(envelope(t) * sum(
            (0.3 / multiple + math.exp(-((multiple * tone - centre) / 320) ** 2)
             + 0.35 * math.exp(-((multiple * tone - 2.4 * centre) / 400) ** 2)) * math.sin(2 * math.pi * multiple * phase)
            for multiple in range(1, 13)))
    return samples


def bloom(length, frequency, ratios, gap, envelope):
    """Overtones join one by one above a fixed root, so the tone opens without changing pitch."""
    samples = []
    for index in range(int(rate * length)):
        t = index / rate
        samples.append(envelope(t) * sum(
            min(1, max(0.0, t - gap * place) / 0.03) / (place + 1) ** 0.7 * math.sin(2 * math.pi * frequency * ratio * t)
            for place, ratio in enumerate(ratios)))
    return samples


def mix(duration, *parts):
    """Lay (start, level, samples) parts on one timeline, smoothing every part's own edges."""
    bed = [0.0] * int(rate * duration)
    for start, level, samples in parts:
        offset = int(rate * start)
        for index, value in enumerate(samples[:len(bed) - offset]):
            bed[offset + index] += level * value * min(1, index / (rate * 0.0015), (len(samples) - index) / (rate * 0.008))
    return bed


def write(name, samples, gain=1.0):
    duration = len(samples) / rate
    faded = [v * min(1, (i / rate) / 0.003, (duration - i / rate) / 0.02) for i, v in enumerate(samples)]
    scale = min(target / loudness(faded), 0.6 / max(abs(v) for v in faded)) * gain
    with wave.open(str(root / f"{name}.wav"), 'wb') as out:
        out.setparams((1, 2, rate, 0, 'NONE', 'not compressed'))
        out.writeframes(b''.join(struct.pack('<h', round(max(-1, min(1, v * scale)) * 32767)) for v in faded))


# Pause video: two identical blips, like the two bars of a pause symbol.
write("VideoPaused", hits(0.22, (0.0, 0.12), (587.33, 587.33), SQUAREISH, 6, 0.07))
# Play video: one retro note that bends up a fifth and holds, like pressing play.
write("VideoPlayed", voice(0.3, lambda t: 392.0 * 1.5 ** min(1, t / 0.08), SQUAREISH,
                           lambda t: math.exp(-max(0.0, t - 0.1) * 10)))
# Rewind by a spoken amount: a tape spooling backwards, wobbling as it slows.
write("Rewind", voice(0.38, lambda t: 1250 * 0.33 ** (t / 0.38) * (1 + 0.16 * math.sin(2 * math.pi * 24 * t)),
                      SQUAREISH, arc(0.006, 0, 3)))
# The fixed rewinds can be counted: five even steps back, or two quick runs of five for ten.
write("RewindFive", mix(0.36, *run(RETRO, 20, *(
    (0.07 * step, frequency, 1, 0.05) for step, frequency in enumerate((1174.66, 1046.5, 880, 783.99, 659.25))))))
write("RewindTen", mix(0.38, *run(RETRO, 20, *(
    (0.034 * (step % 5) + 0.2 * (step // 5), frequency, 1, 0.026) for step, frequency in enumerate(
        (1567.98, 1396.91, 1174.66, 1046.5, 932.33, 1174.66, 1046.5, 880, 783.99, 698.46))))))
# YouTube volume: one beeper pitch steps up and back down, like the bars of an on-screen level.
write("YouTubeVolume", mix(0.35, *run(RETRO, 0, *(
    (0.048 * step, 493.88, level, 0.042) for step, level in enumerate((0.15, 0.35, 0.65, 1, 0.65, 0.35, 0.15))))))

# Music phrases acknowledge a hardware toggle, not a confirmed playing/paused state.
# Play strums a chord and lets it ring. Pause hits the chord and chokes it with a muted thunk.
write("MusicPlay", mix(0.44, *run(STRING, 6, (0, 261.63, 0.8, 0.44), (0.025, 329.63, 0.8, 0.41), (0.05, 392, 0.9, 0.39),
                                  (0.075, 523.25, 0.9, 0.36), (0.1, 659.25, 1, 0.34))))
write("MusicPause", mix(0.2, *run(STRING, 4, *((0, frequency, 0.6, 0.085) for frequency in (261.63, 392, 523.25, 659.25))),
                        (0.1, 0.8, strike(196, 0.08, STRING, 40)), (0.1, 0.5, click(700, 90, 41))))
# Next track: a pluck, the needle zipping across, then a brighter pluck on the other side.
write("NextTrack", mix(0.33, *run(STRING, 22, (0, 440, 0.9, 0.1)),
                       (0.04, 0.6, air(0.09, glide(1500, 6000, 0.09), 0.35, lambda t: math.sin(math.pi * t / 0.09), 42)),
                       *run(STRING, 11, (0.13, 880, 0.8, 0.2), (0.13, 1108.73, 0.6, 0.2))))
# Spotify volume: the same string three times, each louder than the last.
write("SpotifyVolume", mix(0.44, *run(STRING, 13, (0, 440, 0.28, 0.1), (0.11, 440, 0.6, 0.1),
                                      (0.22, 440, 1, 0.22), (0.22, 659.25, 0.5, 0.22))))

# Switch app: a high-low wooden tick-tock, flipping from one app to another.
write("SwitchApp", hits(0.22, (0.0, 0.085), (1318.51, 987.77), WOOD, 50, 0.13))
# Open app: a springy boing that pops up and wobbles.
write("OpenApp", voice(0.4, lambda t: 392.0 * (0.6 + 0.4 * min(1, t / 0.03)) * (1 + 0.18 * math.exp(-t * 7) * math.sin(2 * math.pi * 15 * t)),
                       SPRING, lambda t: math.exp(-t * 6)))
# Zoom in / out: a smooth whoop sweeping up or down more than two octaves.
write("ZoomIn", voice(0.34, lambda t: 300.0 * 5 ** (t / 0.34), SWEEP, lambda t: math.sin(math.pi * t / 0.34) ** 0.7))
write("ZoomOut", voice(0.34, lambda t: 1500.0 / 5 ** (t / 0.34), SWEEP, lambda t: math.sin(math.pi * t / 0.34) ** 0.7))
# Silent is a bubble that drops, then jumps up and pops. Silence keeps its original chime.
write("Silent", voice(0.26, lambda t: (1050.0 / 4 ** (t / 0.085)) if t < 0.085 else (760.0 * 2 ** ((t - 0.085) / 0.175)),
                      BUBBLE, lambda t: math.exp(-10 * t)))

# Set zoom goes to an exact level: the zoom glide overshoots, hunts and locks, like a camera focusing.
write("SetZoom", mix(0.36, (0, 1, voice(0.36, lambda t: 880 * 2 ** (-0.9 * math.exp(-14 * t) * math.cos(2 * math.pi * 6.5 * t)),
                                        SWEEP, arc(0.01, 0.16, 16))),
                     (0.17, 0.45, strike(1760, 0.12, MELLOW, 30))))

# Quit: a door thuds shut, then its latch clicks.
write("QuitApp", mix(0.27, (0, 1, voice(0.2, glide(440, 196, 0.07), SPRING, lambda t: math.exp(-t * 15))),
                     (0, 0.6, click(900, 70, 43)), (0.17, 0.9, click(2600, 170, 44))))
# Minimise: sucked down faster and faster, then a small pip as it lands in the Dock.
write("MinimiseApp", mix(0.27, (0, 1, reed(0.15, glide(900, 240, 0.15, 1.5), 2, lambda t: 1.2 * (1 - t / 0.15), arc(0.006, 0.1, 10))),
                         (0.19, 0.6, strike(1567.98, 0.07, FELT, 35))))
# Full screen: one low root opens overtone by overtone until it fills the space.
write("FullScreenApp", bloom(0.44, 220, range(1, 9), 0.032, arc(0.01, 0.27, 11)))
# Magic Wand: switch clicks with rising/falling air bubbles, and a brief diagnostic scan.
write("WandPowerOn", mix(0.28, (0, 0.65, click(1500, 110, 131)), (0.035, 0.8, pop(520, 0.20, 1.7, 16))))
write("WandPowerOff", mix(0.28, (0, 0.8, pop(800, 0.20, 0.5, 15)), (0.16, 0.65, click(900, 110, 132))))
write("WandDebug", mix(0.27, (0, 0.8, click(1100, 90, 133)), (0.055, 0.65, click(1900, 70, 134)),
                       (0.125, 0.75, pop(1230, 0.125, 1.1, 24))))
# Start timer: three quick winds of a kitchen timer, then its bell answers.
write("StartTimer", mix(0.42, (0, 0.6, click(1500, 120, 61)), (0.06, 0.7, click(1800, 120, 62)), (0.12, 0.8, click(2150, 120, 63)),
                        (0.18, 1, strike(1318.51, 0.23, DOORBELL, 14))))
# Stop timer: the same bell, caught by a hand straight away.
write("StopTimer", mix(0.26, (0, 1, strike(1318.51, 0.08, DOORBELL, 26)), (0.075, 0.9, click(520, 80, 64)),
                       (0.1, 0.7, strike(329.63, 0.15, FELT, 24))))
# Stop named timer: two bells, and the second one is caught.
write("StopNamedTimer", mix(0.34, (0, 0.7, strike(987.77, 0.1, DOORBELL, 24)), (0.085, 1, strike(1318.51, 0.08, DOORBELL, 26)),
                            (0.16, 0.9, click(520, 80, 65)), (0.185, 0.7, strike(329.63, 0.15, FELT, 24))))


# Window sizes slide to an edge and land on a tile. Left falls to a low tile and right rises to a
# high one, like the ends of a piano. Top flies up and sticks. Bottom drops and bounces to rest.
def slide(start, end, seed):
    return air(0.135, glide(start, end, 0.135), 0.4, lambda t: 0.3 + 0.7 * t / 0.135, seed)


write("SnapLeft", mix(0.28, (0, 0.5, slide(3200, 900, 51)), (0.125, 0.5, click(1000, 130, 52)),
                      (0.125, 1, strike(392, 0.15, CLAY, 22))))
write("SnapRight", mix(0.28, (0, 0.5, slide(900, 3200, 53)), (0.125, 0.5, click(2600, 150, 54)),
                       (0.125, 1, strike(880, 0.15, CLAY, 22))))
write("SnapTop", mix(0.24, (0, 0.6, voice(0.1, glide(520, 2300, 0.1), PURE, steady(1))), (0.1, 0.3, click(3200, 170, 55)),
                     (0.1, 1, strike(1567.98, 0.13, CLAY, 24))))
write("SnapBottom", mix(0.38, (0, 0.5, click(800, 110, 56)), *run(
    CLAY, 30, (0, 329.63, 1, 0.1), (0.13, 329.63, 0.72, 0.07), (0.215, 329.63, 0.52, 0.05),
    (0.27, 329.63, 0.38, 0.04), (0.308, 329.63, 0.27, 0.03), (0.333, 329.63, 0.19, 0.03))))
# Full slides both ways at once and lands on four tiles together.
write("SnapFull", mix(0.42, (0, 0.35, slide(3200, 900, 57)), (0, 0.35, slide(900, 3200, 58)), (0.125, 0.5, click(1000, 110, 59)),
                      *run(CLAY, 11, *((0.125, frequency, 0.6, 0.29) for frequency in (261.63, 392, 587.33, 880)))))
# Codex width: two voices close in on each other for half, or stretch apart for wide.
write("CodexWidthHalf", mix(0.29, *((0, 0.7, voice(0.29, glide(start, end, 0.16), SPRING, arc(0.008, 0.17, 24)))
                                    for start, end in ((329.63, 523.25), (1046.5, 659.25))),
                            (0.165, 0.5, click(1300, 140, 60))))
write("CodexWide", mix(0.42, *((0, 0.7, voice(0.42, glide(start, end, 0.2), SPRING,
                                              lambda t: (0.35 + 0.65 * min(1, t / 0.2)) * math.exp(-max(0.0, t - 0.24) * 9)))
                               for start, end in ((523.25, 293.66), (659.25, 1318.51)))))

# Forward: a struck bar scoops up with a swish. Back is that exact sound played backwards, so it
# swells, falls and cuts off.
forward = mix(0.32, (0, 1, voice(0.32, glide(620, 930, 0.09), ((1, 1.0), (4, 0.2)), lambda t: math.exp(-t * 8))),
              (0, 0.3, air(0.3, glide(1500, 5000, 0.12), 0.4, lambda t: math.exp(-t * 9), 61)))
write("Forward", forward)
write("Back", forward[::-1])

# Show Voice hums an opening "ooh-ah". Show chat pops one large message bubble and a small answer.
# Show transcription types five uneven keys and rings the carriage bell.
write("ShowVoice", vowel(0.36, glide(208, 262, 0.3), glide(380, 1150, 0.16), arc(0.03, 0.2, 12)))
write("ShowChat", mix(0.24, (0, 1, pop(330, 0.1, 2.1, 12)), (0.125, 0.7, pop(820, 0.075, 1.6, 16))))
write("ShowTranscription", mix(0.43, *(
    (start, level, click(centre, 160, 62 + key, 0.03)) for key, (start, centre, level) in enumerate(
        ((0, 2600, 0.6), (0.048, 3100, 0.45), (0.085, 2400, 0.7), (0.15, 3300, 0.5), (0.192, 2700, 0.7)))),
    *run(CLAY, 90, *((start, 620, 0.4, 0.03) for start in (0, 0.048, 0.085, 0.15, 0.192))),
    *run(GLASS, 10, (0.245, 1864.66, 0.8, 0.185))))
# Chat speed: an engine whose pulse quickens as it revs up.
write("SetSpeed", reed(0.37, glide(246.94, 493.88, 0.37), 1, steady(1.5),
                       lambda t: (0.55 + 0.45 * t / 0.37) * (0.5 - 0.5 * math.cos(2 * math.pi * (10 * t + 42 * t * t)))))

# Combined Mute Chat / Unmute Chat sounds the microphone and speaker chimes' notes together. Mute
# cuts them off and drops a lid. Unmute pops the lid, then both voices rise and stay open.
write("ChatMuted", mix(0.28, *((0, 0.7, voice(0.105, steady(frequency), SWEEP, steady(1))) for frequency in (523.25, 440)),
                       (0.15, 1, click(450, 45, 67, 0.1)), (0.15, 0.9, strike(261.63, 0.12, FELT, 26))))
write("ChatUnmuted", mix(0.42, (0, 1, pop(262, 0.06, 2, 8)),
                         *((0.085, 0.7, voice(0.33, glide(start, end, 0.08), SWEEP, arc(0.015, 0.15, 9)))
                           for start, end in ((349.23, 523.25), (293.66, 440)))))

# Mac output volume: a knob ratchets round, each click louder, and settles on a full round tone.
write("OutputVolume", mix(0.43, *((0.036 * step, 0.35 + 0.12 * step, click(1500 + 180 * step, 200, 68 + step, 0.03)) for step in range(6)),
                          (0.215, 0.5, click(900, 110, 74)), (0.215, 1, strike(392, 0.215, MELLOW, 9))))


# Device switches put a plug between two sounds. Output hands one horn to another; input is a breath
# into the microphone, then a clear signal. The output cue covers every saved destination.
def plug(start):
    return [(start, 0.8, click(2400, 170, 75)), (start + 0.032, 1, click(1000, 100, 76))]


write("SpeakerOutput", mix(0.43, (0, 0.6, reed(0.13, steady(329.63), 1, steady(0.9), arc(0.015, 0.06, 12))), *plug(0.125),
                           (0.18, 1, reed(0.25, steady(493.88), 1, lambda t: 0.5 + 1.2 * math.exp(-t * 8), arc(0.025, 0.1, 9)))))
write("SwitchInput", mix(0.37, (0, 0.7, air(0.2, glide(700, 1700, 0.2), 0.5, lambda t: (t / 0.2) ** 1.3, 77)), *plug(0.2),
                         (0.25, 0.9, strike(880, 0.11, MELLOW, 20))))


# Agent Flow is a tape deck. Record presses the button, then holds a steady beep.
def clunk(start):
    return [(start, 0.9, click(650, 80, 78)), (start + 0.018, 0.5, click(2200, 180, 79))]


def deck(length, frequency, envelope):
    return reed(length, frequency, 3, steady(0.7), envelope)


write("AgentFlowRecording", mix(0.37, *clunk(0), (0.065, 1, deck(0.3, glide(523.25, 587.33, 0.03), arc(0.015, 0.21, 28)))))
# Stop lets the tape sag to a halt, then the button springs back.
write("AgentFlowStopped", mix(0.33, (0, 1, deck(0.25, lambda t: 587.33 * (1 - 0.7 * (t / 0.25) ** 2), arc(0.008, 0.15, 12))),
                              *clunk(0.225)))
# Send presses record, then four quickening pips stop on an unresolved note. The cue signals the
# recording request. It cannot imply that the message was sent.
write("AgentFlowSend", mix(0.39, *clunk(0), *(
    (start, 1, deck(length, steady(frequency), arc(0.005, 0.02, 14))) for start, frequency, length in (
        (0.075, 587.33, 0.055), (0.16, 659.25, 0.045), (0.225, 783.99, 0.04), (0.275, 987.77, 0.11)))))

# Brightness holds one glass note while more of its overtones light up. Colour turns once round a wheel
# of three evenly spaced notes and comes back to where it began.
write("LightBrightness", bloom(0.44, 698.46, (1, 2, 3.01, 4.25, 5.4), 0.045,
                               lambda t: (0.35 + 0.65 * min(1, t / 0.27)) * math.exp(-max(0.0, t - 0.3) * 9)
                               * (1 - 0.35 * (0.5 - 0.5 * math.cos(2 * math.pi * 15 * t)))))
write("LightColour", mix(0.42, *run(GLASS, 13, (0, 1174.66, 0.8, 0.2), (0.055, 1479.98, 0.85, 0.2), (0.11, 1864.66, 0.9, 0.2),
                                    (0.165, 1479.98, 0.85, 0.2), (0.22, 1174.66, 1, 0.2))))
# The whole lighting app: a glass shimmer means it is running. Pause stops the shimmer on one low,
# damped note. Resume starts from that note and lets the shimmer grow and ring.
write("LightsPause", mix(0.3, *run(GLASS, 16, *(
    (0.03 * step, (1318.51, 1567.98)[step % 2], 0.7, 0.05) for step in range(6)), (0.2, 783.99, 1, 0.075))))
write("LightsResume", mix(0.44, *run(GLASS, 16, (0, 783.99, 1, 0.065), *(
    (0.1 + 0.03 * step, (1318.51, 1567.98)[step % 2], 0.4 + 0.07 * step, 0.05) for step in range(8)), (0.34, 1975.53, 0.9, 0.1))))
# Lights off: the switch clicks and three glass notes fall, each dimmer, to a dark one without glass.
write("LightsOff", mix(0.32, (0, 0.7, click(1900, 200, 80)),
                       *run(GLASS, 18, (0.015, 1760, 0.9, 0.06), (0.065, 1318.51, 0.7, 0.06), (0.115, 987.77, 0.5, 0.07)),
                       (0.17, 0.4, strike(659.25, 0.14, MELLOW, 18))))
# Choose a room, or all rooms: a ding-dong doorbell, whichever is chosen.
write("LightsRoom", mix(0.44, *run(DOORBELL, 7, (0, 1318.51, 0.85, 0.44), (0.17, 1046.5, 1, 0.27))))
# What the lights follow keeps its own voice: a hum for the microphone, strings for music, and
# message bubbles for replies. On opens that voice into glass; off damps the glass, then closes it.
write("LightsMicOn", mix(0.4, (0, 0.8, vowel(0.15, glide(247, 330, 0.12), glide(450, 1250, 0.1), arc(0.015, 0.09, 20))),
                         *run(GLASS, 14, (0.15, 1567.98, 0.5, 0.1), (0.2, 1975.53, 0.6, 0.2))))
write("LightsMicOff", mix(0.31, *run(GLASS, 14, (0, 1975.53, 0.6, 0.05), (0.045, 1567.98, 0.6, 0.06)),
                          (0.11, 0.8, vowel(0.19, glide(330, 208, 0.16), glide(1250, 400, 0.13), arc(0.015, 0.08, 14)))))
write("LightsMusicOn", mix(0.43, *run(STRING, 14, (0, 293.66, 1, 0.1), (0.09, 440, 0.7, 0.045), (0.14, 587.33, 0.9, 0.2)),
                           *run(GLASS, 10, (0.21, 1174.66, 0.5, 0.22), (0.21, 1760, 0.4, 0.22))))
write("LightsMusicOff", mix(0.31, *run(GLASS, 10, (0, 1174.66, 0.5, 0.05), (0, 1760, 0.4, 0.05)),
                            *run(STRING, 18, (0.065, 587.33, 0.8, 0.06), (0.135, 440, 0.85, 0.06), (0.205, 293.66, 1, 0.1))))
write("LightsRepliesOn", mix(0.4, (0, 0.9, pop(400, 0.06, 1.8, 8)), (0.075, 0.9, pop(620, 0.06, 1.8, 8)),
                             *run(GLASS, 10, (0.15, 1760, 0.7, 0.25))))
write("LightsRepliesOff", mix(0.25, *run(GLASS, 10, (0, 1396.91, 0.7, 0.055)), (0.075, 1, pop(780, 0.16, 0.34, 8))))

# Reply keeps its original quiet cue. “Send reply” is one outward sweep landing on a clear
# high note when submission starts. End reply and its spellings share this sound.
# Cancel crumples the page as a note falls. Stop is a short "shh". Open chat riffles to a page and rings.
write("NotificationReplyAccepted", hits(0.18, (0.0,), (1046.5,), SPRING, 35, 0.14), gain=0.35)
write("NotificationReplyEnded", mix(0.38,
    (0, 0.72, voice(0.17, glide(523.25, 1046.5, 0.135, 1.6), SWEEP, arc(0.012, 0.06, 24))),
    *run(FELT, 12, (0.125, 1318.51, 1, 0.255), (0.14, 1046.5, 0.45, 0.24))))
write("NotificationReplyCancelled", mix(0.25, (0, 0.5, voice(0.24, glide(560, 280, 0.2), PURE, arc(0.01, 0.02, 12))), *(
    (start, level, click(centre, 70, 81 + crease)) for crease, (start, centre, level) in enumerate(
        ((0, 2900, 0.6), (0.028, 1900, 0.4), (0.047, 3300, 0.65), (0.088, 1500, 0.5),
         (0.107, 2400, 0.35), (0.15, 1200, 0.5), (0.19, 900, 0.4))))), gain=0.35)
write("NotificationSpeakingStopped", air(0.18, glide(3800, 2500, 0.18), 0.5,
                                         lambda t: max(0.0, min(1, t / 0.02, (0.17 - t) / 0.03)), 88), gain=0.35)
write("NotificationChatOpened", mix(0.33, (0, 0.6, air(0.12, glide(1800, 3200, 0.12), 0.5,
                                                     lambda t: 0.5 - 0.5 * math.cos(2 * math.pi * 38 * t), 89)),
                                    *run(FELT, 13, (0.075, 698.46, 0.7, 0.14), (0.18, 1396.91, 1, 0.15))), gain=0.35)

# Kept for anyone who selected it by name. It also sets the level of generated custom-command cues.
write("CustomScript", hits(0.31, (0.0, 0.045, 0.17), (1568, 659.25, 1046.5), SPRING, 38, 0.095))
