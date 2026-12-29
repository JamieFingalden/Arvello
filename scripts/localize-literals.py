"""检查 Swift 源码里尚未本地化的中文字符串。

用法：uv run scripts/localize-literals.py <源码目录> <stringsdata 目录> [--write]
仅用于迁移，编译器已提取的字面量不重复处理。写入前须检查候选项，
尤其是命令、日志、提示词、枚举原始值和其他不能随语言变化的数据。
"""

import glob
import json
import os
import re
import sys

CJK = re.compile(r"[\u3400-\u9fff\uff00-\uffef\u3000-\u303f]")

# 根据前缀排除数据、比较、日志及已本地化文案。
SKIP_BEFORE = [
    (re.compile(r"String\(localized:\s*$"), "already-localized"),
    (re.compile(r"LocalizedStringKey\(\s*$"), "already-localized"),
    (re.compile(r"LocalizedStringResource\(\s*$"), "already-localized"),
    (re.compile(r"verbatim:\s*$"), "verbatim"),
    (re.compile(r"(?:^|[\s,{(])case\s+[A-Za-z_]\w*\s*=\s*$"), "enum-raw-value"),
    (re.compile(r"(?:^|\s)case\s+(?:let\s+\w+\s+where\s+.*)?$"), "switch-pattern"),
    (re.compile(r"(?:==|!=|~=)\s*$"), "comparison"),
    (re.compile(r"\.(?:contains|hasPrefix|hasSuffix|range|firstRange|starts)\((?:of:\s*|with:\s*)?$"), "comparison"),
    (re.compile(r"replacingOccurrences\(of:\s*$"), "comparison"),
    (re.compile(r"\b(?:NSLog|print|debugPrint|os_log|fatalError|precondition|preconditionFailure|assert|assertionFailure)\((?:[^()]*,\s*)?$"), "log"),
    (re.compile(r"\blogger\.\w+\(\s*$"), "log"),
    (re.compile(r"debugDescription:\s*$"), "log"),
]
# 根据后缀排除比较和分支匹配。
SKIP_AFTER = [
    (re.compile(r"^\s*(?:==|!=)"), "comparison"),
    (re.compile(r"^\s*:\s*$"), "switch-pattern"),
]


def scan_literals(text):
    """返回外层字面量的起止位置和多行或原始字符串标记。"""
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if text.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if text.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            continue
        if c == "#" and re.match(r'#+"', text[i:]):
            hashes = re.match(r"#+", text[i:]).group(0)
            start = i
            i += len(hashes)
            multi = text.startswith('"""', i)
            close = ('"""' if multi else '"') + hashes
            i += 3 if multi else 1
            j = text.find(close, i)
            i = n if j < 0 else j + len(close)
            yield start, i, True
            continue
        if c == '"':
            start = i
            if text.startswith('"""', i):
                i = skip_string(text, i + 3, '"""')
                yield start, i, True
            else:
                i = skip_string(text, i + 1, '"')
                yield start, i, False
            continue
        i += 1


def skip_string(text, i, close):
    """跳过嵌套插值，返回字符串结束符之后的位置。"""
    n = len(text)
    while i < n:
        if text[i] == "\\":
            if i + 1 < n and text[i + 1] == "(":
                i = skip_interpolation(text, i + 2)
                continue
            i += 2
            continue
        if text.startswith(close, i):
            return i + len(close)
        i += 1
    return n


def skip_interpolation(text, i):
    depth, n = 1, len(text)
    while i < n and depth:
        c = text[i]
        if c == '"':
            if text.startswith('"""', i):
                i = skip_string(text, i + 3, '"""')
            else:
                i = skip_string(text, i + 1, '"')
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        i += 1
    return i


def line_col(text, offset, line_starts):
    lo, hi = 0, len(line_starts) - 1
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if line_starts[mid] <= offset:
            lo = mid
        else:
            hi = mid - 1
    return lo + 1, offset - line_starts[lo] + 1


def load_extracted(stringsdata_dir):
    located = {}
    for path in glob.glob(os.path.join(stringsdata_dir, "*.stringsdata")):
        data = json.load(open(path, encoding="utf-8"))
        source = os.path.realpath(data["source"])
        for table in data.get("tables", {}).values():
            for item in table:
                loc = item["location"]
                located.setdefault(source, set()).add((loc["startingLine"], loc["startingColumn"]))
    return located


def literal_has_cjk_outside_interpolation(literal):
    body, i, out = literal[1:-1], 0, []
    while i < len(body):
        if body[i] == "\\" and i + 1 < len(body) and body[i + 1] == "(":
            i = skip_interpolation(body, i + 2)
            continue
        out.append(body[i])
        i += 1
    return bool(CJK.search("".join(out)))


def main():
    sources_dir, stringsdata_dir = sys.argv[1], sys.argv[2]
    write = "--write" in sys.argv
    extracted = load_extracted(stringsdata_dir)
    totals = {}
    skipped_report = []
    for path in sorted(glob.glob(os.path.join(sources_dir, "**", "*.swift"), recursive=True)):
        if os.path.basename(path) in {
            "AIUsageLog.swift", "AIReviewAutomation.swift", "CommitPromptBuilder.swift",
            "TagMessageGenerator.swift", "PullRequestPromptBuilder.swift", "PullRequestReviewGenerator.swift",
            "Doctor.swift", "ArvelloCLI.swift", "main.swift",
        }:
            continue
        real = os.path.realpath(path)
        text = open(path, encoding="utf-8").read()
        line_starts = [0] + [m.end() for m in re.finditer("\n", text)]
        known = extracted.get(real, set())
        edits = []
        for start, end, special in scan_literals(text):
            literal = text[start:end]
            if not CJK.search(literal):
                continue
            line, col = line_col(text, start, line_starts)
            if special:
                totals["multiline-or-raw"] = totals.get("multiline-or-raw", 0) + 1
                skipped_report.append((path, line, "multiline-or-raw", literal[:60]))
                continue
            if not literal_has_cjk_outside_interpolation(literal):
                continue
            if (line, col) in known:
                totals["swiftui-key"] = totals.get("swiftui-key", 0) + 1
                continue
            before = text[line_starts[line - 1]:start]
            after_end = text.find("\n", end)
            after = text[end:after_end if after_end >= 0 else len(text)]
            if any(marker in before for marker in ("check = ", "trigger: ", "operation: ", "case all = ")):
                continue
            reason = next((r for pat, r in SKIP_BEFORE if pat.search(before)), None)
            reason = reason or next((r for pat, r in SKIP_AFTER if pat.search(after)), None)
            if reason:
                totals[reason] = totals.get(reason, 0) + 1
                if reason not in ("already-localized", "verbatim"):
                    skipped_report.append((path, line, reason, literal[:60]))
                continue
            totals["wrapped"] = totals.get("wrapped", 0) + 1
            if not write:
                print(f"待检查 {path}:{line}  {literal[:60]}")
            edits.append((start, end))
        if write and edits:
            for start, end in reversed(edits):
                text = text[:start] + "String(localized: " + text[start:end] + ")" + text[end:]
            open(path, "w", encoding="utf-8").write(text)
    print(json.dumps(totals, ensure_ascii=False, sort_keys=True))
    for path, line, reason, snippet in skipped_report:
        print(f"{reason:18} {path}:{line}  {snippet}")


if __name__ == "__main__":
    main()
