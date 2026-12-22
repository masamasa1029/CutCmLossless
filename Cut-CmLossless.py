#!/usr/bin/env python3
"""Cut-CmLossless.py

チャプター名が CM の区間を、無劣化（ストリームコピー）で取り除く。

本編の頭を欠けさせないため、各本編区間は開始直前のキーフレームから
始める。そのため CM の末尾が数秒残るが、本編そのものは欠けない。

処理の流れ:
    1. ffprobe でチャプターとキーフレーム位置を読む
    2. mkvmerge --split parts で、直前のキーフレームから各区間を切り出す
       （終了位置は次のキーフレームまで進むので CM の頭が少し含まれる）
    3. ffmpeg -t で各区間をチャプター終了時刻ぴったりに切り詰める
    4. mkvmerge で区間を結合する

Windows と Ubuntu の両方で動く。必要なものは ffmpeg、ffprobe、mkvmerge。
    Ubuntu:  sudo apt install ffmpeg mkvtoolnix
    Windows: winget install --id MoritzBunkus.MKVToolNix -e
             （PATH に無くても C:\\Program Files\\MKVToolNix を探す）

残った CM 末尾に「CM残り」、本編開始に「本編」のチャプターを付けるのが
既定。再生中に次のチャプターへ飛ぶだけで CM 末尾を飛ばせる。
チャプターが不要な場合は --no-chapters を付ける。

使い方:
    python3 Cut-CmLossless.py [--dry-run] [--force] [--keep-temp]
                              [--chapters | --no-chapters]
                              [--cm-pattern REGEX] 入力.mkv [出力.mkv]

例:
    python3 Cut-CmLossless.py --dry-run "/path/to/movie.mkv" "/path/to/movie_nocm.mkv"
    python3 Cut-CmLossless.py "/path/to/movie.mkv" "/path/to/movie_nocm.mkv"

用語ガイド:
    CM          チャプター名が CM の区間。取り除く対象。
    キーフレーム 単体で復号できる映像フレーム。無劣化カットの開始位置は
                ここでしか切れない。
    ストリームコピー 再エンコードせず、圧縮済みデータをそのまま複写すること。
"""

import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path


@dataclass
class Segment:
    """残す本編区間ひとつ分の情報。時刻はすべて秒。"""

    number: int
    chapter_start: float
    actual_start: float
    chapter_end: float

    @property
    def cm_tail_seconds(self):
        """この区間の頭に残る CM 末尾の秒数。"""
        return self.chapter_start - self.actual_start

    @property
    def segment_seconds(self):
        """切り詰め後の区間の長さ（秒）。"""
        return self.chapter_end - self.actual_start


class CutCmError(Exception):
    """利用者に見せて終了すべきエラー。"""


def format_time(seconds):
    """秒数を HH:MM:SS.mmm 形式の文字列にする。"""
    total_milliseconds = round(seconds * 1000)
    hours, total_milliseconds = divmod(total_milliseconds, 3600000)
    minutes, total_milliseconds = divmod(total_milliseconds, 60000)
    whole_seconds, milliseconds = divmod(total_milliseconds, 1000)
    return f"{hours:02d}:{minutes:02d}:{whole_seconds:02d}.{milliseconds:03d}"


def find_tool(tool_name, windows_fallback_paths=()):
    """外部ツールの実行ファイルパスを探す。見つからなければ None。"""
    found_path = shutil.which(tool_name)
    if found_path:
        return found_path
    for fallback_path in windows_fallback_paths:
        if Path(fallback_path).is_file():
            return fallback_path
    return None


def find_required_tools(need_processing_tools):
    """必要な外部ツールを探して、名前からパスへの辞書を返す。

    DryRun では ffprobe だけあれば足りるので、その場合は
    ffmpeg と mkvmerge を必須にしない。
    """
    tool_paths = {"ffprobe": find_tool("ffprobe")}
    if need_processing_tools:
        tool_paths["ffmpeg"] = find_tool("ffmpeg")
        tool_paths["mkvmerge"] = find_tool(
            "mkvmerge",
            windows_fallback_paths=[r"C:\Program Files\MKVToolNix\mkvmerge.exe"],
        )

    missing_tools = [name for name, path in tool_paths.items() if not path]
    if missing_tools:
        raise CutCmError(
            f"{', '.join(missing_tools)} が見つかりません。\n"
            "Ubuntu:  sudo apt install ffmpeg mkvtoolnix\n"
            "Windows: winget install --id MoritzBunkus.MKVToolNix -e"
        )
    return tool_paths


def read_chapters(ffprobe_path, input_path, cm_title_pattern):
    """チャプターを読み、本編区間（開始秒, 終了秒）のリストと CM 件数を返す。"""
    probe_result = subprocess.run(
        [ffprobe_path, "-v", "error", "-show_chapters", "-of", "json", str(input_path)],
        stdout=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if probe_result.returncode != 0:
        raise CutCmError("ffprobe でチャプターを読めませんでした。")

    all_chapters = json.loads(probe_result.stdout).get("chapters", [])
    if not all_chapters:
        raise CutCmError("入力ファイルにチャプターがありません。")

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
        raise CutCmError(
            f"チャプター名がパターン '{cm_title_pattern.pattern}' に一致しませんでした。"
            "何も変更していません。"
        )
    if not program_chapters:
        raise CutCmError("全チャプターが CM 判定になりました。残る区間がありません。")

    print(
        f"チャプター: 全 {len(all_chapters)} 件、CM {cm_chapter_count} 件、"
        f"本編 {len(program_chapters)} 件"
    )
    return program_chapters


def read_keyframe_times(ffprobe_path, input_path):
    """映像パケットを走査して、キーフレーム時刻（秒）のリストを返す。"""
    print("映像キーフレームを走査しています（パケットヘッダを1回読みます）...")
    keyframe_times = []
    keyframe_process = subprocess.Popen(
        [
            ffprobe_path, "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "packet=pts_time,flags",
            "-of", "csv=p=0",
            str(input_path),
        ],
        stdout=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    keyframe_line_pattern = re.compile(r"^([0-9]+(?:\.[0-9]+)?),K")
    for line in keyframe_process.stdout:
        match = keyframe_line_pattern.match(line)
        if match:
            keyframe_times.append(float(match.group(1)))
    if keyframe_process.wait() != 0:
        raise CutCmError("ffprobe でキーフレームを走査できませんでした。")
    if not keyframe_times:
        raise CutCmError("映像キーフレームが見つかりませんでした。")
    return keyframe_times


def build_segments(program_chapters, keyframe_times):
    """本編チャプターごとに、直前のキーフレームから始まる区間を作る。"""
    segments = []
    previous_chapter_end = None
    for segment_number, (chapter_start, chapter_end) in enumerate(
        program_chapters, start=1
    ):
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
                f"警告: 区間 {segment_number} は開始前にキーフレームがないため、"
                "チャプター開始時刻をそのまま使います。"
            )
            actual_start = chapter_start

        if previous_chapter_end is not None and actual_start <= previous_chapter_end:
            raise CutCmError(
                f"区間 {segment_number} の開始が前の本編チャプター終了以前になります。"
                "間の CM がキーフレーム間隔より短いため、この方法では取り除けません。"
            )
        previous_chapter_end = chapter_end

        segment = Segment(
            number=segment_number,
            chapter_start=chapter_start,
            actual_start=actual_start,
            chapter_end=chapter_end,
        )
        if segment.cm_tail_seconds > 15:
            print(
                f"警告: 区間 {segment_number} はチャプター開始より "
                f"{segment.cm_tail_seconds:.3f} 秒前から始まります。"
                "この付近はキーフレーム間隔がとても広いです。"
            )
        segments.append(segment)
    return segments


def print_segment_table(segments):
    """区間の一覧と、出力尺の見込みを表示する。"""
    print()
    print(
        f"{'Number':>6} {'ChapterStart':>12} {'ActualStart':>12} "
        f"{'CmTailSec':>9} {'ChapterEnd':>12} {'SegmentSec':>10}"
    )
    for segment in segments:
        print(
            f"{segment.number:>6} {format_time(segment.chapter_start):>12} "
            f"{format_time(segment.actual_start):>12} "
            f"{segment.cm_tail_seconds:>9.3f} "
            f"{format_time(segment.chapter_end):>12} "
            f"{segment.segment_seconds:>10.3f}"
        )
    expected_total_seconds = sum(segment.segment_seconds for segment in segments)
    print()
    print(
        f"出力尺の見込み: {format_time(expected_total_seconds)} "
        f"({expected_total_seconds:.3f} 秒、CM 末尾込み)"
    )
    return expected_total_seconds


def run_mkvmerge(mkvmerge_path, arguments, description):
    """mkvmerge を実行する。終了コード 1 の警告は許容し、2 以上は失敗。"""
    exit_code = subprocess.run([mkvmerge_path, *arguments]).returncode
    if exit_code == 1:
        print(
            f"警告: {description} は mkvmerge の警告付きで終わりました。"
            "上の出力を確認してください。"
        )
        return
    if exit_code != 0:
        raise CutCmError(
            f"{description} が終了コード {exit_code} で失敗しました。"
        )


def split_segments(mkvmerge_path, input_path, segments, temp_directory):
    """手順1: mkvmerge で全区間を1回で切り出す。

    開始位置は選んだキーフレームの 10ms 前を指定し、mkvmerge の
    「指定位置以降で最初のキーフレーム」という判定をそのキーフレームに
    合わせる。終了位置はチャプター終了時刻で、次のキーフレームまで
    進んだ分は手順2で落とす。
    """
    range_texts = []
    for segment in segments:
        requested_start = max(0.0, segment.actual_start - 0.01)
        range_texts.append(
            f"{format_time(requested_start)}-{format_time(segment.chapter_end)}"
        )
    split_specification = "parts:" + ",".join(range_texts)
    raw_segment_pattern = str(temp_directory / "raw-segment-%02d.mkv")

    print("mkvmerge で区間を切り出しています（ストリームコピー）...")
    run_mkvmerge(
        mkvmerge_path,
        [
            "-o", raw_segment_pattern,
            "--split", split_specification,
            "--no-chapters",
            str(input_path),
        ],
        "mkvmerge での区間切り出し",
    )

    raw_segment_paths = []
    for segment in segments:
        raw_segment_path = temp_directory / f"raw-segment-{segment.number:02d}.mkv"
        if not raw_segment_path.is_file() or raw_segment_path.stat().st_size == 0:
            raise CutCmError(
                f"生区間 {segment.number} が作られていません: {raw_segment_path}"
            )
        raw_segment_paths.append(raw_segment_path)
    return raw_segment_paths


def trim_segments(ffmpeg_path, segments, raw_segment_paths, temp_directory):
    """手順2: ffmpeg で各区間をチャプター終了時刻ぴったりに切り詰める。

    区間は actual_start から始まっているので、終了位置は
    segment_seconds 秒地点になる。
    """
    trimmed_segment_paths = []
    for segment, raw_segment_path in zip(segments, raw_segment_paths):
        trimmed_segment_path = (
            temp_directory / f"trimmed-segment-{segment.number:02d}.mkv"
        )
        print(
            f"区間 {segment.number} を {segment.segment_seconds:.3f} 秒に"
            "切り詰めています..."
        )
        trim_result = subprocess.run(
            [
                ffmpeg_path, "-hide_banner", "-loglevel", "warning", "-y",
                "-i", str(raw_segment_path),
                "-t", f"{segment.segment_seconds:.6f}",
                "-map", "0",
                "-map_chapters", "-1",
                "-c", "copy",
                str(trimmed_segment_path),
            ]
        )
        if trim_result.returncode != 0:
            raise CutCmError(
                f"区間 {segment.number} の切り詰めが終了コード "
                f"{trim_result.returncode} で失敗しました。"
            )
        if (
            not trimmed_segment_path.is_file()
            or trimmed_segment_path.stat().st_size == 0
        ):
            raise CutCmError(
                f"切り詰めた区間 {segment.number} が作られていません。"
            )
        trimmed_segment_paths.append(trimmed_segment_path)
    return trimmed_segment_paths


def probe_duration_seconds(ffprobe_path, media_path):
    """ファイルの尺（秒）を ffprobe で測る。測れなければ None。"""
    duration_result = subprocess.run(
        [
            ffprobe_path, "-v", "error",
            "-show_entries", "format=duration",
            "-of", "default=noprint_wrappers=1:nokey=1",
            str(media_path),
        ],
        stdout=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    duration_text = duration_result.stdout.strip()
    if not duration_text:
        return None
    return float(duration_text)


def build_chapter_entries(segments, segment_durations):
    """出力側のチャプター一覧（時刻秒, 名前）を作る。

    segment_durations は各区間の尺。本実行では切り詰め後の区間ファイルの
    実測値、DryRun では計算値を渡す。結合位置はパケット境界の分だけ
    計算値からずれることがあるため、実測値の積み上げが正確になる。

    CM 末尾がほぼ無い区間（0.05 秒以下）には CM残りチャプターを付けない。
    名前を「CM」ではなく「CM残り」にするのは、出力ファイルをもう一度
    このスクリプトに掛けたときに CM 判定されないようにするため。
    """
    chapter_entries = []
    segment_offset_seconds = 0.0
    for segment, segment_duration in zip(segments, segment_durations):
        if segment.cm_tail_seconds > 0.05:
            chapter_entries.append((segment_offset_seconds, "CM残り"))
            chapter_entries.append(
                (segment_offset_seconds + segment.cm_tail_seconds, "本編")
            )
        else:
            chapter_entries.append((segment_offset_seconds, "本編"))
        segment_offset_seconds += segment_duration
    return chapter_entries


def print_chapter_entries(chapter_entries):
    """チャプター一覧を表示する。"""
    print()
    print("チャプター:")
    for chapter_time, chapter_name in chapter_entries:
        print(f"  {format_time(chapter_time)} {chapter_name}")


def write_chapter_file(chapter_entries, chapter_file_path):
    """mkvmerge の単純チャプター形式でチャプターファイルを書く。"""
    chapter_lines = []
    for chapter_number, (chapter_time, chapter_name) in enumerate(
        chapter_entries, start=1
    ):
        chapter_lines.append(
            f"CHAPTER{chapter_number:02d}={format_time(chapter_time)}"
        )
        chapter_lines.append(f"CHAPTER{chapter_number:02d}NAME={chapter_name}")
    chapter_file_path.write_text(
        "\n".join(chapter_lines) + "\n", encoding="utf-8"
    )


def join_segments(
    mkvmerge_path, trimmed_segment_paths, output_path, chapter_file_path=None
):
    """手順3: mkvmerge で区間を結合する。

    2件目以降は + を付けて、追加ではなく追記（append）として扱わせる。
    chapter_file_path があればそのチャプターを付け、無ければ付けない。
    """
    print("mkvmerge で区間を結合しています（ストリームコピー）...")
    join_arguments = ["-o", str(output_path)]
    if chapter_file_path is not None:
        # mkvmerge は --chapter-charset を --chapters より前に置く必要がある
        # （v103.0 で実測。逆順だと終了コード 2 で失敗する）。
        join_arguments += [
            "--chapter-charset", "UTF-8",
            "--chapters", str(chapter_file_path),
        ]
    else:
        join_arguments.append("--no-chapters")
    for index, trimmed_segment_path in enumerate(trimmed_segment_paths):
        if index == 0:
            join_arguments.append(str(trimmed_segment_path))
        else:
            join_arguments.append(f"+{trimmed_segment_path}")
    run_mkvmerge(mkvmerge_path, join_arguments, "mkvmerge での区間結合")


def verify_output_duration(ffprobe_path, output_path, expected_total_seconds):
    """実際の出力尺を測って、見込みと大きく違う場合は警告する。"""
    actual_duration_seconds = probe_duration_seconds(ffprobe_path, output_path)
    if actual_duration_seconds is None:
        return
    print(
        f"実際の出力尺: {actual_duration_seconds:.3f} 秒"
        f"（見込み {expected_total_seconds:.3f} 秒）"
    )
    if abs(actual_duration_seconds - expected_total_seconds) > 1.0:
        print(
            "警告: 出力尺が見込みと1秒以上違います。"
            "何か消す前に、つなぎ目を確認してください。"
        )


def parse_arguments():
    """コマンドライン引数を解釈する。"""
    argument_parser = argparse.ArgumentParser(
        description="チャプター名が CM の区間を無劣化で取り除く。"
        "本編は欠けず、CM の末尾が数秒残る。"
    )
    argument_parser.add_argument("input_path", help="入力 MKV ファイル")
    argument_parser.add_argument(
        "output_path",
        nargs="?",
        help="出力 MKV ファイル（省略時は入力名に _nocm_ffmpeg を付ける）",
    )
    argument_parser.add_argument(
        "--dry-run",
        action="store_true",
        help="区間の表だけ表示して、ファイルは書かない",
    )
    argument_parser.add_argument(
        "--force",
        action="store_true",
        help="出力ファイルがあっても上書きする",
    )
    argument_parser.add_argument(
        "--keep-temp",
        action="store_true",
        help="一時区間ファイルを消さずに残す",
    )
    argument_parser.add_argument(
        "--chapters",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="残った CM 末尾に「CM残り」、本編開始に「本編」のチャプターを付ける"
        "（既定。付けない場合は --no-chapters）",
    )
    argument_parser.add_argument(
        "--cm-pattern",
        default="^CM$",
        help="CM とみなすチャプター名の正規表現（既定: ^CM$）",
    )
    return argument_parser.parse_args()


def main():
    """全体の流れ。成功したら 0、失敗したら 1 を返す。"""
    arguments = parse_arguments()
    input_path = Path(arguments.input_path)
    if arguments.output_path:
        output_path = Path(arguments.output_path)
    else:
        output_path = input_path.with_name(
            f"{input_path.stem}_nocm_ffmpeg{input_path.suffix}"
        )

    try:
        if not input_path.is_file():
            raise CutCmError(f"入力ファイルが見つかりません: {input_path}")
        if (
            not arguments.dry_run
            and output_path.exists()
            and not arguments.force
        ):
            raise CutCmError(
                f"出力ファイルが既にあります: {output_path}\n"
                "上書きする場合は --force を付けてください。"
            )

        tool_paths = find_required_tools(
            need_processing_tools=not arguments.dry_run
        )
        cm_title_pattern = re.compile(arguments.cm_pattern, re.IGNORECASE)

        print(f"入力: {input_path}")
        print(f"出力: {output_path}")
        print("チャプターとキーフレーム位置を読んでいます...")

        program_chapters = read_chapters(
            tool_paths["ffprobe"], input_path, cm_title_pattern
        )
        keyframe_times = read_keyframe_times(tool_paths["ffprobe"], input_path)
        segments = build_segments(program_chapters, keyframe_times)
        expected_total_seconds = print_segment_table(segments)

        if arguments.chapters and arguments.dry_run:
            # DryRun では区間ファイルが無いので、計算値で積み上げる。
            planned_durations = [
                segment.segment_seconds for segment in segments
            ]
            print_chapter_entries(
                build_chapter_entries(segments, planned_durations)
            )

        if arguments.dry_run:
            print("DryRun: ファイルは書いていません。")
            return 0

        temp_directory = Path(tempfile.mkdtemp(prefix="cmcut-"))
        try:
            raw_segment_paths = split_segments(
                tool_paths["mkvmerge"], input_path, segments, temp_directory
            )
            trimmed_segment_paths = trim_segments(
                tool_paths["ffmpeg"], segments, raw_segment_paths, temp_directory
            )
            chapter_file_path = None
            if arguments.chapters:
                # 結合位置のずれを避けるため、切り詰め後の区間尺を実測する。
                measured_durations = []
                for segment, trimmed_segment_path in zip(
                    segments, trimmed_segment_paths
                ):
                    measured_duration = probe_duration_seconds(
                        tool_paths["ffprobe"], trimmed_segment_path
                    )
                    if measured_duration is None:
                        measured_duration = segment.segment_seconds
                    measured_durations.append(measured_duration)
                chapter_entries = build_chapter_entries(
                    segments, measured_durations
                )
                print_chapter_entries(chapter_entries)
                chapter_file_path = temp_directory / "chapters.txt"
                write_chapter_file(chapter_entries, chapter_file_path)

            output_path.parent.mkdir(parents=True, exist_ok=True)
            join_segments(
                tool_paths["mkvmerge"],
                trimmed_segment_paths,
                output_path,
                chapter_file_path,
            )
        finally:
            if arguments.keep_temp:
                print(f"一時区間ファイルを残しました: {temp_directory}")
            else:
                shutil.rmtree(temp_directory, ignore_errors=True)

        verify_output_duration(
            tool_paths["ffprobe"], output_path, expected_total_seconds
        )
        print(f"完了: {output_path}")
        return 0
    except CutCmError as error:
        print(str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
