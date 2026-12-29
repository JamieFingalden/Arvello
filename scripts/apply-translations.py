"""导入或校验英文翻译，确保占位符数量、位置和类型一致。

用法：uv run scripts/apply-translations.py <文案目录> <翻译 JSON 文件或 --check>
每个 JSON 文件用中文原文作键、英文作值。调整顺序时请显式指定参数位置。
"""

import json
import re
import sys

SPEC = re.compile(r"%(?:(\d+)\$)?(?:lld|ld|lu|llu|d|i|u|@|f|\.\d+f|s|c|x|%)")


def specifiers(text):
    """按参数位置返回类型，支持显式位置索引。"""
    found = []
    implicit = 0
    for match in SPEC.finditer(text):
        token = match.group(0)
        if token == "%%":
            continue
        kind = re.sub(r"^%(\d+\$)?", "", token)
        if match.group(1):
            index = int(match.group(1))
        else:
            implicit += 1
            index = implicit
        found.append((index, kind))
    return sorted(found)


def main():
    catalog_path, *sources = sys.argv[1:]
    catalog = json.load(open(catalog_path, encoding="utf-8"))
    strings = catalog["strings"]
    if sources == ["--check"]:
        mismatches = []
        for key, entry in strings.items():
            en = entry.get("localizations", {}).get("en", {})
            unit = en.get("stringUnit")
            if unit and specifiers(key) != specifiers(unit["value"]):
                mismatches.append(key)
        if mismatches:
            sys.exit(f"英文占位符不匹配：{mismatches!r}")
        return

    applied, problems = 0, []
    for source in sources:
        translations = json.load(open(source, encoding="utf-8"))
        for key, value in translations.items():
            if key not in strings:
                problems.append(f"{source}: 未知文案 {key!r}")
                continue
            if not isinstance(value, str) or not value.strip():
                problems.append(f"{source}: 译文为空 {key!r}")
                continue
            if specifiers(key) != specifiers(value):
                problems.append(
                    f"{source}: 占位符不匹配 {key!r}: "
                    f"{specifiers(key)} vs {specifiers(value)} in {value!r}"
                )
                continue
            entry = strings[key]
            entry.setdefault("localizations", {})["en"] = {
                "stringUnit": {"state": "translated", "value": value}
            }
            applied += 1
    with open(catalog_path, "w", encoding="utf-8") as handle:
        json.dump(catalog, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.write("\n")
    print(f"已导入 {applied} 条，跳过 {len(problems)} 条")
    for problem in problems:
        print("  " + problem)
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
