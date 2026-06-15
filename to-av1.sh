#!/usr/bin/env bash
#
# to-av1.sh — Re-encode videos to AV1 (SVT-AV1) + Opus for space-efficient storage.
#
# Outputs are written next to each source file, inside a new "av1/" subfolder,
# e.g.  /movies/clip.mp4  ->  /movies/av1/clip.mkv
#
# Why these defaults (see research notes in the accompanying README / chat):
#   * CRF (constant quality) instead of a fixed bitrate: spends bits where the
#     picture needs them, which is exactly what you want for storage.
#   * SVT-AV1: 2-5x faster than libaom-av1 with comparable compression.
#   * 10-bit pixels: better compression + less banding even for 8-bit sources.
#   * Opus audio: most space-efficient codec; transparent stereo at ~128k.
#
# Requires: ffmpeg + ffprobe built with libsvtav1 and libopus.

set -u
set -o pipefail

# ---------------------------------------------------------------------------
# Configuration / defaults (override via flags — no magic numbers below)
# ---------------------------------------------------------------------------
readonly AV1_DIR="av1"                 # name of the output subfolder
readonly DEFAULT_CRF=30                # 0-63; lower = better quality, bigger
readonly DEFAULT_PRESET=6              # 0-13; lower = slower encode, smaller file
readonly DEFAULT_CONTAINER="mp4"       # mkv | mp4
readonly DEFAULT_RESOLUTION="none"     # none | 2160p | 1440p | 1080p | 720p | 480p
readonly VALID_RESOLUTIONS="none 2160p 1440p 1080p 720p 480p"
readonly PER_CHANNEL_KBPS=64           # Opus bitrate per audio channel
readonly FALLBACK_AUDIO_BITRATE="128k" # used when channel count is unknown
readonly PIXFMT_10BIT="yuv420p10le"
readonly PIXFMT_8BIT="yuv420p"

# Recognised video file extensions (lower-cased before matching).
readonly VIDEO_EXTENSIONS="mp4 mkv mov avi webm m4v mpg mpeg wmv flv ts m2ts mts vob ogv 3gp"

# ---------------------------------------------------------------------------
# Runtime options (mutated only by argument parsing)
# ---------------------------------------------------------------------------
CRF="$DEFAULT_CRF"
PRESET="$DEFAULT_PRESET"
CONTAINER="$DEFAULT_CONTAINER"
RESOLUTION="$DEFAULT_RESOLUTION"
PIXFMT="$PIXFMT_10BIT"
AUDIO_BITRATE_OVERRIDE=""
FORCE=0          # re-encode even if the source is already AV1
OVERWRITE=0      # overwrite an existing output file
DRY_RUN=0
INPUTS=()

# Counters for the final summary.
COUNT_DONE=0
COUNT_SKIPPED=0
COUNT_FAILED=0
TOTAL_IN_BYTES=0
TOTAL_OUT_BYTES=0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { printf '%s\n' "$*"; }
info() { printf '\033[36m%s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARN:\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; }

usage() {
  cat <<EOF
Usage: $(basename "$0") -i <path> [-i <path> ...] [options]

Re-encodes videos to AV1 (SVT-AV1) + Opus. Each output is written to an
"$AV1_DIR/" folder alongside its source file.

Inputs:
  -i, --input PATH        Input file OR directory (repeatable, required).
                          Directories are searched recursively; existing
                          "$AV1_DIR/" folders are skipped.

Quality / size:
  -c, --crf N             AV1 CRF, 0-63 (default $DEFAULT_CRF).
                          Lower = higher quality + bigger. Try 24-26 for
                          near-transparent archival, 32-35 for max savings.
                          A +/-6 change roughly doubles/halves the size.
  -p, --preset N          SVT-AV1 preset, 0-13 (default $DEFAULT_PRESET).
                          Lower = slower encode but smaller/better file.
  -a, --audio-bitrate BR  Force Opus bitrate for all audio (e.g. 96k, 160k).
                          Default: ${PER_CHANNEL_KBPS}k per channel
                          (stereo -> $((PER_CHANNEL_KBPS * 2))k, 5.1 -> $((PER_CHANNEL_KBPS * 6))k).
  -r, --resolution RES    Cap resolution to a preset, preserving aspect ratio
                          and NEVER upscaling. One of: $VALID_RESOLUTIONS
                          (default $DEFAULT_RESOLUTION). Sources already at or below
                          the cap are left untouched. Presets are bounding
                          boxes (2160p=3840x2160, 1080p=1920x1080, 720p=1280x720,
                          480p=854x480), so portrait/ultrawide clips also fit.
      --container EXT     Output container: mp4 (default) or mkv.
                          mp4 -> Opus audio + mov_text subtitles.
                          mkv -> Opus audio + copied subtitles.
      --8bit              Encode 8-bit ($PIXFMT_8BIT) instead of 10-bit.

Behaviour:
  -f, --force             Re-encode even if the source is already AV1.
      --overwrite         Overwrite existing output files (default: skip).
  -n, --dry-run           Print planned actions without encoding.
  -h, --help              Show this help.

Examples:
  $(basename "$0") -i ~/Videos/holiday.mov
  $(basename "$0") -i ~/Videos -i ~/Downloads/clip.mp4 --crf 28
  $(basename "$0") -i ~/Videos --preset 4 --crf 26   # slower, higher quality
  $(basename "$0") -i ~/Videos -r 1080p              # cap at 1080p, no upscale
EOF
}

# filesize PATH -> bytes (portable across macOS/BSD and GNU/Linux).
filesize() {
  stat -f%z "$1" 2>/dev/null || stat -c%s "$1" 2>/dev/null || echo 0
}

# is_video_file PATH -> 0 if the extension is a known video type.
is_video_file() {
  local ext
  ext="${1##*.}"
  ext="$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')"
  local known
  for known in $VIDEO_EXTENSIONS; do
    [[ "$ext" == "$known" ]] && return 0
  done
  return 1
}

# probe STREAM_SELECTOR ENTRY PATH -> value, or empty string on failure.
probe() {
  ffprobe -v error -select_streams "$1" \
    -show_entries "stream=$2" -of default=nw=1:nk=1 "$3" 2>/dev/null | head -n1
}

# audio_bitrate_for PATH -> Opus bitrate string (e.g. "128k").
audio_bitrate_for() {
  if [[ -n "$AUDIO_BITRATE_OVERRIDE" ]]; then
    printf '%s' "$AUDIO_BITRATE_OVERRIDE"
    return
  fi
  local channels
  channels="$(probe a:0 channels "$1")"
  if [[ "$channels" =~ ^[1-9][0-9]*$ ]]; then
    printf '%sk' "$(( channels * PER_CHANNEL_KBPS ))"
  else
    printf '%s' "$FALLBACK_AUDIO_BITRATE"
  fi
}

# resolution_box PRESET -> "WIDTH HEIGHT" bounding box (16:9 reference).
resolution_box() {
  case "$1" in
    2160p) printf '3840 2160' ;;
    1440p) printf '2560 1440' ;;
    1080p) printf '1920 1080' ;;
    720p)  printf '1280 720'  ;;
    480p)  printf '854 480'   ;;
    *)     printf '' ;;
  esac
}

# scale_filter_for PATH -> a -vf "scale=..." value, or empty when no scaling
# is needed. Downscales to fit inside the chosen box WITHOUT upscaling and
# WITHOUT distorting the aspect ratio; output dimensions stay even.
scale_filter_for() {
  [[ "$RESOLUTION" == "none" ]] && return 0
  local box w h sw sh
  box="$(resolution_box "$RESOLUTION")"
  w="${box%% *}"
  h="${box##* }"
  sw="$(probe v:0 width "$1")"
  sh="$(probe v:0 height "$1")"
  if [[ ! "$sw" =~ ^[0-9]+$ || ! "$sh" =~ ^[0-9]+$ ]]; then
    warn "Could not read dimensions of $1; encoding at source resolution."
    return 0
  fi
  # Only scale when the source exceeds the box in either dimension, so we
  # never enlarge. force_original_aspect_ratio=decrease keeps the ratio.
  if (( sw > w || sh > h )); then
    printf 'scale=%s:%s:force_original_aspect_ratio=decrease:force_divisible_by=2' "$w" "$h"
  fi
}

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
check_dependencies() {
  local missing=0
  command -v ffmpeg  >/dev/null 2>&1 || { err "ffmpeg not found on PATH.";  missing=1; }
  command -v ffprobe >/dev/null 2>&1 || { err "ffprobe not found on PATH."; missing=1; }
  [[ "$missing" -eq 1 ]] && exit 1

  if ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -q 'libsvtav1'; then
    err "Your ffmpeg lacks the libsvtav1 encoder."
    err "Install a full build, e.g.:  brew install ffmpeg   (macOS)"
    exit 1
  fi
  if ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -q 'libopus'; then
    err "Your ffmpeg lacks the libopus encoder."
    exit 1
  fi
}

validate_options() {
  [[ "$CRF" =~ ^[0-9]+$ ]] && [[ "$CRF" -ge 0 && "$CRF" -le 63 ]] \
    || { err "CRF must be an integer 0-63 (got '$CRF')."; exit 1; }
  [[ "$PRESET" =~ ^[0-9]+$ ]] && [[ "$PRESET" -ge 0 && "$PRESET" -le 13 ]] \
    || { err "Preset must be an integer 0-13 (got '$PRESET')."; exit 1; }
  [[ "$CONTAINER" == "mkv" || "$CONTAINER" == "mp4" ]] \
    || { err "Container must be 'mkv' or 'mp4' (got '$CONTAINER')."; exit 1; }
  local valid res_ok=0
  for valid in $VALID_RESOLUTIONS; do
    [[ "$RESOLUTION" == "$valid" ]] && res_ok=1
  done
  [[ "$res_ok" -eq 1 ]] \
    || { err "Resolution must be one of: $VALID_RESOLUTIONS (got '$RESOLUTION')."; exit 1; }
  if [[ -n "$AUDIO_BITRATE_OVERRIDE" && ! "$AUDIO_BITRATE_OVERRIDE" =~ ^[0-9]+[kK]?$ ]]; then
    err "Audio bitrate must look like '128k' or '128000' (got '$AUDIO_BITRATE_OVERRIDE')."
    exit 1
  fi
  [[ "${#INPUTS[@]}" -gt 0 ]] || { err "No inputs given. Use -i <path>."; usage; exit 1; }
}

# ---------------------------------------------------------------------------
# Encoding
# ---------------------------------------------------------------------------
# encode_one PATH — re-encode a single source file. Never aborts the run.
encode_one() {
  local src="$1"
  local dir base out tmp abr in_bytes out_bytes vcodec

  dir="$(cd "$(dirname "$src")" && pwd)"
  base="$(basename "$src")"
  base="${base%.*}"

  # Don't recurse into our own outputs.
  if [[ "$(basename "$dir")" == "$AV1_DIR" && "$FORCE" -ne 1 ]]; then
    info "SKIP (already in $AV1_DIR/): $src"
    COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
    return
  fi

  # Skip sources that are already AV1 unless forced.
  vcodec="$(probe v:0 codec_name "$src")"
  if [[ "$vcodec" == "av1" && "$FORCE" -ne 1 ]]; then
    info "SKIP (already AV1): $src"
    COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
    return
  fi

  local outdir="$dir/$AV1_DIR"
  out="$outdir/$base.$CONTAINER"
  tmp="$outdir/.$base.av1-partial.$CONTAINER"

  if [[ -e "$out" && "$OVERWRITE" -ne 1 ]]; then
    info "SKIP (output exists, use --overwrite): $out"
    COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
    return
  fi

  abr="$(audio_bitrate_for "$src")"

  local vf plan_res
  vf="$(scale_filter_for "$src")"
  plan_res="$RESOLUTION"
  [[ -n "$vf" ]] && plan_res="$RESOLUTION (downscale)"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: $src"
    log "      -> $out"
    log "         crf=$CRF preset=$PRESET pix=$PIXFMT container=$CONTAINER res=$plan_res audio=opus@$abr"
    return
  fi

  if ! mkdir -p "$outdir"; then
    err "Could not create output folder: $outdir"
    COUNT_FAILED=$((COUNT_FAILED + 1))
    return
  fi

  info "Encoding: $src"
  log  "       -> $out  (crf=$CRF preset=$PRESET, audio=opus@$abr)"

  # Map the first video stream, all audio + subtitle streams, plus metadata
  # and chapters. Audio/subtitle maps use '?' so files without them still work.
  # Subtitle codec is container-aware: mkv copies as-is, mp4 needs mov_text
  # (text subs only — image subs like PGS/VobSub can't live in mp4).
  local cmd scodec="copy"
  [[ "$CONTAINER" == "mp4" ]] && scodec="mov_text"
  cmd=(ffmpeg -hide_banner -loglevel warning -stats -y
       -i "$src"
       -map 0:v:0 -map 0:a? -map 0:s?
       -map_metadata 0 -map_chapters 0)
  [[ -n "$vf" ]] && cmd+=(-vf "$vf")
  cmd+=(-c:v libsvtav1 -preset "$PRESET" -crf "$CRF" -pix_fmt "$PIXFMT"
        -c:a libopus -b:a "$abr" -application audio
        -c:s "$scodec"
        "$tmp")

  if "${cmd[@]}"; then
    mv -f "$tmp" "$out"
    in_bytes="$(filesize "$src")"
    out_bytes="$(filesize "$out")"
    TOTAL_IN_BYTES=$((TOTAL_IN_BYTES + in_bytes))
    TOTAL_OUT_BYTES=$((TOTAL_OUT_BYTES + out_bytes))
    COUNT_DONE=$((COUNT_DONE + 1))
    if [[ "$in_bytes" -gt 0 ]]; then
      local pct=$(( 100 - (out_bytes * 100 / in_bytes) ))
      info "Done: $(human "$in_bytes") -> $(human "$out_bytes")  (${pct}% smaller)"
    else
      info "Done: $out"
    fi
  else
    err "ffmpeg failed on: $src"
    rm -f "$tmp"
    COUNT_FAILED=$((COUNT_FAILED + 1))
  fi
}

# human BYTES -> short human-readable size.
human() {
  local b="$1"
  if   [[ "$b" -ge 1073741824 ]]; then awk "BEGIN{printf \"%.2f GiB\", $b/1073741824}"
  elif [[ "$b" -ge 1048576 ]];    then awk "BEGIN{printf \"%.1f MiB\", $b/1048576}"
  elif [[ "$b" -ge 1024 ]];       then awk "BEGIN{printf \"%.1f KiB\", $b/1024}"
  else printf '%s B' "$b"; fi
}

# collect_targets — expand INPUTS (files and dirs) into the TARGETS array.
collect_targets() {
  TARGETS=()
  local input f
  for input in "${INPUTS[@]}"; do
    if [[ -f "$input" ]]; then
      if is_video_file "$input"; then
        TARGETS+=("$input")
      else
        warn "Not a recognised video file, skipping: $input"
      fi
    elif [[ -d "$input" ]]; then
      # Recurse, pruning any existing av1/ output folders.
      while IFS= read -r -d '' f; do
        is_video_file "$f" && TARGETS+=("$f")
      done < <(find "$input" -type d -name "$AV1_DIR" -prune -o -type f -print0)
    else
      warn "Input not found, skipping: $input"
    fi
  done
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -i|--input)         [[ $# -ge 2 ]] || { err "$1 needs a value."; exit 1; }; INPUTS+=("$2"); shift 2 ;;
      -c|--crf)           [[ $# -ge 2 ]] || { err "$1 needs a value."; exit 1; }; CRF="$2"; shift 2 ;;
      -p|--preset)        [[ $# -ge 2 ]] || { err "$1 needs a value."; exit 1; }; PRESET="$2"; shift 2 ;;
      -a|--audio-bitrate) [[ $# -ge 2 ]] || { err "$1 needs a value."; exit 1; }; AUDIO_BITRATE_OVERRIDE="$2"; shift 2 ;;
      -r|--resolution)    [[ $# -ge 2 ]] || { err "$1 needs a value."; exit 1; }; RESOLUTION="$2"; shift 2 ;;
      --container)        [[ $# -ge 2 ]] || { err "$1 needs a value."; exit 1; }; CONTAINER="$2"; shift 2 ;;
      --8bit)             PIXFMT="$PIXFMT_8BIT"; shift ;;
      -f|--force)         FORCE=1; shift ;;
      --overwrite)        OVERWRITE=1; shift ;;
      -n|--dry-run)       DRY_RUN=1; shift ;;
      -h|--help)          usage; exit 0 ;;
      --)                 shift; break ;;
      -*)                 err "Unknown option: $1"; usage; exit 1 ;;
      *)                  err "Unexpected argument: $1 (use -i to pass inputs)"; usage; exit 1 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  parse_args "$@"
  validate_options
  check_dependencies

  collect_targets
  if [[ "${#TARGETS[@]}" -eq 0 ]]; then
    warn "No video files found in the given inputs."
    exit 0
  fi

  info "Found ${#TARGETS[@]} video file(s) to process."
  local t
  for t in "${TARGETS[@]}"; do
    encode_one "$t"
  done

  log ""
  info "=============== Summary ==============="
  log  "  Encoded : $COUNT_DONE"
  log  "  Skipped : $COUNT_SKIPPED"
  log  "  Failed  : $COUNT_FAILED"
  if [[ "$COUNT_DONE" -gt 0 && "$TOTAL_IN_BYTES" -gt 0 ]]; then
    local saved=$((TOTAL_IN_BYTES - TOTAL_OUT_BYTES))
    local pct=$(( 100 - (TOTAL_OUT_BYTES * 100 / TOTAL_IN_BYTES) ))
    log "  Size    : $(human "$TOTAL_IN_BYTES") -> $(human "$TOTAL_OUT_BYTES")"
    log "  Saved   : $(human "$saved")  (${pct}% smaller)"
  fi
  info "======================================="

  [[ "$COUNT_FAILED" -gt 0 ]] && exit 1
  exit 0
}

main "$@"
