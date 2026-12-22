#!/usr/bin/env bash
# Based on Mixtapes_02.sh
#
# Three-stage pipeline for the Rajna / Brandon Duo vocal-instrument session:
#   1. Segment EVERY audio file in INFILES_DIR into short WAV clips
#   2. For each prompt in the prompt JSON file:
#        a. Run interpolateGen.py (init_noise_level sweep) on ALL segments
#        b. Organize outputs by noise level and concatenate
#
# Each prompt is applied to one pooled folder containing segments from all
# source recordings, so every concatenated output blends the whole session:
# growled voice, muttering, alto recorder, screams, and sung voice.
#
# Usage:
#   bash scripts/RajnaVocalInstrument_01.sh
#
# Re-run without re-segmenting (uses the existing segment pool):
#   SKIP_SEGMENT_STEP=1 bash scripts/RajnaVocalInstrument_01.sh

set -euo pipefail

PROJ_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJ_ROOT"

# --- Paths ---
INFILES_DIR="${INFILES_DIR:-/Users/brandonwoosnyder/Documents/01_Creative_Work/2026/Rajna Brandon Duo - Music 212 Fall 2026/vocal-instrument/infiles}"
PROMPT_FILE="${PROMPT_FILE:-$PROJ_ROOT/scripts/rajna_vocal_instrument_prompts.json}"

# Segments are written per source file into SEGMENTS_ROOT/<source_stem>/,
# then symlinked into one flat pool (SEGMENTS_DIR) with short names so that
# output filenames stay under the 20-character base limit in output_naming.py.
SEGMENTS_ROOT="${SEGMENTS_ROOT:-$PROJ_ROOT/Audio/segments/rajna_vocal_instrument}"
SEGMENTS_DIR="$SEGMENTS_ROOT/_pool"

MAX_SEGMENT_SECONDS="${MAX_SEGMENT_SECONDS:-11}"
MAX_SEGMENTS=""  # leave empty for all segments, or set e.g. "5" for quick iteration
SWEEP_N=12        # init_noise_level samples; must match --noise-levels in step 3
SWEEP_START=0.5
SWEEP_END=0.9
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"


if [[ ! -d "$INFILES_DIR" ]]; then
    echo "Input folder not found: $INFILES_DIR" >&2
    exit 1
fi
if [[ ! -f "$PROMPT_FILE" ]]; then
    echo "Prompt file not found: $PROMPT_FILE" >&2
    exit 1
fi

INPUT_FILES=()
while IFS= read -r f; do
    INPUT_FILES+=("$f")
done < <(find "$INFILES_DIR" -maxdepth 1 -type f \
    \( -iname '*.wav' -o -iname '*.flac' -o -iname '*.ogg' \
       -o -iname '*.mp3' -o -iname '*.aif' -o -iname '*.aiff' \) | sort)

if (( ${#INPUT_FILES[@]} == 0 )); then
    echo "No audio files found in: $INFILES_DIR" >&2
    exit 1
fi


# ============================================================
# STEP 1 — Segment every source file into equal-length clips
# ============================================================
build_segment_pool() {
    rm -rf "$SEGMENTS_DIR"
    mkdir -p "$SEGMENTS_DIR"

    local audio stem slug seg base rest link tag n count
    count=0

    for audio in "${INPUT_FILES[@]}"; do
        stem="$(basename "$audio")"
        stem="${stem%.*}"

        # Short, filesystem-safe slug: drop "unt-" prefix and trailing "-NN".
        slug="$stem"
        slug="${slug#unt-}"
        slug="${slug%-[0-9]*}"
        slug="$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]' \
            | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-16)"
        [[ -n "$slug" ]] || slug="src"

        for seg in "$SEGMENTS_ROOT/$stem"/*; do
            [[ -f "$seg" ]] || continue
            base="$(basename "$seg")"
            rest="${base#"${stem}_"}"
            link="$SEGMENTS_DIR/${slug}_${rest}"

            # Guard against two sources collapsing to the same slug.
            if [[ -e "$link" ]]; then
                n=2
                while [[ -e "$SEGMENTS_DIR/${slug}-${n}_${rest}" ]]; do
                    n=$((n + 1))
                done
                link="$SEGMENTS_DIR/${slug}-${n}_${rest}"
            fi

            ln -s "$seg" "$link"
            count=$((count + 1))
        done
    done

    if (( count == 0 )); then
        echo "No segments were created in: $SEGMENTS_DIR" >&2
        exit 1
    fi
    echo ""
    echo "Segment pool: $count clips from ${#INPUT_FILES[@]} source file(s)"
    echo "  $SEGMENTS_DIR"
}

if [[ "${SKIP_SEGMENT_STEP:-0}" == "1" ]]; then
    echo "==== STEP 1: skipped (SKIP_SEGMENT_STEP=1) ===="
    if [[ ! -d "$SEGMENTS_DIR" ]] || ! compgen -G "$SEGMENTS_DIR/*" > /dev/null; then
        echo "  pool missing — rebuilding from per-source segment folders"
        build_segment_pool
    else
        echo "  using existing segments in: $SEGMENTS_DIR"
    fi
    echo ""
else
    echo "==== STEP 1: Segmenting all audio ===="
    echo "  input dir: $INFILES_DIR"
    echo "  files:     ${#INPUT_FILES[@]}"
    echo "  max secs:  $MAX_SEGMENT_SECONDS"
    echo "  output:    $SEGMENTS_ROOT"
    echo ""

    # Fresh run: clear old segments so a changed MAX_SEGMENT_SECONDS does not
    # leave stale clips behind. Per-source folders are kept for provenance.
    rm -rf "$SEGMENTS_ROOT"
    mkdir -p "$SEGMENTS_ROOT"

    for audio in "${INPUT_FILES[@]}"; do
        stem="$(basename "$audio")"
        stem="${stem%.*}"
        echo "---- $stem ----"
        python3 python/segment_audio.py \
            "$audio" \
            --max-seconds "$MAX_SEGMENT_SECONDS" \
            --output-dir "$SEGMENTS_ROOT/$stem"
        echo ""
    done

    build_segment_pool
fi


# --- Subset selection (optional) ---
if [[ -n "$MAX_SEGMENTS" ]]; then
    SWEEP_INPUT="$(mktemp -d)"
    trap 'rm -rf "$SWEEP_INPUT"' EXIT
    total_count=0
    for f in "$SEGMENTS_DIR"/*; do
        [[ -f "$f" ]] || continue
        if (( total_count >= MAX_SEGMENTS )); then break; fi
        ln -s "$(realpath "$f")" "$SWEEP_INPUT/"
        total_count=$((total_count + 1))
    done
    TOTAL=$(find "$SEGMENTS_DIR" -maxdepth 1 -type l | wc -l | tr -d ' ')
    echo ""
    echo "Using first $MAX_SEGMENTS of $TOTAL segments for steps 2-3"
else
    SWEEP_INPUT="$SEGMENTS_DIR"
fi


# ============================================================
# STEPS 2-3 — Loop over prompts
# ============================================================

PROMPTS=()
while IFS= read -r line; do
    PROMPTS+=("$line")
done < <(python3 -c "import json, sys; [print(p) for p in json.load(open(sys.argv[1]))]" "$PROMPT_FILE")
NUM_PROMPTS=${#PROMPTS[@]}
echo ""
echo "==== Prompt file: $PROMPT_FILE ($NUM_PROMPTS prompts) ===="

for ((i=0; i<NUM_PROMPTS; i++)); do
    PROMPT="${PROMPTS[$i]}"
    PROMPT_IDX=$(printf "%02d" $((i + 1)))
    OUTDIR="Audio/output/rajna_vocal_prompt${PROMPT_IDX}_sweep_init_noise_level_${TIMESTAMP}"

    echo ""
    echo "============================================================"
    echo "  Prompt $PROMPT_IDX/$NUM_PROMPTS: \"$PROMPT\""
    echo "  Output: $OUTDIR"
    echo "============================================================"

    # --- STEP 2: Parameter sweep ---
    echo ""
    echo "---- Step 2: interpolateGen.py — init_noise_level sweep ----"

    python3 python/interpolateGen.py \
        --init-audio "$SWEEP_INPUT" \
        --prompt "$PROMPT" \
        --outdir "$OUTDIR" \
        --param init_noise_level \
        --start "$SWEEP_START" \
        --end "$SWEEP_END" \
        -n "$SWEEP_N" \
        --steps 15 \
        --cfg_scale 1 \
        --sampler_type pingpong \
        --match-source-length

    # --- STEP 3: Organize by noise level and concatenate ---
    echo ""
    echo "---- Step 3: Noise-level organize + concatenate ----"

    python3 SomaxCorpusWork/pythonScripts/workflow_noise_level_concat.py \
        "$OUTDIR" \
        --noise-levels "$SWEEP_N"

done

echo ""
echo "==== Pipeline complete — $NUM_PROMPTS prompt(s) processed ===="



# NOTES: the pooled segment folder makes each concatenated noise-level file a
# single pass through the whole session (growl, mutter, recorder, scream,
# vocals). Keep MAX_SEGMENTS small for a quick test of a new prompt.
