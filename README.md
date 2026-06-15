# to-av1

A small, dependency-light Bash script that re-encodes videos to the **AV1**
codec (via SVT-AV1) with **Opus** audio — tuned for space-efficient long-term
storage while keeping quality high.

Point it at files and/or directories. Each output is written to a new `av1/`
folder **next to its source file**:

```
~/Videos/holiday.mov  ->  ~/Videos/av1/holiday.mkv
```

## Requirements

- `ffmpeg` and `ffprobe` built with **`libsvtav1`** and **`libopus`**.

```bash
# macOS
brew install ffmpeg
```

The script checks for these at startup and exits with guidance if they're missing.

## Usage

```bash
./to-av1.sh -i <path> [-i <path> ...] [options]
```

```bash
./to-av1.sh -i ~/Videos/holiday.mov                 # single file
./to-av1.sh -i ~/Videos -i ~/Downloads/clip.mp4     # dirs + files (repeatable -i)
./to-av1.sh -i ~/Videos --crf 26 --preset 4         # higher quality, slower
./to-av1.sh -i ~/Videos --dry-run                   # preview, no encoding
```

Directories are searched **recursively**; existing `av1/` output folders are
skipped so re-runs don't re-encode their own output. Already-AV1 sources and
existing outputs are skipped unless you pass `--force` / `--overwrite`.

## Options

| Flag | Default | Description |
|------|---------|-------------|
| `-i, --input PATH` | — | Input file or directory (repeatable, **required**). |
| `-c, --crf N` | `30` | AV1 quality, `0`–`63`. Lower = better/bigger. ±6 ≈ doubles/halves size. |
| `-p, --preset N` | `6` | SVT-AV1 preset, `0`–`13`. Lower = slower encode, smaller file. |
| `-a, --audio-bitrate BR` | `64k`/channel | Force Opus bitrate (e.g. `96k`). Default scales: stereo→128k, 5.1→384k. |
| `--container EXT` | `mkv` | Output container: `mkv` or `mp4`. |
| `--8bit` | off | Encode 8-bit (`yuv420p`) instead of 10-bit. |
| `-f, --force` | off | Re-encode even if the source is already AV1. |
| `--overwrite` | off | Overwrite existing output files. |
| `-n, --dry-run` | off | Print planned actions without encoding. |
| `-h, --help` | — | Show help. |

## Why these defaults

- **CRF, not a fixed bitrate.** Constant-quality encoding spends bits where the
  picture actually needs them — the right model for storage. Fixed bitrate
  wastes bits on easy scenes.
- **SVT-AV1.** 2–5× faster than libaom-av1 with comparable compression
  efficiency; the current recommended AV1 encoder.
- **CRF 30.** A widely-cited balanced 1080p starting point. Use 24–26 for
  near-transparent archival (larger files), 32–35 for maximum savings.
- **10-bit pixels.** Better compression and no banding, even from 8-bit sources.
- **Opus audio.** The most space-efficient codec; transparent stereo at ~128k.
  Scaled to ~64k/channel so surround tracks aren't starved.
- **MKV container.** Cleanly muxes AV1 + Opus + subtitles + chapters.

> **Tip:** Run on one representative file first, check the quality, then adjust
> `--crf` before batch-processing a whole library. AV1 is slow to encode but
> typically yields large savings on real-world footage.

## How it works

- Maps the first video stream plus all audio and subtitle streams, and
  preserves metadata and chapters.
- Encodes atomically: writes to a hidden `.partial` temp file and moves it into
  place only on success, so an interrupted run never leaves a corrupt output.
- Prints a per-file and total size-saved summary at the end.

## References

- [SVT-AV1 FFmpeg docs](https://gitlab.com/AOMediaCodec/SVT-AV1/-/blob/master/Docs/Ffmpeg.md)
- [FFmpeg v8 + SVT-AV1: Optimal Encoding Settings](https://32blog.com/en/ffmpeg/ffmpeg-v8-svtav1-optimal-settings)
- [Analysis of SVT-AV1 Presets and CRF (OTTVerse)](https://ottverse.com/analysis-of-svt-av1-presets-and-crf-values/)
- [Opus Recommended Settings (Xiph.org)](https://wiki.xiph.org/Opus_Recommended_Settings)
