#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""IPA 完整重签工具（从零签名版）· v3

场景：CI 按 D11 出裸包（CODE_SIGNING_ALLOWED=NO），包内 104 个 Mach-O
全部无签名；第三方 Windows 签名工具（全能签）只签了 33 个，主程序 vbox
与 62 个 python-stdlib/*.so 未签 → iOS 拒装。

本工具对包内【每一个】Mach-O 建立完整签名（统一走「剥离旧签名 → 从零重建」
路径），重建主包与嵌套 framework 的 CodeResources，产出可安装的 IPA。

三条硬约束（前几版踩过的坑）：
  1. CodeDirectory 版本 0x20400 的头部是 **88 字节**，含 execSegBase/Limit/Flags。
  2. 插入 LC_CODE_SIGNATURE 必须**原地写进 cmd_end 之后的零填充区**；插入到
     数据流中间会让其后所有文件偏移失效（__TEXT/__LINKEDIT/symtab 全错）。
  3. 签名区起点（codeLimit）必须 16 字节对齐，且页哈希在**插入 LC 之后**计算。

用法（本地运行，证书不进仓库/CI）：
    python resign_ipa.py <裸包.ipa> <输出.ipa> \
        --p12 证书.p12 --p12-pass 密码 \
        --profile 描述文件.mobileprovision [--wwdr wwdrg3.der]
"""
from __future__ import annotations

import argparse
import hashlib
import os
import struct
import sys
import zipfile
import plistlib

try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.serialization import pkcs12, pkcs7, Encoding
from cryptography import x509

LC_CODE_SIGNATURE = 0x1D
LC_SEGMENT_64 = 0x19
LC_SEGMENT = 0x01

CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_BLOBWRAPPER = 0xFADE0B01
CSMAGIC_REQUIREMENTS = 0xFADE0C01
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CSMAGIC_EMBEDDED_ENTITLEMENTS = 0xFADE7171

CSSLOT_CODEDIRECTORY = 0
CSSLOT_REQUIREMENTS = 2
CSSLOT_ENTITLEMENTS = 5
CSSLOT_SIGNATURESLOT = 0x10000

# CodeDirectory 特殊槽（Apple 编号，位于 hashOffset - slot*hashSize）：
#   1=Info.plist  2=Requirements  3=ResourceDir(CodeResources)
#   4=Application 5=Entitlements  6=DMG  7=DER Entitlements
# 本文件里 special 字典一律用【Apple 槽号】做键。
SLOT_INFO_PLIST = 1
SLOT_REQUIREMENTS = 2
SLOT_CODERESOURCES = 3
SLOT_ENTITLEMENTS = 5
SLOT_DER_ENTITLEMENTS = 7

MACHO_MAGICS = (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe',
                b'\xfe\xed\xfa\xcf', b'\xfe\xed\xfa\xce')
FAT_MAGICS = (b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca')
FAT_MAGIC = 0xcafebabe
FAT_CIGAM = 0xbebafeca
PAGE = 4096
N_SPECIAL = 7
CD_VERSION = 0x20400
CD_HEADER = 88

MH_EXECUTE = 0x2


def be32(v):
    return struct.pack('>I', v)


def is_macho(d):
    return len(d) >= 4 and d[:4] in MACHO_MAGICS


def is_fat(d):
    return len(d) >= 4 and d[:4] in FAT_MAGICS


# ─────────────────────────── 证书 / CMS ───────────────────────────

def load_signers(p12_path, p12_pass, wwdr_path):
    key, cert, _ = pkcs12.load_key_and_certificates(
        open(p12_path, 'rb').read(), p12_pass.encode())
    wwdr = None
    if wwdr_path and os.path.isfile(wwdr_path):
        wwdr = x509.load_der_x509_certificate(open(wwdr_path, 'rb').read())
    return key, cert, wwdr


def build_cms(data, key, cert, wwdr):
    b = (pkcs7.PKCS7SignatureBuilder().set_data(data)
         .add_signer(cert, key, hashes.SHA256()))
    if wwdr is not None:
        b = b.add_certificate(wwdr)
    return b.sign(Encoding.DER,
                  [pkcs7.PKCS7Options.Binary,
                   pkcs7.PKCS7Options.DetachedSignature,
                   pkcs7.PKCS7Options.NoCapabilities])


# ─────────────────────── SuperBlob / CodeDirectory ───────────────────────

def rebuild_superblob(parts):
    n = len(parts)
    idx_len = 12 + n * 8
    idx = b''
    body = b''
    cur = idx_len
    for t, b in parts:
        idx += be32(t) + be32(cur)
        body += b
        cur += len(b)
    return (be32(CSMAGIC_EMBEDDED_SIGNATURE) + be32(idx_len + len(body))
            + be32(n) + idx + body)


def build_code_directory(code_bytes, code_limit, ident, special,
                         team_id, exec_base, exec_limit, exec_flags):
    """按版本 0x20400 构建 CodeDirectory（头部 88 字节）。"""
    hashes_list = [hashlib.sha256(code_bytes[i:i + PAGE]).digest()
                   for i in range(0, code_limit, PAGE)]
    n_code = len(hashes_list)
    hsz = 32

    ident_b = ident.encode('utf-8') + b'\x00'
    team_b = (team_id.encode('utf-8') + b'\x00') if team_id else b''
    ident_off = CD_HEADER
    team_off = (ident_off + len(ident_b)) if team_id else 0

    # Apple 布局：header | ident | team | special slots | code slots
    # hashOffset 指向【代码槽】起点（即特殊槽之后），不是特殊槽起点。
    special_start = ident_off + len(ident_b) + len(team_b)
    hash_off = special_start + N_SPECIAL * hsz

    # 特殊槽在 CD 中按槽号【从大到小】排列：slot7 在最前，slot1 紧挨 hashOffset。
    # 即 Apple 槽号 i 的位置 = hashOffset - i*hashSize。
    special_area = b''.join(special.get(i, b'\x00' * hsz)
                            for i in range(N_SPECIAL, 0, -1))
    code_area = b''.join(hashes_list)
    # hash_off 已包含特殊槽区，总长 = hash_off + 代码槽区
    total = hash_off + len(code_area)

    cd = bytearray(CD_HEADER)
    struct.pack_into('>IIIIIIIII', cd, 0, CSMAGIC_CODEDIRECTORY, total,
                     CD_VERSION, 0, hash_off, ident_off, N_SPECIAL, n_code,
                     code_limit)
    cd[36] = hsz
    cd[37] = 2          # SHA-256
    cd[38] = 0          # platform
    cd[39] = 12         # page shift → 4096
    struct.pack_into('>I', cd, 40, 0)          # spare2
    struct.pack_into('>I', cd, 44, 0)          # scatterOffset
    struct.pack_into('>I', cd, 48, team_off)   # teamOffset
    struct.pack_into('>I', cd, 52, 0)          # spare3
    struct.pack_into('>Q', cd, 56, 0)          # codeLimit64
    struct.pack_into('>Q', cd, 64, exec_base)
    struct.pack_into('>Q', cd, 72, exec_limit)
    struct.pack_into('>Q', cd, 80, exec_flags)

    out = bytes(cd) + ident_b + team_b + special_area + code_area
    assert len(out) == total, (len(out), total)
    return out


# ─────────────────────────── Mach-O 结构 ───────────────────────────

def find_sig_lc(data):
    if not is_macho(data) or is_fat(data):
        return None
    ncmds = struct.unpack('<I', data[16:20])[0]
    o = 32
    for _ in range(ncmds):
        if o + 8 > len(data):
            break
        c, s = struct.unpack('<II', data[o:o + 8])
        if s < 8:
            break
        if c == LC_CODE_SIGNATURE:
            return o
        o += s
    return None


def text_segment(data):
    """返回 (vmaddr, vmsize) of __TEXT。"""
    ncmds = struct.unpack('<I', data[16:20])[0]
    o = 32
    for _ in range(ncmds):
        if o + 8 > len(data):
            break
        c, s = struct.unpack('<II', data[o:o + 8])
        if c == LC_SEGMENT_64:
            if data[o + 8:o + 24].split(b'\x00')[0] == b'__TEXT':
                vm = struct.unpack('<Q', data[o + 24:o + 32])[0]
                vs = struct.unpack('<Q', data[o + 32:o + 40])[0]
                return vm, vs
        elif c == LC_SEGMENT:
            if data[o + 8:o + 16].split(b'\x00')[0] == b'__TEXT':
                vm = struct.unpack('<I', data[o + 16:o + 20])[0]
                vs = struct.unpack('<I', data[o + 20:o + 24])[0]
                return vm, vs
        if s < 8:
            break
        o += s
    return 0, 0


def strip_signature(data):
    """裁掉文件末尾的既有签名区。返回 (新字节, LC偏移或None)。"""
    lc = find_sig_lc(data)
    if lc is None:
        return data, None
    base, size = struct.unpack('<II', data[lc + 8:lc + 16])
    if base and size and base + size <= len(data):
        return data[:base], lc
    return data, lc


def ensure_sig_lc(data):
    """保证有 LC_CODE_SIGNATURE。无则原地写入 cmd_end 后的零填充区。"""
    lc = find_sig_lc(data)
    if lc is not None:
        return data, lc

    ncmds = struct.unpack('<I', data[16:20])[0]
    sizeofcmds = struct.unpack('<I', data[20:24])[0]
    cmd_end = 32 + sizeofcmds

    if cmd_end + 16 > len(data):
        raise ValueError('文件太小，无空间插入 LC')
    if data[cmd_end:cmd_end + 16] != b'\x00' * 16:
        raise ValueError('cmd_end 后非零填充，拒绝原地插入')

    out = bytearray(data)
    struct.pack_into('<IIII', out, cmd_end, LC_CODE_SIGNATURE, 16, 0, 0)
    struct.pack_into('<I', out, 16, ncmds + 1)
    struct.pack_into('<I', out, 20, sizeofcmds + 16)
    return bytes(out), cmd_end


def linkedit_lc(data):
    """返回 (lc_offset, fileoff, filesize, vmsize, is64) 或 None。"""
    ncmds = struct.unpack('<I', data[16:20])[0]
    o = 32
    for _ in range(ncmds):
        if o + 8 > len(data):
            break
        c, s = struct.unpack('<II', data[o:o + 8])
        if c == LC_SEGMENT_64:
            if data[o + 8:o + 24].split(b'\x00')[0] == b'__LINKEDIT':
                vs = struct.unpack('<Q', data[o + 32:o + 40])[0]
                fo = struct.unpack('<Q', data[o + 40:o + 48])[0]
                fs = struct.unpack('<Q', data[o + 48:o + 56])[0]
                return o, fo, fs, vs, True
        elif c == LC_SEGMENT:
            if data[o + 8:o + 16].split(b'\x00')[0] == b'__LINKEDIT':
                vs = struct.unpack('<I', data[o + 20:o + 24])[0]
                fo = struct.unpack('<I', data[o + 32:o + 36])[0]
                fs = struct.unpack('<I', data[o + 36:o + 40])[0]
                return o, fo, fs, vs, False
        if s < 8:
            break
        o += s
    return None


def set_linkedit_size(body, final_len):
    """让 __LINKEDIT.filesize 覆盖包含签名区的整个尾部，并按需抬高 vmsize。

    签名区位于文件末尾且属于 __LINKEDIT。若 filesize 仍为签名前的值，
    dyld 会按声明长度读段，与实际文件长度不符 → 启动即崩（闪退）。
    """
    info = linkedit_lc(body)
    if info is None:
        return body
    off, fileoff, _fs, vmsize, is64 = info
    new_fs = final_len - fileoff
    if new_fs < 0:
        return body
    # vmsize 必须 >= filesize，且页对齐
    need_vm = ((new_fs + PAGE - 1) // PAGE) * PAGE
    new_vm = max(vmsize, need_vm)

    out = bytearray(body)
    if is64:
        if new_vm != vmsize:
            struct.pack_into('<Q', out, off + 32, new_vm)
        struct.pack_into('<Q', out, off + 48, new_fs)
    else:
        if new_vm != vmsize:
            struct.pack_into('<I', out, off + 20, new_vm)
        struct.pack_into('<I', out, off + 36, new_fs)
    return bytes(out)


def sign_thin(data, ident, ent_xml, key, cert, wwdr, team_id,
              info_hash, resource_hash, is_main_exec):
    """对单个 thin Mach-O 重建完整签名。

    两遍构建：LC_CODE_SIGNATURE 就落在第 0 页，其 dataoff/datasize 一旦
    从 0 改成真实值，第 0 页字节就变了，先算的页哈希随之失效。因此：
      第一遍 → 用占位 LC 算出 SuperBlob 长度；
      第二遍 → 写回真实 dataoff/datasize，再重算整份 CD 与 CMS。
    RSA-2048 的 CMS 长度固定、CD 长度由 nCode/ident/team 决定，故两遍
    SuperBlob 长度必然一致，第二遍即可收敛。
    """
    data, _ = strip_signature(data)
    data, lc_off = ensure_sig_lc(data)

    pad = (-len(data)) % 16
    body = data + b'\x00' * pad
    code_limit = len(body)

    special = {SLOT_INFO_PLIST: info_hash,
               SLOT_CODERESOURCES: resource_hash}

    ent_blob = b''
    if ent_xml:
        ent_blob = (be32(CSMAGIC_EMBEDDED_ENTITLEMENTS)
                    + be32(8 + len(ent_xml)) + ent_xml)
        special[CSSLOT_ENTITLEMENTS] = hashlib.sha256(ent_blob).digest()

    vm, vs = text_segment(body)
    exec_flags = 1 if is_main_exec else 0

    def assemble(current_body):
        cd = build_code_directory(current_body, code_limit, ident, special,
                                  team_id, 0, vs, exec_flags)
        cms = build_cms(cd, key, cert, wwdr)
        cms_blob = be32(CSMAGIC_BLOBWRAPPER) + be32(8 + len(cms)) + cms
        parts = [(CSSLOT_CODEDIRECTORY, cd), (CSSLOT_REQUIREMENTS,
                                              be32(CSMAGIC_REQUIREMENTS)
                                              + be32(8) + be32(0))]
        if ent_blob:
            parts.append((CSSLOT_ENTITLEMENTS, ent_blob))
        parts.append((CSSLOT_SIGNATURESLOT, cms_blob))
        aligned = []
        for t, b in parts:
            al = 16 if t == CSSLOT_SIGNATURESLOT else 4
            aligned.append((t, b + b'\x00' * ((-len(b)) % al)))
        return rebuild_superblob(aligned)

    # 第一遍：占位 LC（dataoff/datasize 仍为 0），求 SuperBlob 长度
    sb1 = assemble(body)

    # 第二遍：写入真实 offset/size，并把签名区计入 __LINKEDIT.filesize
    final_len = len(body) + len(sb1)
    fixed = set_linkedit_size(body, final_len)
    patched = bytearray(fixed)
    struct.pack_into('<II', patched, lc_off + 8, code_limit, len(sb1))
    body2 = bytes(patched)
    sb2 = assemble(body2)

    if len(sb2) != len(sb1):
        # 长度漂移时再迭代收敛一次
        final_len = len(body) + len(sb2)
        fixed = set_linkedit_size(body, final_len)
        patched = bytearray(fixed)
        struct.pack_into('<II', patched, lc_off + 8, code_limit, len(sb2))
        body2 = bytes(patched)
        sb2 = assemble(body2)

    out = bytearray(body2 + sb2)
    struct.pack_into('<II', out, lc_off + 8, code_limit, len(sb2))
    return bytes(out)


def fat_slices(data):
    n = struct.unpack('>I', data[4:8])[0]
    out = []
    for k in range(n):
        p = 8 + k * 20
        out.append(struct.unpack('>iiIII', data[p:p + 20]))
    return out


def rebuild_fat(meta, slices):
    n = len(meta)
    hdr_len = 8 + n * 20
    offs = []
    cur = hdr_len
    for (ct, cs, al), sl in zip(meta, slices):
        a = 1 << al
        cur = (cur + a - 1) & ~(a - 1)
        offs.append(cur)
        cur += len(sl)
    hdr = struct.pack('>II', FAT_MAGIC, n)
    for (ct, cs, al), off, sl in zip(meta, offs, slices):
        hdr += struct.pack('>iiIII', ct, cs, off, len(sl), al)
    out = bytearray(hdr)
    for off, sl in zip(offs, slices):
        out += b'\x00' * (off - len(out))
        out += sl
    return bytes(out)


def sign_fat(data, signer):
    meta = fat_slices(data)
    slices = [data[off:off + sz] for ct, cs, off, sz, al in meta]
    new = [signer(s) for s in slices]
    return rebuild_fat([(ct, cs, al) for ct, cs, off, sz, al in meta], new)


# ─────────────────────────── CodeResources ───────────────────────────

RULES = {
    '.*\\.dSYM($|/)': {'weight': 11.0},
    '^(.*/)?\\.DS_Store$': {'omit': True, 'weight': 2000.0},
    '^.*': True,
    '^.*\\.lproj/': {'optional': True, 'weight': 1000.0},
    '^.*\\.lproj/locversion.plist$': {'omit': True, 'weight': 1100.0},
    '^Base\\.lproj/': {'weight': 1010.0},
    '^Info\\.plist$': {'omit': True, 'weight': 20.0},
    '^PkgInfo$': {'omit': True, 'weight': 20.0},
    '^embedded\\.provisionprofile$': {'weight': 20.0},
    '^version\\.plist$': {'omit': True, 'weight': 20.0},
}


def build_code_resources(bundle_root, contents, exe_rel):
    """密封 bundle 内所有文件。

    口径对齐 Xcode 产物（已由真实包反推）：
      - 主可执行文件由 CodeDirectory 页哈希保护，不进 CodeResources；
      - Info.plist 进 v1 表 `files`（SHA-1），不进 v2 表 `files2`；
      - _CodeSignature/** 自身不密封。
    """
    files = {}
    files2 = {}
    for path in sorted(contents):
        if not path.startswith(bundle_root):
            continue
        rel = path[len(bundle_root):]
        if not rel or rel == exe_rel or rel.startswith('_CodeSignature/'):
            continue
        if rel.endswith('.DS_Store'):
            continue
        d = contents[path]
        h1 = hashlib.sha1(d).digest()
        files[rel] = h1
        if rel == 'Info.plist':
            continue
        files2[rel] = {'hash': h1, 'hash2': hashlib.sha256(d).digest()}
    return {'files': files, 'files2': files2,
            'rules': dict(RULES), 'rules2': dict(RULES)}


# ─────────────────────────── 主流程 ───────────────────────────

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('src')
    ap.add_argument('dst')
    ap.add_argument('--p12', required=True)
    ap.add_argument('--p12-pass', default='')
    ap.add_argument('--profile', required=True)
    ap.add_argument('--wwdr')
    a = ap.parse_args()

    key, cert, wwdr = load_signers(a.p12, a.p12_pass, a.wwdr)
    print('证书:', cert.subject.rfc4514_string())

    prof_raw = open(a.profile, 'rb').read()
    i = prof_raw.find(b'<?xml')
    j = prof_raw.rfind(b'</plist>')
    prof = plistlib.loads(prof_raw[i:j + 8])
    new_id = prof['Entitlements']['application-identifier']
    team_id = prof['Entitlements'].get('com.apple.developer.team-identifier', '')
    print('目标 bundle id:', new_id, '| team:', team_id or '(空)')

    zf = zipfile.ZipFile(a.src)
    names = [n for n in zf.namelist() if not n.endswith('/')]
    app = sorted({n.split('/')[1] for n in names
                  if n.startswith('Payload/') and n.count('/') >= 2})[0]
    root = 'Payload/%s/' % app

    main_info = plistlib.loads(zf.read(root + 'Info.plist'))
    old_id = main_info.get('CFBundleIdentifier')
    exe = main_info.get('CFBundleExecutable')
    print('原 bundle id:', old_id, '→ 新:', new_id)

    contents = {n: zf.read(n) for n in names}

    main_info['CFBundleIdentifier'] = new_id
    contents[root + 'Info.plist'] = plistlib.dumps(main_info, fmt=plistlib.FMT_XML)

    fw_ids = {}
    for n in names:
        if not n.endswith('/Info.plist') or n == root + 'Info.plist':
            continue
        try:
            dd = plistlib.loads(zf.read(n))
        except Exception:
            continue
        bid = dd.get('CFBundleIdentifier')
        if bid == old_id:
            suffix = n.split('/')[-2].replace('.framework', '').replace('.bundle', '')
            bid = '%s.%s' % (new_id, suffix)
            dd['CFBundleIdentifier'] = bid
            contents[n] = plistlib.dumps(dd, fmt=plistlib.FMT_XML)
        fw_ids[n] = bid

    main_path = root + exe

    print('\n阶段 2：签所有嵌套 Mach-O')
    ok = fail = 0
    for n in sorted(names):
        if n == main_path:
            continue
        d = contents[n]
        if not (is_macho(d) or is_fat(d)):
            continue
        ident = new_id
        info_hash = hashlib.sha256(contents[root + 'Info.plist']).digest()
        res_hash = hashlib.sha256(b'').digest()
        parts = n.split('/')
        for k in range(len(parts) - 1, 2, -1):
            if parts[k].endswith('.framework'):
                cand = '/'.join(parts[:k + 1]) + '/Info.plist'
                if cand in fw_ids:
                    ident = fw_ids[cand]
                    info_hash = hashlib.sha256(contents[cand]).digest()
                    fwcr = cand.replace('/Info.plist',
                                        '/_CodeSignature/CodeResources')
                    if fwcr in contents:
                        res_hash = hashlib.sha256(contents[fwcr]).digest()
                break
        try:
            if is_fat(d):
                def sgn(sl, _i=ident, _ih=info_hash, _rh=res_hash):
                    return sign_thin(sl, _i, None, key, cert, wwdr, team_id,
                                     _ih, _rh, False)
                contents[n] = sign_fat(d, sgn)
            else:
                contents[n] = sign_thin(d, ident, None, key, cert, wwdr,
                                        team_id, info_hash, res_hash, False)
            ok += 1
        except Exception as e:
            fail += 1
            print('  ❌ %s: %s' % (n.replace(root, ''), e))
    print('  成功 %d / 失败 %d' % (ok, fail))

    print('\n阶段 3：重建嵌套 framework CodeResources')
    for fw_pl in sorted(fw_ids):
        fw_root = fw_pl[:-len('Info.plist')]
        try:
            fw_exe = plistlib.loads(contents[fw_pl]).get('CFBundleExecutable')
        except Exception:
            continue
        if not fw_exe:
            continue
        cr = build_code_resources(fw_root, contents, fw_exe)
        crp = fw_root + '_CodeSignature/CodeResources'
        contents[crp] = plistlib.dumps(cr, fmt=plistlib.FMT_XML)
        cr_hash = hashlib.sha256(contents[crp]).digest()
        info_hash = hashlib.sha256(contents[fw_pl]).digest()
        bpath = fw_root + fw_exe
        if bpath not in contents:
            continue
        d = contents[bpath]
        try:
            if is_fat(d):
                def sgn(sl, _i=fw_ids[fw_pl], _ih=info_hash, _rh=cr_hash):
                    return sign_thin(sl, _i, None, key, cert, wwdr, team_id,
                                     _ih, _rh, False)
                contents[bpath] = sign_fat(d, sgn)
            else:
                contents[bpath] = sign_thin(d, fw_ids[fw_pl], None, key, cert,
                                            wwdr, team_id, info_hash,
                                            cr_hash, False)
        except Exception as e:
            print('  ❌ %s: %s' % (bpath.replace(root, ''), e))
    print('  完成')

    print('\n阶段 4：重建主包 CodeResources')
    main_cr = build_code_resources(root, contents, exe)
    cr_path = root + '_CodeSignature/CodeResources'
    contents[cr_path] = plistlib.dumps(main_cr, fmt=plistlib.FMT_XML)
    print('  密封条目: %d' % len(main_cr['files2']))

    # entitlements：直接采用描述文件的完整授权集。
    # 先前只保留 6 项的做法会砍掉 application-groups / associated-domains /
    # keychain 组等 —— App 运行时访问这些容器或能力时缺少授权会直接崩溃
    # （表现为「能装上、一打开就闪退」）。
    # 描述文件本身就是授权范围：声明其中已有的项一律合法，不会因「多声明」被拒。
    ent_full = dict(prof.get('Entitlements') or {})
    ent_full['application-identifier'] = new_id
    # 去掉签名时由系统处理的标记位
    ent_full.pop('com.apple.developer.team-identifier', None)
    ent_full['com.apple.developer.team-identifier'] = team_id
    ent_xml = plistlib.dumps(ent_full) if ent_full else None
    print('  entitlements 条目: %d' % len(ent_full))

    print('\n阶段 5：签主程序')
    d = contents[main_path]
    info_hash = hashlib.sha256(contents[root + 'Info.plist']).digest()
    cr_hash = hashlib.sha256(contents[cr_path]).digest()
    try:
        if is_fat(d):
            def sgn(sl):
                return sign_thin(sl, new_id, ent_xml, key, cert, wwdr,
                                 team_id, info_hash, cr_hash, True)
            contents[main_path] = sign_fat(d, sgn)
        else:
            contents[main_path] = sign_thin(d, new_id, ent_xml, key, cert,
                                            wwdr, team_id, info_hash,
                                            cr_hash, True)
        print('  ✅ 主程序已签 (%s)' % exe)
    except Exception as e:
        print('  ❌ 主程序失败:', e)

    contents[root + 'embedded.mobileprovision'] = prof_raw

    # 注意：新建的 _CodeSignature/CodeResources 与原包不存在的路径都只在
    # contents 里（不在 names 里），必须按 contents 全量写出，否则 seal 文件
    # 根本没进 zip —— 表现为「缺 _CodeSignature/CodeResources」。
    zout = zipfile.ZipFile(a.dst, 'w', zipfile.ZIP_DEFLATED, compresslevel=6)
    for n in sorted(contents):
        zout.writestr(n, contents[n])
    zout.close()

    print('\n输出: %s (%.2f MB)' % (a.dst, os.path.getsize(a.dst) / 1048576))
    return 0 if fail == 0 else 1


if __name__ == '__main__':
    sys.exit(main())
