#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""规范化 .app 内嵌套 bundle 的 CFBundleIdentifier，确保全包唯一。

背景
====
CI 的 xcodebuild 命令行长期带着：
    PRODUCT_BUNDLE_IDENTIFIER=com.vbox.iosplayer
xcodebuild 的命令行 build setting 会覆盖 workspace 里【所有 target】，
包括 CocoaPods 生成的 GRDB / Kanna / swift_mdk 等 pod target。
结果这些嵌套 framework 的 Info.plist 都继承了主程序的 bundle id，
出现 4 个嵌套 bundle 与主程序同名（CFBundleIdentifier collision），
iOS 安装校验会直接拒绝（弹「无法安装，请稍后再试」）。

本脚本在 ad-hoc 签名之前运行，兜底做两件事：
  1. 若嵌套 bundle 与主程序同 id 或彼此重复 → 改名为 <主id>.<目录名>，
     并写回 Info.plist（后续 ad-hoc 签名步骤会按新 Info.plist 重签）。
  2. 打印全包 bundle id 清单；仍无法唯一则非 0 退出。
"""
from __future__ import annotations

import collections
import os
import plistlib
import re
import sys


def sanitize(name: str) -> str:
    name = re.sub(r'\.(framework|bundle|appex|app)$', '', name)
    name = re.sub(r'[^A-Za-z0-9_-]', '_', name)
    return name or 'bundle'


def main() -> int:
    if len(sys.argv) < 2:
        print('usage: normalize_bundle_ids.py <path/to/App.app>')
        return 2
    app = sys.argv[1]
    main_plist = os.path.join(app, 'Info.plist')
    if not os.path.isfile(main_plist):
        print('❌ 未找到主 Info.plist:', main_plist)
        return 2
    with open(main_plist, 'rb') as f:
        main_info = plistlib.load(f)
    main_bid = main_info.get('CFBundleIdentifier') or ''
    print('主程序 CFBundleIdentifier = %s' % main_bid)

    # 收集所有 Info.plist
    entries = []  # (relpath, abs_plist, dict)
    for dp, _dn, fn in os.walk(app):
        if 'Info.plist' not in fn:
            continue
        p = os.path.join(dp, 'Info.plist')
        if p == main_plist:
            continue
        try:
            with open(p, 'rb') as f:
                d = plistlib.load(f)
        except Exception:
            continue
        if not isinstance(d, dict):
            continue
        entries.append((os.path.relpath(p, app), p, d))

    # 统计重复
    by_id = collections.defaultdict(list)
    by_id[main_bid].append('Info.plist')
    for rel, _p, d in entries:
        bid = d.get('CFBundleIdentifier')
        if bid:
            by_id[bid].append(rel)

    dup = {k: v for k, v in by_id.items() if len(v) > 1}
    print('嵌套 Info.plist 数: %d | 唯一 id 数: %d' % (len(entries), len(by_id)))
    for k, v in dup.items():
        print('  ⚠️ 重复 CFBundleIdentifier: %s -> %s' % (k, v))

    if not dup:
        print('✅ 所有 bundle id 唯一')
        return 0

    changed = 0
    used = set(by_id.keys())
    for rel, p, d in entries:
        bid = d.get('CFBundleIdentifier')
        if not bid or len(by_id.get(bid, [])) <= 1:
            continue
        # 是重复的嵌套 bundle：改成 <主id>.<目录名>，冲突则加序号
        dirname = os.path.basename(os.path.dirname(p))
        base = '%s.%s' % (main_bid, sanitize(dirname)) if main_bid else sanitize(dirname)
        cand = base
        i = 2
        while cand in used:
            cand = '%s%d' % (base, i)
            i += 1
        used.add(cand)
        by_id[bid].remove(rel)
        if not by_id[bid]:
            pass
        d['CFBundleIdentifier'] = cand
        fmt = plistlib.FMT_BINARY if p.endswith('.plist') and _is_binary(p) else plistlib.FMT_XML
        with open(p, 'wb') as f:
            plistlib.dump(d, f, fmt=fmt)
        changed += 1
        print('  ↳ %s: %s -> %s' % (rel, bid, cand))

    print('已改写 %d 个嵌套 bundle id' % changed)

    # 复核
    by2 = collections.defaultdict(list)
    for rel, _p, d in entries:
        bid = d.get('CFBundleIdentifier')
        if bid:
            by2[bid].append(rel)
    by2[main_bid].append('Info.plist')
    dups2 = {k: v for k, v in by2.items() if len(v) > 1}
    if dups2:
        print('❌ 仍有重复: %s' % list(dups2))
        return 1
    print('✅ 规范化后所有 bundle id 唯一')
    return 0


def _is_binary(path: str) -> bool:
    with open(path, 'rb') as f:
        return f.read(6) == b'bplist'


if __name__ == '__main__':
    sys.exit(main())
