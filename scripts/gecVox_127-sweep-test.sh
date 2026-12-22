#!/usr/bin/env bash
#
# Generated pipeline script (Stable Audio Workspace command builder)
# Pattern: segment (optional) -> per-prompt init_noise_level/param sweep -> concat/organize
#
set -euo pipefail

PROJ_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJ_ROOT"

# --- Paths / config ---
SKIP_SEGMENT_STEP="${SKIP_SEGMENT_STEP:-1}"
AUDIO_FILE=SomaxCorpusWork/Corpora/MutliCorpus3_gecVox/gecVoxFull_no_silence.wav
SEGMENTS_DIR=SomaxCorpusWork/Corpora/MutliCorpus3_gecVox/gecVoxFull_no_silenceSegments
OUTPUT_DIR=Audio/output
PROMPT_FILE=scripts/mixtapes_03_prompts-12ct.json
MAX_SEGMENTS=1  # empty = all segments
SEGMENT_MAX_SECONDS=11
SWEEP_N=127  # must match --noise-levels in concat step
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"

# ============================================================
# STEP 1 — Segment audio into clips (runs once)
# ============================================================
if [[ "$SKIP_SEGMENT_STEP" == "1" ]]; then
    echo "==== STEP 1: skipped (SKIP_SEGMENT_STEP=1) ===="
    echo "  using existing segments in: $SEGMENTS_DIR"
    echo ""
elif [[ -z "${AUDIO_FILE:-}" ]]; then
    echo "AUDIO_FILE is unset. Set it, or skip segmentation: SKIP_SEGMENT_STEP=1" >&2
    exit 1
else
    echo "==== STEP 1: segment_audio.py ===="
    echo "  audio:        $AUDIO_FILE"
    echo "  max_seconds:  $SEGMENT_MAX_SECONDS"
    echo "  output:       $SEGMENTS_DIR"
    echo ""
    python3 python/segment_audio.py \
        "$AUDIO_FILE" \
        --max-seconds "$SEGMENT_MAX_SECONDS" \
        --output-dir "$SEGMENTS_DIR"
fi

# --- Subset selection (optional) ---
if [[ -n "$MAX_SEGMENTS" ]]; then
    SWEEP_INPUT="$(mktemp -d)"
    trap 'rm -rf "$SWEEP_INPUT"' EXIT
    count=0
    for f in "$SEGMENTS_DIR"/*.wav; do
        if (( count >= MAX_SEGMENTS )); then break; fi
        ln -s "$(realpath "$f")" "$SWEEP_INPUT/"
        count=$((count + 1))
    done
    TOTAL=$(ls "$SEGMENTS_DIR"/*.wav 2>/dev/null | wc -l | tr -d ' ')
    echo ""
    echo "Using first $MAX_SEGMENTS of $TOTAL segments"
else
    SWEEP_INPUT="$SEGMENTS_DIR"
fi

# ============================================================
# STEP 2-3 — Loop over prompts
# ============================================================
PROMPTS=()
while IFS= read -r line; do
    PROMPTS+=("$line")
done < <(python3 -c "import json, sys; [print(p) for p in json.load(open(sys.argv[1]))]" "$PROMPT_FILE")
NUM_PROMPTS=${#PROMPTS[@]}
echo ""
echo "==== Prompt file: $PROMPT_FILE ($NUM_PROMPTS prompts) ===="

mkdir -p "$OUTPUT_DIR"

for ((i=0; i<NUM_PROMPTS; i++)); do
    PROMPT="${PROMPTS[$i]}"
    PROMPT_IDX=$(printf "%02d" $((i + 1)))
    OUTDIR="Audio/output/prompt${PROMPT_IDX}_sweep_init_noise_level_${TIMESTAMP}"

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
        --start 0.01 \
        --end 0.9 \
        -n "$SWEEP_N" \
        --steps 15 \
        --cfg_scale 1 \
        --sampler_type pingpong \
        --match-source-length \
        --model stable-audio-open-small

    # --- STEP 3: Organize by noise level and concatenate ---
    echo ""
    echo "---- Step 3: Noise-level organize + concatenate ----"

    python3 SomaxCorpusWork/pythonScripts/workflow_noise_level_concat.py \
        "$OUTDIR" \
        --noise-levels "$SWEEP_N"

done

echo ""
echo "==== Done ===="
