#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="$ROOT/.artifacts/audio-fixtures"
SOURCES="$ROOT/.artifacts/audio-fixture-sources"
FFMPEG="${FFMPEG:-/opt/homebrew/bin/ffmpeg}"

if [[ ! -x "$FFMPEG" ]]; then
  printf 'error: FFmpeg is not executable at %s\n' "$FFMPEG" >&2
  exit 1
fi
if ! command -v say >/dev/null 2>&1; then
  printf 'error: macOS say command is unavailable\n' >&2
  exit 1
fi

mkdir -p "$OUTPUT" "$SOURCES"

render_speech() {
  local identifier="$1"
  local voice="$2"
  local rate="$3"
  local gain="$4"
  local text="$5"
  local filter="${6:-anull}"
  local case_dir="$OUTPUT/$identifier"
  local raw="$SOURCES/$identifier.aiff"
  local temporary="$case_dir/dialogue.tmp.flac"
  mkdir -p "$case_dir"
  say -v "$voice" -r "$rate" -o "$raw" "$text"
  "$FFMPEG" -hide_banner -loglevel error -y -i "$raw" \
    -af "adelay=350:all=1,volume=$gain,$filter,apad=whole_dur=8,atrim=end=8" \
    -t 8 -ar 48000 -ac 2 -c:a flac "$temporary"
  mv "$temporary" "$case_dir/dialogue.flac"
}

render_bed() {
  local identifier="$1"
  local source="$2"
  local case_dir="$OUTPUT/$identifier"
  local temporary="$case_dir/bed.tmp.flac"
  mkdir -p "$case_dir"
  "$FFMPEG" -hide_banner -loglevel error -y -f lavfi -i "$source" \
    -t 8 -ar 48000 -ac 2 -c:a flac "$temporary"
  mv "$temporary" "$case_dir/bed.flac"
}

mix_case() {
  local identifier="$1"
  local case_dir="$OUTPUT/$identifier"
  local temporary="$case_dir/mix.tmp.flac"
  "$FFMPEG" -hide_banner -loglevel error -y \
    -i "$case_dir/dialogue.flac" -i "$case_dir/bed.flac" \
    -filter_complex "[0:a][1:a]amix=inputs=2:duration=first:normalize=0,alimiter=limit=0.95" \
    -t 8 -ar 48000 -ac 2 -c:a flac "$temporary"
  mv "$temporary" "$case_dir/mix.flac"
}

render_speech quiet-dialogue Kyoko 178 0.20 \
  "静かな部屋で、小さな声でも大切な言葉ははっきり聞こえます。今日は字幕と音声の同期を確認します。"
render_bed quiet-dialogue "anoisesrc=color=pink:amplitude=0.006:sample_rate=48000:duration=8"
mix_case quiet-dialogue

render_speech dialogue-over-score Kyoko 188 0.52 \
  "音楽が流れていても、会話の内容を正確に聞き取り、自然なタイミングで届けます。"
render_bed dialogue-over-score \
  "aevalsrc=0.07*(sin(2*PI*196*t)+sin(2*PI*293.66*t)+sin(2*PI*392*t))/3:s=48000:d=8"
mix_case dialogue-over-score

render_speech dialogue-over-effects Kyoko 184 0.55 \
  "強い効果音の中では、短い発話を見失わず、前後の文脈を保つ必要があります。"
render_bed dialogue-over-effects \
  "aevalsrc=0.035*random(0)+if(lt(mod(t\,1.7)\,0.08)\,0.20*sin(2*PI*90*t)\,0):s=48000:d=8"
mix_case dialogue-over-effects

mkdir -p "$OUTPUT/overlapping-dialogue"
say -v Kyoko -r 190 -o "$SOURCES/overlap-a.aiff" \
  "最初の話者が説明を始めます。途中から別の声が重なってきます。"
say -v Eddy -r 184 -o "$SOURCES/overlap-b.aiff" \
  "こちらは二人目の話者です。同時に聞こえる言葉も残します。"
"$FFMPEG" -hide_banner -loglevel error -y \
  -i "$SOURCES/overlap-a.aiff" -i "$SOURCES/overlap-b.aiff" \
  -filter_complex \
  "[0:a]adelay=250:all=1,volume=0.42,apad=whole_dur=8,atrim=end=8[a];[1:a]adelay=2250:all=1,volume=0.38,apad=whole_dur=8,atrim=end=8[b];[a][b]amix=inputs=2:duration=longest:normalize=0,atrim=end=8" \
  -t 8 -ar 48000 -ac 2 -c:a flac "$OUTPUT/overlapping-dialogue/dialogue.tmp.flac"
mv "$OUTPUT/overlapping-dialogue/dialogue.tmp.flac" \
  "$OUTPUT/overlapping-dialogue/dialogue.flac"
render_bed overlapping-dialogue \
  "aevalsrc=0.018*sin(2*PI*110*t)+0.006*sin(2*PI*220*t):s=48000:d=8"
mix_case overlapping-dialogue

render_speech reverberant-dialogue Kyoko 180 0.50 \
  "反響する広い空間では、声の残響と背景音を区別しながら処理します。" \
  "aecho=0.8:0.55:70|140:0.35|0.18"
render_bed reverberant-dialogue \
  "anoisesrc=color=brown:amplitude=0.025:sample_rate=48000:duration=8"
mix_case reverberant-dialogue

render_speech dialogue-over-dense-score Kyoko 192 0.58 \
  "密度の高い音楽でも、台詞を取り除いた伴奏を安定して作れるか検証します。"
render_bed dialogue-over-dense-score \
  "aevalsrc=0.11*(sin(2*PI*196*t)+sin(2*PI*246.94*t)+sin(2*PI*293.66*t)+sin(2*PI*440*t))/4:s=48000:d=8"
mix_case dialogue-over-dense-score

printf 'Generated six 8-second benchmark cases under %s\n' "$OUTPUT"
