#!/usr/bin/env python3
"""Android TV 遥控覆盖守卫（第三批 · 只读报告）。

扫描 `lib/presentation/**/*.dart`（排除公共输入层 `widgets/input/`），逐文件统计：
  · 滚动容器：`ListView(` / `GridView(` / `PageView(` / `CustomScrollView(` /
    `SingleChildScrollView(` 合计 vs 已包裹的 `RemoteScrollable(` 数；
  · 手势点击：`GestureDetector(`（仅统计带 `onTap:` 回调的整句/块内出现；
    纯 `onLongPress*` / `onPan*` / `onDoubleTap` / `onHorizontalDrag*` 等不计入，
    单行写法 `onTap: null` 也不计入）；
  · 可聚焦点击：`InkWell(` vs 焦点环 `FocusRing(` + `maybePanelFocusRing(`。

判定口径（简化但可复跑）：
  * 注释里的示例代码不计入（逐行去掉 `//` 之后的内容；`///` 同理）；
  * 字符串字面量只做粗粒度剥离（把单/双引号内的内容替换为空），避免命中
    文案里的 "ListView(" 字样；
  * "最缺" = `gap` = 滚动容器未覆盖数 + 裸 GestureDetector(onTap) 未覆盖数
    + 裸 InkWell 未覆盖数（三者相加），按 gap 降序取前 N。

退出码：
  * 默认恒为 0（Sliver / 纯手势 / 惰性列表等无法机械包裹，本脚本只是报告）；
  * `--fail-over N`：当任一文件的 gap > N 时返回 1（阈值检查，可选）；
  * `--top N`：表格输出前 N 个最缺文件（默认 15）；
  * `--json`：额外输出 JSON 摘要（便于后续接入 CI）。

纯标准库，无第三方依赖；兼容 Python 3.8+。
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PRESENTATION = ROOT / "lib" / "presentation"
EXCLUDE_PREFIX = "lib/presentation/widgets/input/"

# ── 统计用正则 ────────────────────────────────────────────────────────────
# 构造调用：`Name(` 或 `Name<T>(`（如 `ListView.builder(` / `ListView.separated(` 也要算）。
SCROLL_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("ListView", re.compile(r"\bListView(?:\.\w+)?\s*(?:<[^>]*>)?\s*\(")),
    ("GridView", re.compile(r"\bGridView(?:\.\w+)?\s*(?:<[^>]*>)?\s*\(")),
    ("PageView", re.compile(r"\bPageView(?:\.\w+)?\s*(?:<[^>]*>)?\s*\(")),
    ("CustomScrollView", re.compile(r"\bCustomScrollView\s*\(")),
    ("SingleChildScrollView", re.compile(r"\bSingleChildScrollView\s*\(")),
)
REMOTE_SCROLLABLE = re.compile(r"\bRemoteScrollable\s*\(")
FOCUS_RING = re.compile(r"\b(?:FocusRing|maybePanelFocusRing)\s*\(")
FOCUSABLE_TAP = re.compile(r"\bFocusableTap\s*\(")
INKWELL = re.compile(r"\bInkWell\s*\(")
# GestureDetector 是否"承载整卡点击"：在同一条调用里（括号配对范围内）出现
# `onTap:`（且不是 `onTap: null`）或 `onTapUp:` / `onTapDown:` 等点按类回调。
GESTURE_DETECTOR = re.compile(r"\bGestureDetector\s*\(")
TAP_CALLBACK = re.compile(r"\bon(?:Tap|TapUp|TapDown|TapCancel|SecondaryTap)\s*:")
NULL_TAP = re.compile(r"\bon(?:Tap|TapUp|TapDown|TapCancel|SecondaryTap)\s*:\s*null\b")


def strip_line(raw: str) -> str:
    """去掉行注释与字符串字面量内容（粗粒度，够用）。"""
    line = raw
    # 行注释：不在引号内的 `//`
    out: list[str] = []
    quote: str | None = None
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if quote is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == quote:
                quote = None
                out.append(ch)
            # 字符串内容替换为空
            i += 1
            continue
        if ch == "'" or ch == '"':
            quote = ch
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and line[i + 1] == "/":
            break
        out.append(ch)
        i += 1
    return "".join(out)


def _block_after(text: str, open_paren: int) -> str:
    """返回从 `(` 起配对到的整段调用文本（不配对完整则返回剩余文本）。"""
    depth = 0
    for i in range(open_paren, len(text)):
        ch = text[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren : i + 1]
    return text[open_paren :]


def scan_source(src: str) -> dict[str, int]:
    """扫描单个 Dart 源文本，返回各项计数。"""
    cleaned_lines = [strip_line(line) for line in src.splitlines()]
    cleaned = "\n".join(cleaned_lines)

    scrolls = 0
    for _name, pat in SCROLL_PATTERNS:
        scrolls += len(pat.findall(cleaned))
    remote = len(REMOTE_SCROLLABLE.findall(cleaned))
    rings = len(FOCUS_RING.findall(cleaned))
    focusable = len(FOCUSABLE_TAP.findall(cleaned))
    inkwells = len(INKWELL.findall(cleaned))

    # GestureDetector：逐个配对括号，看调用体内是否有点按回调。
    gesture_all = 0
    gesture_tap = 0
    for m in GESTURE_DETECTOR.finditer(cleaned):
        open_at = m.end() - 1
        block = _block_after(cleaned, open_at)
        gesture_all += 1
        if TAP_CALLBACK.search(block) and not (
            NULL_TAP.search(block) and not TAP_CALLBACK.search(NULL_TAP.sub("", block))
        ):
            gesture_tap += 1

    scroll_gap = max(0, scrolls - remote)
    ink_gap = max(0, inkwells - rings)
    gap = scroll_gap + gesture_tap + ink_gap
    return {
        "scrolls": scrolls,
        "remote": remote,
        "scroll_gap": scroll_gap,
        "gesture_all": gesture_all,
        "gesture_tap": gesture_tap,
        "inkwell": inkwells,
        "focus_ring": rings,
        "focusable_tap": focusable,
        "ink_gap": ink_gap,
        "gap": gap,
    }


def dart_files() -> list[pathlib.Path]:
    if not PRESENTATION.exists():
        return []
    out: list[pathlib.Path] = []
    for p in sorted(PRESENTATION.rglob("*.dart")):
        rel = p.relative_to(ROOT).as_posix()
        if rel.startswith(EXCLUDE_PREFIX):
            continue
        out.append(p)
    return out


def _pct(n: int, d: int) -> str:
    if d <= 0:
        return "-"
    return f"{n * 100.0 / d:.0f}%"


def run_scan(top: int, fail_over: int | None, as_json: bool) -> int:
    files = dart_files()
    rows: list[tuple[str, dict[str, int]]] = []
    totals: dict[str, int] = {
        "scrolls": 0,
        "remote": 0,
        "scroll_gap": 0,
        "gesture_all": 0,
        "gesture_tap": 0,
        "inkwell": 0,
        "focus_ring": 0,
        "focusable_tap": 0,
        "ink_gap": 0,
        "gap": 0,
    }
    for path in files:
        rel = path.relative_to(ROOT).as_posix()
        try:
            src = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        counts = scan_source(src)
        for k in totals:
            totals[k] += counts[k]
        rows.append((rel, counts))

    rows.sort(key=lambda item: (-item[1]["gap"], -item[1]["scrolls"], item[0]))

    if as_json:
        payload = {
            "files": len(files),
            "totals": totals,
            "top": [
                {"file": rel, **counts}
                for rel, counts in rows[:top]
                if counts["gap"] > 0
            ],
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0

    print(
        f"== Android TV 遥控覆盖报告（{len(files)} 个文件，已排除 widgets/input/）=="
    )
    print(
        "口径：滚动容器=ListView/GridView/PageView/CustomScrollView/"
        "SingleChildScrollView 合计 vs RemoteScrollable；"
        "手势点击=带 onTap 的 GestureDetector；InkWell vs FocusRing+maybePanelFocusRing"
    )
    print(
        f"合计：滚动容器 {totals['scrolls']} / RemoteScrollable {totals['remote']}"
        f"（裸差 {totals['scroll_gap']}）｜"
        f"GestureDetector(onTap) {totals['gesture_tap']}/{totals['gesture_all']}｜"
        f"InkWell {totals['inkwell']} vs 焦点环 {totals['focus_ring']}"
        f"（裸差 {totals['ink_gap']}）｜FocusableTap {totals['focusable_tap']}"
    )
    print()
    header = (
        f"{'#':>3}  {'gap':>3}  {'滚动(包/总)':>12}  {'滚动差':>6}  "
        f"{'GD(onTap)':>9}  {'Ink(环/总)':>10}  {'Ink差':>5}  {'FTap':>4}  文件"
    )
    print(header)
    print("-" * len(header))
    shown = 0
    for rel, c in rows:
        if c["gap"] <= 0:
            continue
        shown += 1
        if shown > top:
            break
        short = rel.replace("lib/presentation/", "")
        print(
            f"{shown:>3}  {c['gap']:>3}  "
            f"{c['remote']:>5}/{c['scrolls']:<6}  {c['scroll_gap']:>6}  "
            f"{c['gesture_tap']:>9}  "
            f"{c['focus_ring']:>4}/{c['inkwell']:<5}  {c['ink_gap']:>5}  "
            f"{c['focusable_tap']:>4}  {short}"
        )
    if shown == 0:
        print("（没有 gap > 0 的文件）")
    print()
    print(
        f"说明：gap = 滚动未覆盖 + 裸 GestureDetector(onTap) + 裸 InkWell"
        f"（纯 onLongPress/onPan/onDoubleTap 手势不计入）。仅报告，默认不阻断。"
        f"本仓 RemoteScrollable {totals['remote']} 个 / 滚动容器 {totals['scrolls']} 个"
        f"（按文件分别计数，一个 RemoteScrollable 可包多个滚动容器）。"
    )

    if fail_over is not None:
        over = [(rel, c["gap"]) for rel, c in rows if c["gap"] > fail_over]
        if over:
            print(
                f"\n❌ --fail-over {fail_over}：{len(over)} 个文件 gap 超阈值："
                + ", ".join(f"{rel}({g})" for rel, g in over[:10])
            )
            return 1
        print(f"\n✅ --fail-over {fail_over}：无文件超过阈值")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        description="Android TV 遥控覆盖守卫（只读报告；默认恒返回 0）"
    )
    parser.add_argument(
        "--top", type=int, default=15, help="表格显示最缺的前 N 个文件（默认 15）"
    )
    parser.add_argument(
        "--fail-over",
        type=int,
        default=None,
        metavar="N",
        help="阈值检查：任一文件 gap > N 时返回 1（默认不检查、恒 0）",
    )
    parser.add_argument(
        "--json", action="store_true", help="输出 JSON 摘要（便于 CI 接入）"
    )
    args = parser.parse_args(argv)
    return run_scan(top=max(0, args.top), fail_over=args.fail_over, as_json=args.json)


if __name__ == "__main__":
    # Windows 控制台默认 GBK，避免 emoji / 中文表格触发 UnicodeEncodeError。
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    sys.exit(main(sys.argv[1:]))
