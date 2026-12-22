"""Local Mandarin meeting transcription, with recording-scoped speaker IDs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unicodedata

os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", TRANSFORMERS_OFFLINE="1")
os.umask(0o077)
ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / "models"
FFMPEG = next((p for p in (Path.home() / ".local/bin/ffmpeg",
                            Path("/opt/homebrew/bin/ffmpeg"), Path("/usr/local/bin/ffmpeg"))
               if p.is_file() and os.access(p, os.X_OK)), shutil.which("ffmpeg") or "ffmpeg")
UNKNOWN = "待确认"


def report(message):
    print(message, flush=True)


def audio_convert(*args):
    cmd = [str(FFMPEG), "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror", *args]
    result = subprocess.run(cmd, stderr=subprocess.PIPE, text=True)
    if result.returncode:
        raise RuntimeError("音频转换失败，请确认文件已录制完成。 " + result.stderr[-400:])


def label_turns(turns, duration):
    ids = {}
    output = []
    for turn in sorted(turns, key=lambda t: (t["start"], t["end"])):
        start, end = max(0, turn["start"]), min(duration, turn["end"])
        if end <= start:
            continue
        key = turn["speaker"]
        if key not in ids:
            n = len(ids)
            ids[key] = chr(65 + n) if n < 26 else str(n + 1)
        output.append(dict(speaker=ids[key], start=start, end=end))
    return output


def restore_punctuation(text, words):
    # The forced aligner drops punctuation. Keep the ASR text exactly once.
    positions = [i for i, c in enumerate(text)
                 if c == "'" or unicodedata.category(c)[0] in "LN"]
    if "".join(text[i] for i in positions) != "".join(w["text"] for w in words):
        raise ValueError("转写内容与时间戳不匹配，无法可靠标注说话人。")
    positions.append(len(text))
    cursor = start = 0
    for word in words:
        cursor += len(word["text"])
        stop = positions[cursor]
        word["text"] = text[start:stop]
        start = stop


def attribute(words, turns, duration):
    # Process globally ordered words and overlapping speaker turns with a moving window.
    first = 0
    rows = []
    for word in words:
        start = min(duration, max(0.0, word["start"]))
        end = min(duration, max(start, word["end"]))
        middle = (start + end) / 2
        while first < len(turns) and turns[first]["end"] < start - 0.65:
            first += 1
        scores = {}
        for j in range(first, len(turns)):
            t = turns[j]
            if t["start"] > end + 0.65:
                break
            overlap = min(end, t["end"]) - max(start, t["start"])
            distance = max(0, t["start"] - middle, middle - t["end"])
            score = (overlap, -distance)
            who = t["speaker"]
            if who not in scores or score > scores[who]:
                scores[who] = score
        label = max(scores, key=scores.get) if scores else UNKNOWN
        simultaneous = sum(s[0] > 0 for s in scores.values()) > 1
        word.update(start=round(start, 3), end=round(end, 3), speaker=label, overlap=simultaneous)
        last = rows[-1] if rows else None
        if (last and last["speaker"] == label and start - last["end"] < 1.8
                and start - last["start"] < 35
                and not (start - last["start"] > 18 and last["text"].rstrip().endswith(("。","？","！")))):
            last["text"] += word["text"]
            last["end"] = max(last["end"], word["end"])
            last["overlap"] |= simultaneous
        else:
            rows.append(dict(word))
    return rows


def stamp(seconds):
    seconds = int(seconds)
    return f"{seconds // 3600:02}:{seconds // 60 % 60:02}:{seconds % 60:02}"


def format_transcript(data):
    lines = []
    for row in data["segments"]:
        key = row["speaker"]
        name = UNKNOWN if key == UNKNOWN else "发言人 " + key
        note = "（重叠，建议回听）" if row["overlap"] else ""
        lines.append(f'[{stamp(row["start"])}] {name}{note}　{row["text"].strip()}')
    return "\n\n".join(lines) + "\n"


def write_json(path, obj):
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2), encoding="utf-8")


def transcribe(source, dest, count):
    import numpy as np
    from mlx_qwen3_asr import transcribe as recognize

    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".处理中-", dir=dest) as tmp:
        work = Path(tmp)
        pcm = work / "samples.f32"
        before = source.stat()
        report("读取录音")
        audio_convert("-i", str(source), "-map", "0:a:0", "-vn", "-ar", "16000",
                      "-ac", "1", "-f", "f32le", str(pcm))
        after = source.stat()
        if (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
            raise ValueError("录音仍在写入，请在录制完成后重试。")
        if pcm.stat().st_size < 32000:
            raise ValueError("录音太短，请选择有清晰发言的文件。")
        with pcm.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        mode = f"{count}人" if count else "自动"
        folder = dest / f"{source.stem[:50]} · {mode} · {digest[:10]}"
        if folder.exists():
            saved = json.loads((folder / "会议.json").read_text())
            if saved["audio_sha256"] != digest or not (folder / "回听.m4a").is_file():
                raise RuntimeError("已有同名记录不完整，请先检查该文件夹。")
            return folder

        samples = np.memmap(pcm, dtype="<f4", mode="r")
        duration = len(samples) / 16000
        if np.max(samples) - np.min(samples) < 0.0001:
            raise ValueError("录音接近静音，请检查音源。")
        report("区分整场发言人 · " + stamp(duration))
        raw = work / "turns.json"
        result = subprocess.run([str(ROOT / "程序/MeetingDiarize"), str(MODELS / "community-1"),
                                 str(pcm), str(raw), str(count)], capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError("说话人分析未完成。 " + result.stderr[-350:])
        turns = label_turns(json.loads(raw.read_text()), duration)
        if not turns:
            raise ValueError("没有检测到清晰的发言，请检查录音。")
        def progress(event):
            if event["event"] == "chunk_started":
                report(f'转写并对齐时间 · {event["chunk_index"]} / {event["total_chunks"]}')
        result = recognize((samples, 16000), model=str(MODELS / "Qwen3-ASR-1.7B"),
                           language="Chinese", return_timestamps=True, return_chunks=True,
                           forced_aligner=str(MODELS / "Qwen3-ForcedAligner-0.6B"),
                           on_progress=progress, max_new_tokens=1024)
        if result.truncated:
            raise RuntimeError("有片段达到识别长度上限，请分段检查录音。")
        words = result.segments
        if not words:
            raise ValueError("未识别出可对齐的文字。")
        text = "".join(c["text"] for c in result.chunks)
        restore_punctuation(text, words)
        segments = attribute(words, turns, duration)
        report("保存逐字稿与回听音频")
        data = dict(title=source.stem, source=str(source), duration=duration,
                    audio_sha256=digest, speaker_count_hint=count, segments=segments,
                    turns=turns, words=words, asr="Qwen3-ASR-1.7B",
                    aligner="Qwen3-ForcedAligner-0.6B", diarizer="Community-1 / FluidAudio 0.18.7")
        output = work / "result"
        output.mkdir()
        if source.suffix.lower() == ".m4a":
            shutil.copyfile(source, output / "回听.m4a")
        else:
            audio_convert("-f", "f32le", "-ar", "16000", "-ac", "1", "-i", str(pcm),
                          "-c:a", "alac", str(output / "回听.m4a"))
        write_json(output / "会议.json", data)
        write_json(output / "姓名.json", {})
        (output / "原文.txt").write_text(text + "\n")
        (output / "逐字稿.txt").write_text(format_transcript(data))
        output.rename(folder)
        report("CREATED")
        return folder


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("file", type=Path)
    parser.add_argument("--speakers", type=int, default=0)
    parser.add_argument("--output", type=Path, default=ROOT / "会议记录")
    args = parser.parse_args()
    try:
        if args.speakers < 0:
            raise ValueError("人数需为正整数，0 表示自动。")
        destination = transcribe(args.file.resolve(strict=True), args.output.resolve(), args.speakers)
        report("RESULT " + str(destination))
    except Exception as error:
        print(str(error), file=sys.stderr, flush=True)
        sys.exit(1)
