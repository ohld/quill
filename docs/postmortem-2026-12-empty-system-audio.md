# Postmortem: empty system track on a 96 kHz output

Four calls between 2026-12-16 and 2026-12-25 were saved without the remote
side. The menu read "System audio: no audio · 0:00", which looked like a lost
macOS permission. The permission was fine.

## Cause

The system track was encoded at the output device's own sample rate. The
MacBook speakers were set to 96 kHz, and Apple's AAC encoder stops at 48 kHz.
`AVAudioFile` opens such a file without an error; only the writes fail, with
`ExtAudioFileWrite` -66567 (mono) or -50 (stereo). macOS delivered the audio,
and Quill failed to write every buffer.

Earlier calls worked because their output ran at 24, 44.1 or 48 kHz. AirPods
in a call use 24 kHz, so the failure appeared only on calls taken through the
speakers. The microphone writer had the same fault for a 96 kHz microphone.

## Why it took nine days to notice

- The error went only to `/tmp/quill.err.log`, about 190 times a second.
- The menu showed a failed writer as "no audio", the same as silence.
- A warning for this case was written on 2026-11-18 but was neither merged nor
  installed.
- Tests wrote tracks only at 24 and 48 kHz, and `quill doctor` does not record.

## Fix

- Both tracks use one `TrackWriter`, which caps the file at 48 kHz and
  resamples anything faster.
- The menu bar warns about three seconds after a track stops arriving or cannot
  be written, and the menu says "write failed".
- A write failure is logged once, when it begins.

## Checks

- `TrackWriterTests` writes each track at device rates from 16 to 192 kHz and
  reads the file back: duration, tone and channel order.
- `Scripts/check-capture.sh [Quill.app]` records real audio through an installed
  app and fails on an empty or silent system track. Run it after installing a
  build and before tagging a release.
- On the affected Mac at 96 kHz, a five-second recording went from 0 s to 5.1 s
  of system audio. Switching the output to 48 kHz and back during a recording
  kept the track running at the right pitch.

The four system tracks contain no audio and cannot be recovered.
