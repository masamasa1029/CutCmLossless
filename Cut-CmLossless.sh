#!/usr/bin/env bash
# Cut-CmLossless.sh
#
# チャプター名が CM の区間を、無劣化（ストリームコピー）で取り除く。
#
# 本編の頭を欠けさせないため、各本編区間は開始直前のキーフレームから
# 始める。そのため CM の末尾が数秒残るが、本編そのものは欠けない。
#
# 処理の流れ:
#   1. ffprobe でチャプターとキーフレーム位置を読む
#      （JSON の解析だけ python3 を使う。Ubuntu 標準で入っている）
#   2. mkvmerge --split parts で、直前のキーフレームから各区間を切り出す
#      （終了位置は次のキーフレームまで進むので CM の頭が少し含まれる）
#   3. ffmpeg -t で各区間をチャプター終了時刻ぴったりに切り詰める
#   4. mkvmerge で区間を結合する
#
# 必要なもの: ffmpeg, ffprobe, mkvmerge (mkvtoolnix), python3
#   Ubuntu: sudo apt install ffmpeg mkvtoolnix
#
# 使い方:
#   ./Cut-CmLossless.sh [--dry-run] [--force] [--keep-temp]
#                       [--cm-pattern REGEX] 入力.mkv [出力.mkv]
#
# 例:
#   ./Cut-CmLossless.sh --dry-run "/path/to/movie.mkv" "/path/to/movie_nocm.mkv"
#   ./Cut-CmLossless.sh "/path/to/movie.mkv" "/path/to/movie_nocm.mkv"

set -euo pipefail

dry_run=0
force_overwrite=0
keep_temp=0
cm_title_pattern='^CM$'
positional_arguments=()

usage() {
    cat <<'EOF'
使い方:
  Cut-CmLossless.sh [--dry-run] [--force] [--keep-temp]
                    [--cm-pattern REGEX] 入力.mkv [出力.mkv]

オプション:
  --dry-run        区間の表だけ表示して、ファイルは書かない
  --force          出力ファイルがあっても上書きする
  --keep-temp      一時区間ファイルを消さずに残す
  --cm-pattern     CM とみなすチャプター名の正規表現（既定: ^CM$）
  -h, --help       この使い方を表示する
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            dry_run=1
            shift
            ;;
        --force)
            force_overwrite=1
            shift
            ;;
        --keep-temp)
            keep_temp=1
            shift
            ;;
        --cm-pattern)
            if [[ $# -lt 2 ]]; then
                echo "--cm-pattern には正規表現が必要です。" >&2
                exit 1
            fi
            cm_title_pattern="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [[ $# -gt 0 ]]; do
                positional_arguments+=("$1")
                shift
            done
            ;;
        -*)
            echo "不明なオプションです: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            positional_arguments+=("$1")
            shift
            ;;
    esac
done

if [[ ${#positional_arguments[@]} -lt 1 || ${#positional_arguments[@]} -gt 2 ]]; then
    usage >&2
    exit 1
fi

input_path="${positional_arguments[0]}"
if [[ ${#positional_arguments[@]} -eq 2 ]]; then
    output_path="${positional_arguments[1]}"
else
    input_directory="$(dirname -- "$input_path")"
    input_filename="$(basename -- "$input_path")"
    input_base_name="${input_filename%.*}"
    output_path="${input_directory}/${input_base_name}_nocm_ffmpeg.mkv"
fi

if [[ ! -f "$input_path" ]]; then
    echo "入力ファイルが見つかりません: $input_path" >&2
    exit 1
fi

if [[ $dry_run -eq 0 && -e "$output_path" && $force_overwrite -eq 0 ]]; then
    echo "出力ファイルが既にあります: $output_path" >&2
    echo "上書きする場合は --force を付けてください。" >&2
    exit 1
fi

for required_tool in ffmpeg ffprobe mkvmerge python3 awk; do
    if ! command -v "$required_tool" >/dev/null 2>&1; then
        echo "$required_tool が見つかりません。" >&2
        echo "Ubuntu の場合は次で入ります: sudo apt install ffmpeg mkvtoolnix" >&2
        exit 1
    fi
done

# 秒数を mkvmerge 用の HH:MM:SS.mmm 形式にする。
format_timestamp() {
    awk -v seconds="$1" 'BEGIN {
        total_ms = int(seconds * 1000 + 0.5)
        hours = int(total_ms / 3600000)
        total_ms -= hours * 3600000
        minutes = int(total_ms / 60000)
        total_ms -= minutes * 60000
        whole_seconds = int(total_ms / 1000)
        milliseconds = total_ms - whole_seconds * 1000
        printf "%02d:%02d:%02d.%03d", hours, minutes, whole_seconds, milliseconds
    }'
}

# mkvmerge は警告で終わると終了コード 1、エラーだと 2 を返す。
# 警告は許容して、エラーだけ失敗として扱う。
run_mkvmerge() {
    local description="$1"
    shift
    local exit_code=0
    mkvmerge "$@" || exit_code=$?
    if [[ $exit_code -eq 1 ]]; then
        echo "警告: ${description} は mkvmerge の警告付きで終わりました。上の出力を確認してください。" >&2
        return 0
    fi
    if [[ $exit_code -ne 0 ]]; then
        echo "エラー: ${description} が終了コード ${exit_code} で失敗しました。" >&2
        return "$exit_code"
    fi
}

temp_directory="$(mktemp -d "${TMPDIR:-/tmp}/cmcut-XXXXXXXX")"
cleanup_temp_directory() {
    if [[ $keep_temp -eq 1 ]]; then
        echo "一時区間ファイルを残しました: $temp_directory"
    else
        rm -rf -- "$temp_directory"
    fi
}
trap cleanup_temp_directory EXIT

echo "入力: $input_path"
echo "出力: $output_path"
echo "チャプターとキーフレーム位置を読んでいます..."

segments_tsv="${temp_directory}/segments.tsv"

# チャプターとキーフレーム位置から区間を計算する。
# 人間向けの表は標準エラーへ、機械向けの TSV は標準出力へ出す。
python3 - "$input_path" "$cm_title_pattern" > "$segments_tsv" <<'PYEOF'
import json
import re
import subprocess
import sys

input_path = sys.argv[1]
cm_title_pattern = re.compile(sys.argv[2], re.IGNORECASE)


def fail(message):
    """エラーメッセージを出して終了する。"""
    print(message, file=sys.stderr)
    sys.exit(1)


def format_time(seconds):
    """秒数を HH:MM:SS.mmm 形式にする。"""
    total_ms = round(seconds * 1000)
    hours, total_ms = divmod(total_ms, 3600000)
    minutes, total_ms = divmod(total_ms, 60000)
    whole_seconds, milliseconds = divmod(total_ms, 1000)
    return f"{hours:02d}:{minutes:02d}:{whole_seconds:02d}.{milliseconds:03d}"


chapter_result = subprocess.run(
    ["ffprobe", "-v", "error", "-show_chapters", "-of", "json", input_path],
    stdout=subprocess.PIPE,
    text=True,
)
if chapter_result.returncode != 0:
    fail("ffprobe でチャプターを読めませんでした。")

all_chapters = json.loads(chapter_result.stdout).get("chapters", [])
if not all_chapters:
    fail("入力ファイルにチャプターがありません。")

program_chapters = []
cm_chapter_count = 0
for chapter in all_chapters:
    chapter_title = chapter.get("tags", {}).get("title", "")
    if cm_title_pattern.search(chapter_title):
        cm_chapter_count += 1
    else:
        program_chapters.append(
            (float(chapter["start_time"]), float(chapter["end_time"]))
        )

if cm_chapter_count == 0:
    fail(f"チャプター名がパターン '{sys.argv[2]}' に一致しませんでした。何も変更していません。")
if not program_chapters:
    fail("全チャプターが CM 判定になりました。残る区間がありません。")

print(
    f"チャプター: 全 {len(all_chapters)} 件、CM {cm_chapter_count} 件、本編 {len(program_chapters)} 件",
    file=sys.stderr,
)
print("映像キーフレームを走査しています（パケットヘッダを1回読みます）...", file=sys.stderr)

keyframe_times = []
keyframe_process = subprocess.Popen(
    [
        "ffprobe", "-v", "error",
        "-select_streams", "v:0",
        "-show_entries", "packet=pts_time,flags",
        "-of", "csv=p=0",
        input_path,
    ],
    stdout=subprocess.PIPE,
    text=True,
)
keyframe_line_pattern = re.compile(r"^([0-9]+(?:\.[0-9]+)?),K")
for line in keyframe_process.stdout:
    match = keyframe_line_pattern.match(line)
    if match:
        keyframe_times.append(float(match.group(1)))
if keyframe_process.wait() != 0:
    fail("ffprobe でキーフレームを走査できませんでした。")
if not keyframe_times:
    fail("映像キーフレームが見つかりませんでした。")

segments = []
previous_chapter_end = None
for segment_number, (chapter_start, chapter_end) in enumerate(program_chapters, start=1):
    # チャプター開始以前で最後のキーフレーム。境界上のキーフレームを
    # 取りこぼさないよう、1ms の許容を付ける。
    actual_start = None
    for keyframe_time in keyframe_times:
        if keyframe_time <= chapter_start + 0.001:
            actual_start = keyframe_time
        else:
            break
    if actual_start is None:
        print(
            f"警告: 区間 {segment_number} は開始前にキーフレームがないため、チャプター開始時刻をそのまま使います。",
            file=sys.stderr,
        )
        actual_start = chapter_start

    if previous_chapter_end is not None and actual_start <= previous_chapter_end:
        fail(
            f"区間 {segment_number} の開始が前の本編チャプター終了以前になります。"
            "間の CM がキーフレーム間隔より短いため、この方法では取り除けません。"
        )
    previous_chapter_end = chapter_end

    cm_tail_seconds = chapter_start - actual_start
    if cm_tail_seconds > 15:
        print(
            f"警告: 区間 {segment_number} はチャプター開始より {cm_tail_seconds:.3f} 秒前から始まります。"
            "この付近はキーフレーム間隔がとても広いです。",
            file=sys.stderr,
        )

    segments.append(
        (
            segment_number,
            chapter_start,
            actual_start,
            cm_tail_seconds,
            chapter_end,
            chapter_end - actual_start,
        )
    )

print("", file=sys.stderr)
print(
    f"{'Number':>6} {'ChapterStart':>12} {'ActualStart':>12} "
    f"{'CmTailSec':>9} {'ChapterEnd':>12} {'SegmentSec':>10}",
    file=sys.stderr,
)
for segment in segments:
    number, chapter_start, actual_start, cm_tail, chapter_end, segment_seconds = segment
    print(
        f"{number:>6} {format_time(chapter_start):>12} {format_time(actual_start):>12} "
        f"{cm_tail:>9.3f} {format_time(chapter_end):>12} {segment_seconds:>10.3f}",
        file=sys.stderr,
    )

expected_total_seconds = sum(segment[5] for segment in segments)
print("", file=sys.stderr)
print(
    f"出力尺の見込み: {format_time(expected_total_seconds)} "
    f"({expected_total_seconds:.3f} 秒、CM 末尾込み)",
    file=sys.stderr,
)

for segment in segments:
    number, chapter_start, actual_start, cm_tail, chapter_end, segment_seconds = segment
    print(
        f"{number}\t{chapter_start:.6f}\t{actual_start:.6f}\t"
        f"{cm_tail:.6f}\t{chapter_end:.6f}\t{segment_seconds:.6f}"
    )
PYEOF

if [[ $dry_run -eq 1 ]]; then
    echo "DryRun: ファイルは書いていません。"
    exit 0
fi

# 手順1: mkvmerge で全区間を1回で切り出す。
# 開始位置は選んだキーフレームの 10ms 前を指定し、mkvmerge の
# 「指定位置以降で最初のキーフレーム」という判定をそのキーフレームに
# 合わせる。終了位置はチャプター終了時刻で、次のキーフレームまで
# 進んだ分は手順2で落とす。
range_texts=()
while IFS=$'\t' read -r segment_number chapter_start actual_start cm_tail_seconds chapter_end segment_seconds; do
    requested_start="$(awk -v seconds="$actual_start" 'BEGIN {
        requested = seconds - 0.01
        if (requested < 0) requested = 0
        printf "%.6f", requested
    }')"
    range_texts+=("$(format_timestamp "$requested_start")-$(format_timestamp "$chapter_end")")
done < "$segments_tsv"

split_specification="parts:$(IFS=,; echo "${range_texts[*]}")"
raw_segment_pattern="${temp_directory}/raw-segment-%02d.mkv"

echo "mkvmerge で区間を切り出しています（ストリームコピー）..."
run_mkvmerge "mkvmerge での区間切り出し" \
    -o "$raw_segment_pattern" \
    --split "$split_specification" \
    --no-chapters \
    "$input_path"

# 手順2: ffmpeg で各区間をチャプター終了時刻ぴったりに切り詰める。
# 区間は actual_start から始まっているので、終了位置は
# segment_seconds 秒地点になる。
trimmed_segment_paths=()
while IFS=$'\t' read -r segment_number chapter_start actual_start cm_tail_seconds chapter_end segment_seconds; do
    printf -v segment_number_padded '%02d' "$segment_number"
    raw_segment_path="${temp_directory}/raw-segment-${segment_number_padded}.mkv"
    if [[ ! -s "$raw_segment_path" ]]; then
        echo "生区間 ${segment_number} が作られていません: $raw_segment_path" >&2
        exit 1
    fi

    trimmed_segment_path="${temp_directory}/trimmed-segment-${segment_number_padded}.mkv"
    echo "区間 ${segment_number} を ${segment_seconds} 秒に切り詰めています..."
    ffmpeg -hide_banner -loglevel warning -y \
        -i "$raw_segment_path" \
        -t "$segment_seconds" \
        -map 0 \
        -map_chapters -1 \
        -c copy \
        "$trimmed_segment_path"

    if [[ ! -s "$trimmed_segment_path" ]]; then
        echo "切り詰めた区間 ${segment_number} が作られていません。" >&2
        exit 1
    fi
    trimmed_segment_paths+=("$trimmed_segment_path")
done < "$segments_tsv"

output_directory="$(dirname -- "$output_path")"
mkdir -p -- "$output_directory"

# 手順3: mkvmerge で区間を結合する。2件目以降は + を付けて追加ではなく
# 追記（append）として扱わせる。
echo "mkvmerge で区間を結合しています（ストリームコピー）..."
join_arguments=(-o "$output_path" --no-chapters)
for index in "${!trimmed_segment_paths[@]}"; do
    if [[ $index -eq 0 ]]; then
        join_arguments+=("${trimmed_segment_paths[$index]}")
    else
        join_arguments+=("+${trimmed_segment_paths[$index]}")
    fi
done
run_mkvmerge "mkvmerge での区間結合" "${join_arguments[@]}"

expected_total_seconds="$(awk -F '\t' '{ total += $6 } END { printf "%.6f", total }' "$segments_tsv")"
actual_duration_seconds="$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$output_path")"
if [[ -n "$actual_duration_seconds" ]]; then
    echo "実際の出力尺: ${actual_duration_seconds} 秒（見込み ${expected_total_seconds} 秒）"
    if awk -v actual="$actual_duration_seconds" -v expected="$expected_total_seconds" \
        'BEGIN { difference = actual - expected; if (difference < 0) difference = -difference; exit !(difference > 1.0) }'; then
        echo "警告: 出力尺が見込みと1秒以上違います。何か消す前に、つなぎ目を確認してください。" >&2
    fi
fi

echo "完了: $output_path"
