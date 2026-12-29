"""汇总同步后目录，检查模式下遇到新文案或英文缺失时失败。

用法：strings-report.py <同步后目录> <已有目录> <是否检查 true|false>
"""

import json
import os
import sys


def needs_english(entry):
    """判断有效条目是否缺少英文。"""
    if entry.get("extractionState") == "stale":
        return False
    if entry.get("shouldTranslate") is False:
        return False
    en = entry.get("localizations", {}).get("en")
    if not en:
        return True
    unit = en.get("stringUnit")
    if unit:
        return unit.get("state") != "translated" or not unit.get("value")
    # 复数及设备变体的每个分支都要有译文。
    leaves = []

    def walk(node):
        if isinstance(node, dict):
            if "stringUnit" in node:
                leaves.append(node["stringUnit"])
            for value in node.values():
                walk(value)

    walk(en.get("variations", {}))
    return not leaves or any(
        leaf.get("state") != "translated" or not leaf.get("value") for leaf in leaves
    )


def main():
    synced_path, committed_path, check_only = sys.argv[1], sys.argv[2], sys.argv[3] == "true"
    synced = json.load(open(synced_path, encoding="utf-8"))
    strings = synced["strings"]
    live = {k: v for k, v in strings.items() if v.get("extractionState") != "stale"}
    stale = sorted(k for k, v in strings.items() if v.get("extractionState") == "stale")
    missing = sorted(k for k, v in live.items() if needs_english(v))

    print(f"文案 {len(live)} 条，缺少英文 {len(missing)} 条，已失效 {len(stale)} 条。")

    if not check_only:
        return

    failed = False
    if missing:
        failed = True
        print("::error::以下文案缺少英文翻译，请运行 zsh scripts/sync-strings.sh 后补全 Support/Localizable.xcstrings：")
        for key in missing[:50]:
            print(f"  {key!r}")
        if len(missing) > 50:
            print(f"  …另有 {len(missing) - 50} 条")

    committed = (
        json.load(open(committed_path, encoding="utf-8"))["strings"]
        if os.path.exists(committed_path)
        else {}
    )
    added = sorted(set(live) - set(committed))
    if added:
        failed = True
        print("::error::目录与源码不一致，有新文案尚未同步：")
        for key in added[:20]:
            print(f"  {key!r}")
    if stale:
        print("::warning::目录中有已不在源码中的文案，可以在同步后删除：")
        for key in stale[:20]:
            print(f"  {key!r}")

    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
