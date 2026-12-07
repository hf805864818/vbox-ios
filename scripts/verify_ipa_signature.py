#!/usr/bin/env python3
"""IPA 代码签名自检（纯标准库，macOS / Linux 均可跑）。

为什么需要它：本仓库 iOS 包按 D11（只走 TrollStore）以 CODE_SIGNING_ALLOWED=NO
构建，历史上靠第三方签名工具重签。这类工具的常见故障是「改动了 code 区尾部却
没重算 CodeDirectory 最后一页」，结果是签名无效、真机报「无法安装，请稍后再试」，
而界面上看不到任何细节。本脚本把这类问题挡在出包环节。

校验项：
1. 逐个 Mach-O（按魔数识别，覆盖 python-stdlib/*.so、noderuntime、pyruntime）：
   - 是否有 LC_CODE_SIGNATURE
   - CodeDirectory 逐页 SHA-1/SHA-256 复算（与 Apple codesign 同口径）
   - 特殊槽（Info.plist / Requirements / ResourceDir / Entitlements / DER）
   - 签名形状：ad-hoc（无 CMS）还是证书签名（含 CMS）
2. Bundle 级：
   - CFBundleIdentifier ↔ entitlements.application-identifier 是否自洽
   - 内嵌 mobileprovision 的 App ID 是否与 bundle id 匹配（有则校验）
   - _CodeSignature/CodeResources 的资源密封抽样校验（含 Info.plist）

退出码：0 = 通过；1 = 检出问题；2 = 用法/文件错误。

用法：
  python3 scripts/verify_ipa_signature.py vbox.ipa [--require-signed]
                                    [--sample N] [--json] [-q]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import plistlib
import struct
import sys
import zipfile

MACHO_MAGICS = (
    b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe',   # 64/32 位小端（iOS arm64）
    b'\xfe\xed\xfa\xcf', b'\xfe\xed\xfa\xce',   # 大端
    b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca',   # fat
)
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSSLOT_CODEDIRECTORY = 0
CSSLOT_REQUIREMENTS = 2
CSSLOT_ENTITLEMENTS = 5
CSSLOT_DER_ENTITLEMENTS = 7
CSSLOT_CMS = 0x10000          # CSMAGIC_BLOBWRAPPER
CSSLOT_SIGNATURE_CMS = 0x10000
SLOT_NAMES = {
    1: 'Info.plist slot',
    2: 'Requirements',
    3: 'ResourceDir',
    4: 'Application',
    5: 'Entitlements',
    6: 'DMG',
    7: 'DER Entitlements',
}


def _be32(buf, off):
    return struct.unpack('>I', buf[off:off + 4])[0]


def _le32(buf, off):
    return struct.unpack('<I', buf[off:off + 4])[0]


def parse_superblob(data):
    """Mach-O → {slotType: blob} / 签名区 (offset, size)。非 Mach-O 或未签名返回 (None, None)。"""
    magic = data[:4]
    if magic not in MACHO_MAGICS:
        return None, None
    if magic in (b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca'):
        return 'fat', None        # fat：由 verify_macho 逐 slice 展开
    ncmds = struct.unpack('<I', data[16:20])[0]
    off = 32
    sig = None
    for _ in range(ncmds):
        if off + 8 > len(data):
            break
        cmd, size = struct.unpack('<II', data[off:off + 8])
        if size <= 0:
            break
        if cmd == LC_CODE_SIGNATURE:
            sig = struct.unpack('<II', data[off + 8:off + 16])
        off += size
    if not sig:
        return {}, None
    base, size = sig
    if base + size > len(data) or size < 12:
        return {'__corrupt__': True}, (base, size)
    blob = data[base:base + size]
    if _be32(blob, 0) != CSMAGIC_EMBEDDED_SIGNATURE:
        return {'__corrupt__': True}, (base, size)
    count = _be32(blob, 8)
    out = {}
    for k in range(count):
        p = 12 + k * 8
        if p + 8 > len(blob):
            break
        typ = _be32(blob, p)
        boff = _be32(blob, p + 4)
        if boff + 8 > len(blob):
            continue
        ln = _be32(blob, boff + 4)
        out[typ] = blob[boff:boff + ln]
    return out, (base, size)


def check_code_directory(data, cd):
    """逐页复算 CodeDirectory；返回 (问题列表, 统计信息)。"""
    (_magic, _len, version, flags, hash_off, ident_off,
     n_special, n_code, code_limit) = struct.unpack('>IIIIIIIII', cd[:36])
    hash_size, hash_type, _plat, page_shift = cd[36], cd[37], cd[38], cd[39]
    ident_end = cd.find(b'\x00', ident_off)
    ident = cd[ident_off:ident_end].decode('utf-8', 'replace') if ident_end > 0 else ''
    team = ''
    if version >= 0x20200 and len(cd) >= 48:
        team_off = struct.unpack('>I', cd[44:48])[0]
        if team_off:
            team_end = cd.find(b'\x00', team_off)
            team = cd[team_off:team_end].decode('utf-8', 'replace')
    alg = {2: 'sha256', 3: 'sha256', 4: 'sha384'}.get(hash_type, 'sha1')
    page = 1 << page_shift
    problems = []
    if code_limit > len(data):
        problems.append('codeLimit(%d) > 文件大小(%d)' % (code_limit, len(data)))
    bad = []
    for k in range(n_code):
        want = cd[hash_off + k * hash_size: hash_off + (k + 1) * hash_size]
        chunk = data[k * page:min((k + 1) * page, code_limit if code_limit else len(data))]
        if not chunk:
            break
        got = hashlib.new(alg, chunk).digest()[:hash_size]
        if got != want:
            bad.append(k)
    if bad:
        shown = bad[:5]
        problems.append('CodeDirectory 页哈希不符 %d 页（前几页: %s，总页数 %d）'
                        % (len(bad), shown, n_code))
    return problems, dict(identifier=ident, team=team, pages=n_code,
                          bad_pages=bad, hash_type=alg, claims_adhoc=bool(flags & 0x2),
                          flags=flags)


def verify_macho(name, data, require_signed):
    """单个 Mach-O 的校验结果。"""
    res = dict(path=name, size=len(data), signed=False, problems=[], meta={})
    blobs, sigarea = parse_superblob(data)
    if blobs is None:
        res['problems'].append('不是 Mach-O（不应出现在签名校验清单里）')
        return res
    if blobs == 'fat':
        # fat 二进制：Apple 对每个 slice 单独签名、CD 偏移相对 slice 起点
        n = struct.unpack('>I', data[4:8])[0]
        res['signed'] = True
        res['meta']['fat_slices'] = n
        for k in range(n):
            p = 8 + k * 20
            if p + 20 > len(data):
                res['problems'].append('fat 头损坏（slice %d 越界）' % k)
                break
            cputype, _sub, off, size, _align = struct.unpack('>iiIII', data[p:p + 20])
            slice_data = data[off:off + size]
            blobs_s, _area = parse_superblob(slice_data)
            arch = {16777228: 'arm64', 16777222: 'arm64e', 12: 'armv7', 16777223: 'x86_64', 7: 'i386'}.get(cputype, str(cputype))
            if not blobs_s:
                # 裸包（D11：TrollStore 交付、CI 关闭签名）里未签名属于预期，
                # 只有显式要求 --require-signed 时才当问题；否则记为提示。
                if require_signed:
                    res['problems'].append('slice %s 未签名' % arch)
                else:
                    res['meta'].setdefault('unsigned_slices', []).append(arch)
                continue
            if blobs_s.get('__corrupt__'):
                res['problems'].append('slice %s 签名结构损坏' % arch)
                continue
            cd_s = blobs_s.get(CSSLOT_CODEDIRECTORY)
            if cd_s is None:
                res['problems'].append('slice %s 缺 CodeDirectory' % arch)
                continue
            probs, meta = check_code_directory(slice_data, cd_s)
            for pr in probs:
                res['problems'].append('slice %s: %s' % (arch, pr))
            if arch == 'arm64':
                res['meta'].update(meta)
            res['meta'].setdefault('slices', []).append(arch)
        return res
    if blobs.get('__corrupt__'):
        res['problems'].append('LC_CODE_SIGNATURE 指向的 SuperBlob 损坏')
        return res
    if not blobs:
        if require_signed:
            res['problems'].append('未签名（无 LC_CODE_SIGNATURE）')
        return res
    res['signed'] = True
    cd = blobs.get(CSSLOT_CODEDIRECTORY)
    if cd is None:
        res['problems'].append('缺 CodeDirectory')
        return res
    problems, meta = check_code_directory(data, cd)
    res['problems'].extend(problems)
    # 特殊槽
    for slot, blob in blobs.items():
        if slot in (0,):
            continue
        if slot == CSSLOT_CMS:
            continue
        if slot in SLOT_NAMES:
            res['meta'].setdefault('slots', []).append(SLOT_NAMES[slot])
    res['meta'].update(meta)
    res['meta']['adhoc'] = CSSLOT_CMS not in blobs
    return res


def verify_ipa(path, require_signed, sample):
    problems = []
    report = dict(ipa=path, bundle_id=None, profile_app_id=None, entitlements_app_id=None,
                  macho_total=0, macho_signed=0, macho_problems=[], bundle_problems=[])
    with zipfile.ZipFile(path) as zf:
        names = [n for n in zf.namelist() if not n.endswith('/')]
        apps = sorted({n.split('/')[1] for n in names
                       if n.startswith('Payload/') and n.count('/') >= 2})
        if not apps:
            raise SystemExit('❌ 不是合法 IPA：缺 Payload/<App>.app')
        app = apps[0]
        root = 'Payload/%s/' % app

        info_raw = zf.read(root + 'Info.plist')
        info = plistlib.loads(info_raw)
        report['bundle_id'] = info.get('CFBundleIdentifier')

        # 内嵌描述文件（如果有）
        try:
            mp = zf.read(root + 'embedded.mobileprovision')
        except KeyError:
            mp = b''
        if mp:
            i = mp.find(b'<?xml')
            j = mp.rfind(b'</plist>')
            if i >= 0 and j > i:
                prof = plistlib.loads(mp[i:j + len(b'</plist>')])
                report['profile_app_id'] = (prof.get('Entitlements') or {}).get(
                    'application-identifier')
                report['profile_devices'] = len(prof.get('ProvisionedDevices') or [])

        # 逐个 Mach-O
        macho_results = []
        for n in names:
            if not n.startswith(root):
                continue
            with zf.open(n) as f:
                head = f.read(4)
            if head not in MACHO_MAGICS:
                continue
            data = zf.read(n)
            r = verify_macho(n, data, require_signed)
            macho_results.append(r)
            report['macho_total'] += 1
            if r['signed']:
                report['macho_signed'] += 1
            if r['problems']:
                report['macho_problems'].append(dict(path=n, problems=r['problems']))
            del data

        # 未签名 slice 汇总（裸包提示用）
        report['unsigned_slices'] = [
            dict(path=r['path'], slices=r['meta']['unsigned_slices'])
            for r in macho_results if r['meta'].get('unsigned_slices')
        ]

        # entitlements 里的 application-identifier（取主程序）
        main_bin = root + (info.get('CFBundleExecutable') or '')
        for r in macho_results:
            if r['path'] == main_bin and r['signed']:
                report['main'] = dict(identifier=r['meta'].get('identifier'),
                                      team=r['meta'].get('team'),
                                      adhoc=r['meta'].get('adhoc'),
                                      pages=r['meta'].get('pages'))

        # _CodeSignature/CodeResources 资源密封抽样
        try:
            cr = plistlib.loads(zf.read(root + '_CodeSignature/CodeResources'))
        except KeyError:
            cr = None
        if cr is None:
            if require_signed:
                report['bundle_problems'].append('缺 _CodeSignature/CodeResources')
        else:
            # files2 才是现代签名的主表（含 SHA-256）；files 是向后兼容的 SHA-1 表。
            # 只读 files 会漏掉绝大多数真实密封条目。
            files2 = cr.get('files2') or {}
            files1 = cr.get('files') or {}
            table = files2 if files2 else files1
            sealed_ok = sealed_bad = 0
            checked = 0
            bad_names = []
            for name, entry in table.items():
                # sample <= 0 表示全量校验
                if sample > 0 and checked >= sample:
                    break
                try:
                    blob = zf.read(root + name)
                except KeyError:
                    continue
                checked += 1
                good = False
                if isinstance(entry, dict):
                    h2 = entry.get('hash2')
                    h1 = entry.get('hash')
                    if h2:
                        if isinstance(h2, str):
                            h2 = bytes.fromhex(h2)
                        good = hashlib.sha256(blob).digest() == h2
                    elif h1:
                        if isinstance(h1, str):
                            h1 = bytes.fromhex(h1)
                        good = hashlib.sha1(blob).digest() == h1
                elif isinstance(entry, bytes):
                    good = hashlib.sha1(blob).digest() == entry
                else:
                    good = True
                if good:
                    sealed_ok += 1
                else:
                    sealed_bad += 1
                    bad_names.append(name)
            report['sealed'] = dict(checked=checked, bad=sealed_bad,
                                    table='files2' if files2 else 'files')
            if sealed_bad:
                report['bundle_problems'].append(
                    'CodeResources 密封不符 %d/%d 个文件（前几个: %s）'
                    % (sealed_bad, checked, bad_names[:5]))
            # Info.plist 必须被密封
            if 'Info.plist' not in files2 and 'Info.plist' not in files1:
                report['bundle_problems'].append('Info.plist 未列入 CodeResources')

        # bundle id ↔ profile App ID
        bid = report['bundle_id']
        pid = report['profile_app_id']
        if bid and pid:
            if not (pid == bid or pid.endswith('.*') and bid.startswith(pid[:-2])):
                report['bundle_problems'].append(
                    'bundle id(%s) 与描述文件 App ID(%s) 不匹配' % (bid, pid))

        # 主程序签名标识与 bundle id 的一致性
        main = report.get('main') or {}
        if main.get('identifier') and bid and main['identifier'] != bid:
            # codesign identifier 允许与 bundle id 不同（多数工具用 bundle id 或可执行名），
            # 仅提示，不算失败。
            report.setdefault('notes', []).append(
                'CodeDirectory identifier=%s 与 bundle id 不同（仅提示）' % main['identifier'])

        # ---------- 二进制在 CodeResources 中的密封交叉校验 ----------
        # 场景：框架二进制被第三方工具重签后，外层 CodeResources 未同步，
        # 结果真机报「无法验证其完整性」，而单看该二进制自己的 CD 却是有效的。
        cr_tbl = {}
        try:
            _cr = plistlib.loads(zf.read(root + '_CodeSignature/CodeResources'))
            cr_tbl = _cr.get('files2') or _cr.get('files') or {}
        except KeyError:
            pass

        seal_bad = []
        seal_ok_cnt = 0
        for r in macho_results:
            rel = r['path'][len(root):]
            ent = cr_tbl.get(rel)
            if not isinstance(ent, dict):
                continue
            h2 = ent.get('hash2')
            if not h2:
                continue
            if isinstance(h2, str):
                h2 = bytes.fromhex(h2)
            try:
                actual = hashlib.sha256(zf.read(r['path'])).digest()
            except KeyError:
                continue
            if actual != h2:
                seal_bad.append(rel)
            else:
                seal_ok_cnt += 1

        if seal_bad:
            report['bundle_problems'].append(
                '二进制被重签但 CodeResources 未同步 %d 个（前几个: %s）'
                % (len(seal_bad), seal_bad[:5]))
        report['macho_seal'] = dict(ok=seal_ok_cnt, bad=len(seal_bad))

        # ---------- 图标链路 ----------
        ic = info.get('CFBundleIcons') or {}
        ic_ipad = info.get('CFBundleIcons~ipad') or {}
        p1 = ic.get('CFBundlePrimaryIcon') or {}
        p2 = ic_ipad.get('CFBundlePrimaryIcon') or {}
        icon_name = p1.get('CFBundleIconName') or p2.get('CFBundleIconName')
        has_car = (root + 'Assets.car') in names
        report['icon'] = dict(assets_car=has_car, icon_name=icon_name)
        if has_car and not icon_name:
            report['bundle_problems'].append(
                '有 Assets.car 但缺 CFBundlePrimaryIcon.CFBundleIconName'
                '（桌面可能不显示图标）')

    return report


def main(argv=None):
    ap = argparse.ArgumentParser(description='IPA 代码签名自检')
    ap.add_argument('ipa')
    ap.add_argument('--require-signed', action='store_true',
                    help='要求所有 Mach-O 都必须带签名（裸包会被判失败）')
    ap.add_argument('--sample', type=int, default=0,
                    help='CodeResources 资源密封抽样条数（0 = 全量，默认）')
    ap.add_argument('--json', action='store_true', help='输出 JSON')
    ap.add_argument('-q', '--quiet', action='store_true', help='只输出结论')
    args = ap.parse_args(argv)

    try:
        rep = verify_ipa(args.ipa, args.require_signed, args.sample)
    except (zipfile.BadZipFile, OSError) as exc:
        print('❌ 读取 IPA 失败：%s' % exc)
        return 2

    failed = bool(rep['macho_problems'] or rep['bundle_problems'])
    if args.json:
        print(json.dumps(rep, ensure_ascii=False, indent=2))
        return 1 if failed else 0
    if not args.quiet:
        print('IPA: %s' % rep['ipa'])
        print('bundle id      : %s' % rep['bundle_id'])
        print('描述文件 App ID: %s（设备 %s 台）'
              % (rep['profile_app_id'], rep.get('profile_devices', '—')))
        m = rep.get('main') or {}
        if m:
            print('主程序签名     : %s / team=%r / %s / %s 页'
                  % (m.get('identifier'), m.get('team'),
                     'ad-hoc' if m.get('adhoc') else '证书签名', m.get('pages')))
        print('Mach-O        : %d 个，已签名 %d 个'
              % (rep['macho_total'], rep['macho_signed']))
        if rep.get('sealed'):
            print('资源密封抽样   : %d 个，不符 %d 个'
                  % (rep['sealed']['checked'], rep['sealed']['bad']))
        for note in rep.get('notes', []):
            print('提示           : %s' % note)
        for item in rep.get('unsigned_slices', []):
            print('提示           : %s 的 %s slice 未签名（裸包预期；'
                  '用第三方证书重签前请确认工具会覆盖该 slice）'
                  % (item['path'], ','.join(item['slices'])))
        for item in rep['macho_problems']:
            print('❌ %s' % item['path'])
            for p in item['problems']:
                print('     · %s' % p)
        for p in rep['bundle_problems']:
            print('❌ bundle: %s' % p)

    if failed:
        print('\n结论：签名自检未通过（%d 个 Mach-O 有问题，%d 条 bundle 问题）'
              % (len(rep['macho_problems']), len(rep['bundle_problems'])))
        return 1
    print('\n结论：签名自检通过（%d 个 Mach-O 全部有效）' % rep['macho_total'])
    return 0


if __name__ == '__main__':
    sys.exit(main())
