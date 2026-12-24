# CutCmLossless

チャプター名が「CM」の区間を、無劣化（ストリームコピー）で取り除くスクリプト。
denpa 録画のように「CM」と「本編」でチャプターが切られている MKV を想定している。

取得はこのリポジトリのスクリプトをダウンロードするか、
`git clone https://github.com/masamasa1029/CutCmLossless.git` でどうぞ。

## 方式

チャプター境界にキーフレームがない場合、無劣化カットでは境界ぴったりには切れない。
mkvmerge 単体でチャプター時刻を指定すると、開始・終了とも次のキーフレームで切れるため、
本編の頭が数秒欠けて CM の頭が数秒残る。

このスクリプトは逆に寄せる。

1. ffprobe でチャプターと映像キーフレーム位置を読む
2. 本編開始直前のキーフレームから mkvmerge `--split parts` で各区間を切り出す
3. ffmpeg `-t` で各区間をチャプター終了時刻ぴったりに切り詰める（CM の頭を落とす）
4. mkvmerge で区間を結合する

結果として本編は欠けず、各 CM の末尾がキーフレーム間隔の都合で数秒残る。
すべてストリームコピーなので再エンコードはしない。音声・字幕トラックもそのまま残る。
出力のチャプターは既定で付ける。残った CM 末尾に「CM残り」、
本編開始に「本編」のチャプターを付けるので、再生中に次のチャプターへ
飛ぶだけで CM 末尾を飛ばせる。付けたくない場合は `--no-chapters`。
チャプター時刻は、切り詰め後の区間尺を実測して積み上げる。

## ファイル

- `Cut-CmLossless.py` — 本体。Windows / Ubuntu 共通。Python 3 標準ライブラリのみ。

## 必要なもの

- ffmpeg / ffprobe
- mkvmerge（MKVToolNix）
- Python 3

```bash
# Ubuntu
sudo apt install ffmpeg mkvtoolnix
```

```powershell
# Windows
winget install --id MoritzBunkus.MKVToolNix -e
```

Windows では mkvmerge が PATH に無くても
`C:\Program Files\MKVToolNix\mkvmerge.exe` を探す。

## 使い方

```bash
# Ubuntu
python3 Cut-CmLossless.py --dry-run "/path/to/movie.mkv" "/path/to/movie_nocm.mkv"
python3 Cut-CmLossless.py "/path/to/movie.mkv" "/path/to/movie_nocm.mkv"
```

```powershell
# Windows
python Cut-CmLossless.py --dry-run "Z:\library\movie.mkv" "E:\work\movie_nocm.mkv"
python Cut-CmLossless.py "Z:\library\movie.mkv" "E:\work\movie_nocm.mkv"
```

出力先を省略すると、入力と同じフォルダに `_nocm_ffmpeg` を付けた名前で出力する。
まず `--dry-run` で区間表（`CmTailSec` が各つなぎ目で残る CM 末尾の秒数）を確認するのがおすすめ。

### オプション

| オプション | 意味 |
|---|---|
| `--dry-run` | 区間の表だけ表示して、ファイルは書かない |
| `--force` | 出力ファイルがあっても上書きする |
| `--keep-temp` | 一時区間ファイルを消さずに残す |
| `--chapters` / `--no-chapters` | 残った CM 末尾に「CM残り」、本編開始に「本編」のチャプターを付ける／付けない（既定は付ける） |
| `--cm-pattern REGEX` | CM とみなすチャプター名の正規表現（既定 `^CM$`、大文字小文字は区別しない） |


## 注意

- CM がキーフレーム間隔より短いと、区間が前の本編に食い込むためエラーで止まる。
- キーフレーム間隔が極端に広い箇所では、CM 末尾が長く残る（15 秒超で警告）。
- ぴったり切りたい場合は、境界付近だけ再エンコードするか、
  エンコード時にチャプター境界へキーフレームを強制する必要がある。

## 検証状況（2026-12-22）

- py_compile、合成ファイル（H264 + Opus 2 本 + 字幕、チャプター付き）での DryRun、
  偽 mkvmerge での split / join 引数受け渡しまで確認。
  `--chapters` のチャプター時刻計算（実測区間尺の積み上げ）と
  チャプターファイル生成、join への引数受け渡しも偽 mkvmerge で確認。
- 実録画ファイル（AV1 1080p・Opus 2 本・字幕）+ mkvmerge v103.0 で `--chapters` を実行し、
  区間切り出し（分割判定が全区間 ActualStart と一致）・切り詰め・
  チャプター時刻計算まで確認。結合は `--chapter-charset` を
  `--chapters` より前に置く必要があり、逆順で失敗したため修正済み。
  修正後に実ファイルで再実行し、チャプター付き出力の成功を確認済み。

## ライセンス

MIT License です。詳細は [LICENSE](LICENSE) を参照してください。
