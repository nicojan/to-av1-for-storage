# convert-video-for-storage

Two small, dependency-light Bash scripts that re-encode videos for
**space-efficient long-term storage** while keeping quality high. Point either
at files and/or directories; each output is written to a new subfolder **next
to its source file**:

```
~/Videos/holiday.mov  ->  ~/Videos/av1/holiday.mp4    # to-av1.sh
~/Videos/holiday.mov  ->  ~/Videos/hevc/holiday.mp4   # to-hevc.sh
```

## Which script should I use?

| | `to-av1.sh` | `to-hevc.sh` |
|---|---|---|
| Codec | **AV1** (SVT-AV1, software) | **HEVC/H.265** (`hevc_videotoolbox`, hardware) |
| Compression | **Best** size-at-quality | ~20–40% larger at the same quality |
| Speed | CPU-bound, slow | **Many× faster**, near-zero CPU |
| Power / heat | High (all cores) | Very low (media engine) |
| Runs on | Any machine with `libsvtav1` | **Apple Silicon only** (M1 and newer) |
| Best for | Archives you keep, max savings | Bulk jobs, laptops on battery, speed |

**Rule of thumb:** use `to-av1.sh` when you want the smallest files and don't
mind waiting; use `to-hevc.sh` when speed and low power matter more than
squeezing out the last 20–40%.

> Apple Silicon has **no hardware AV1 *encoder*** (it can only *decode* AV1), so
> `to-av1.sh` is software-only by necessity. The hardware path on a Mac is HEVC.

## Requirements

- `ffmpeg` and `ffprobe`. On macOS, `brew install ffmpeg` covers both.
- `to-av1.sh` needs the **`libsvtav1`** and **`libopus`** encoders.
- `to-hevc.sh` needs the **`hevc_videotoolbox`** encoder and **Apple Silicon**
  (its constant-quality `-q:v` mode is Apple-Silicon-only, FFmpeg 4.4+).

Each script checks its requirements at startup and exits with guidance if
anything is missing.

## Usage

```bash
./to-av1.sh  -i <path> [-i <path> ...] [options]
./to-hevc.sh -i <path> [-i <path> ...] [options]
```

```bash
./to-av1.sh  -i ~/Videos/holiday.mov              # single file
./to-hevc.sh -i ~/Videos -i ~/Downloads/clip.mp4  # dirs + files (repeatable -i)
./to-av1.sh  -i ~/Videos --crf 26 --preset 4      # higher quality, slower
./to-hevc.sh -i ~/Videos --quality 50             # smaller files, fast
./to-av1.sh  -i ~/Videos -r 1080p                 # cap at 1080p (no upscaling)
./to-hevc.sh -i ~/Videos --dry-run                # preview, no encoding
```

Directories are searched **recursively**; existing output folders (`av1/` /
`hevc/`) are pruned so re-runs don't re-encode their own output. Sources already
in the target codec and existing outputs are skipped unless you pass
`--force` / `--overwrite`.

## Options

### Shared

| Flag | Default | Description |
|------|---------|-------------|
| `-i, --input PATH` | — | Input file or directory (repeatable, **required**). |
| `-r, --resolution RES` | `none` | Cap resolution to `2160p`/`1440p`/`1080p`/`720p`/`480p`. Preserves aspect ratio, **never upscales**. |
| `-a, --audio-bitrate BR` | `64k`/channel | Force audio bitrate (e.g. `96k`). Default scales: stereo→128k, 5.1→384k. |
| `--container EXT` | `mp4` | Output container: `mp4` or `mkv`. |
| `--8bit` | off | Encode 8-bit instead of 10-bit. |
| `-f, --force` | off | Re-encode even if the source is already in the target codec. |
| `--overwrite` | off | Overwrite existing output files. |
| `-n, --dry-run` | off | Print planned actions without encoding. |
| `-h, --help` | — | Show help. |

### `to-av1.sh` only

| Flag | Default | Description |
|------|---------|-------------|
| `-c, --crf N` | `30` | AV1 quality, `0`–`63`. Lower = better/bigger. ±6 ≈ doubles/halves size. |
| `-p, --preset N` | `6` | SVT-AV1 preset, `0`–`13`. Lower = slower encode, smaller file. |

### `to-hevc.sh` only

| Flag | Default | Description |
|------|---------|-------------|
| `-q, --quality N` | `55` | HEVC constant quality, `1`–`100`. Higher = better/bigger. |

## The `-r/--resolution` cap

Each preset is a **bounding box** (`1080p` = 1920×1080, `720p` = 1280×720,
etc.), so it works for any orientation, not just 16:9:

- Sources already **at or below** the box are left untouched — **no upscaling**.
- Larger sources are scaled down to **fit inside** the box, preserving the
  original aspect ratio (no stretching). Dimensions are kept even.

| Source | `-r 1080p` result |
|---|---|
| 3840×2160 (4K) | 1920×1080 |
| 1280×720 | 1280×720 *(unchanged — not upscaled)* |
| 1080×1920 (portrait) | 608×1080 |
| 3840×1600 (ultrawide) | 1920×800 |

## Why these defaults

**`to-av1.sh`**
- **CRF 30, not a fixed bitrate.** Constant quality spends bits where the
  picture needs them — the right model for storage. Use 24–26 for
  near-transparent archival, 32–35 for maximum savings.
- **SVT-AV1, preset 6.** The recommended AV1 encoder; 2–5× faster than
  libaom-av1 with comparable efficiency.

**`to-hevc.sh`**
- **`-q:v 55` constant quality.** Community testing puts the sweet spot at
  45–55; the ORI guide anchors ~50 for standard playback and ~65 for archival.
  55 leans slightly toward quality to offset hardware HEVC being less
  bit-efficient than software. File size balloons past ~80 with little gain.

**Both**
- **10-bit pixels.** Better compression and no banding, even from 8-bit sources.
- **mp4 container.** The most broadly compatible target. `to-hevc.sh` tags mp4
  output `hvc1` and uses AAC audio so it plays in QuickTime / Photos / on Apple
  devices; `to-av1.sh` keeps the more space-efficient Opus.
- **64k/channel audio.** Transparent stereo at ~128k; surround tracks aren't
  starved.

> **Subtitles & mp4:** text subtitles are converted to `mov_text` for mp4.
> **Image-based subtitles (PGS/VobSub) can't be muxed into mp4** and will cause
> that file to fail — use `--container mkv` for sources with bitmap subs.

> **Tip:** Run on one representative file first, check the quality, then adjust
> `--crf` / `--quality` before batch-processing a whole library.

## How it works

- Maps the first video stream plus all audio and subtitle streams, and
  preserves metadata and chapters.
- Optionally downscales (see `-r`) with no upscaling and no aspect distortion.
- Encodes atomically: writes to a hidden `.partial` temp file and moves it into
  place only on success, so an interrupted run never leaves a corrupt output.
- Prints a per-file and total size-saved summary at the end.

## References

- [SVT-AV1 FFmpeg docs](https://gitlab.com/AOMediaCodec/SVT-AV1/-/blob/master/Docs/Ffmpeg.md)
- [FFmpeg v8 + SVT-AV1: Optimal Encoding Settings](https://32blog.com/en/ffmpeg/ffmpeg-v8-svtav1-optimal-settings)
- [Analysis of SVT-AV1 Presets and CRF (OTTVerse)](https://ottverse.com/analysis-of-svt-av1-presets-and-crf-values/)
- [ORI / ASWF Encoding Guidelines — HEVC](https://academysoftwarefoundation.github.io/EncodingGuidelines/EncodeHevc.html)
- [VideoToolbox encoder notes (x266 wiki)](https://wiki.x266.mov/docs/encoders_hw/videotoolbox)
- [FFmpeg HWAccel intro](https://trac.ffmpeg.org/wiki/HWAccelIntro)
- [Opus Recommended Settings (Xiph.org)](https://wiki.xiph.org/Opus_Recommended_Settings)
```