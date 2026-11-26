#!/usr/bin/env python3
"""encrypted_detect.py — 파일이 암호화(암호·DRM)돼 있는지 판정한다. stdlib only.

    python3 encrypted_detect.py <file>      # 암호화면 종류를 stdout 에 내고 exit 0, 아니면 exit 1

정책(2026-11-20, vault CLAUDE.md §암호화 첨부): 암호화된 첨부는 **풀지 않는다.** 암호는 보낸 사람의
민감도 표시이고(환자 자료·개인정보), 풀면 평문 풀텍스트가 동기 폴더(SyncThing·Google Drive)와
AI 컨텍스트로 퍼진다. 그래서 파싱 실패(.parse-error)가 아니라 **결정(.parse-skipped, kind: encrypted)**
으로 기록하고 원본만 보관한다. 해제는 Dr. Ben 이 건별로 지시할 때만.

이 판정은 parser-drain 의 mark_error()(실패 시점에만 호출 — 성공 경로 비용 0)와
brainify.py _parse()(편입 시점) 두 곳에서 쓴다. **두 단계가 같은 잣대를 써야 한다.**

판정 종류:
  office-encrypted   OOXML(xlsx·docx·pptx)에 암호 — 겉은 OLE(CFB), 안에 EncryptedPackage 스트림
  office-legacy      구형 xls/doc/ppt 암호(FILEPASS 등)는 여기서 못 본다 → 미판정(None). 과검출보다 낫다.
  fasoo-drm          Fasoo DRM(KIRAMS hwp 등) — 헤더 시그니처
  hwp-password       HWP 5.0 FileHeader 속성 bit1(암호) / hwp-drm = bit4(DRM) / hwp-distribution = bit2(배포용)
  zip-encrypted      zip 구성원에 암호 플래그
  pdf-password       열람 암호가 걸린 PDF(pdfinfo 가 'Incorrect password'). 인쇄 제한만 걸린 PDF 는 해당 없음.
"""
import struct
import subprocess
import sys
import zipfile

CFB_MAGIC = b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"


def _cfb_dir(data: bytes):
    """CFB 디렉터리 엔트리 [(name, start_sector, size)] — 최소 구현(FAT 체인 추적, miniFAT 미지원)."""
    if len(data) < 512 or data[:8] != CFB_MAGIC:
        return [], None
    ssz = 1 << struct.unpack_from("<H", data, 30)[0]
    nfat = struct.unpack_from("<I", data, 44)[0]
    dir_start = struct.unpack_from("<I", data, 48)[0]
    difat = list(struct.unpack_from("<109I", data, 76))[:nfat]

    def sector(n):
        off = (n + 1) * ssz
        return data[off:off + ssz]

    fat = []
    for s in difat:
        if s >= 0xFFFFFFFC:
            continue
        blk = sector(s)
        fat.extend(struct.unpack_from(f"<{len(blk)//4}I", blk))

    def chain(start, limit=4096):
        out, n, seen = [], start, 0
        while n < 0xFFFFFFFC and n < len(fat) and seen < limit:
            out.append(sector(n)); n = fat[n]; seen += 1
        return b"".join(out)

    d = chain(dir_start)
    ents = []
    for i in range(0, len(d) - 127, 128):
        e = d[i:i + 128]
        nlen = struct.unpack_from("<H", e, 64)[0]
        if nlen < 2 or e[66] == 0:
            continue
        name = e[:nlen - 2].decode("utf-16le", "ignore")
        ents.append((name, struct.unpack_from("<I", e, 116)[0], struct.unpack_from("<Q", e, 120)[0]))
    return ents, chain


def detect(path) -> str | None:
    try:
        with open(path, "rb") as f:
            head = f.read(4096)
    except OSError:
        return None

    if b"FasooSecure" in head[:1024] or b"DRMONE" in head[:1024]:
        return "fasoo-drm"

    if head[:8] == CFB_MAGIC:
        try:
            data = open(path, "rb").read()
            ents, chain = _cfb_dir(data)
        except Exception:
            return None
        names = {n for n, _, _ in ents}
        if "EncryptedPackage" in names:
            return "office-encrypted"
        if "FileHeader" in names and ("BodyText" in names or "ViewText" in names or "DocInfo" in names):
            # HWP 5.0 — FileHeader 는 256B 라 miniFAT 에 든다. 디렉터리만으로는 못 읽으니 시그니처 직검색.
            i = data.find(b"HWP Document File")
            if i >= 0 and i + 40 <= len(data):
                flags = struct.unpack_from("<I", data, i + 36)[0]
                if flags & 0x02:
                    return "hwp-password"
                if flags & 0x10:
                    return "hwp-drm"
                if flags & 0x04:
                    return "hwp-distribution"
        return None

    if head[:2] == b"PK":
        try:
            with zipfile.ZipFile(path) as z:
                if any(i.flag_bits & 0x1 for i in z.infolist()):
                    return "zip-encrypted"
        except Exception:
            return None
        return None

    if head[:5] == b"%PDF-":
        try:
            r = subprocess.run(["pdfinfo", str(path)], capture_output=True, text=True, timeout=20)
            if r.returncode != 0 and "Incorrect password" in (r.stderr or ""):
                return "pdf-password"
        except Exception:
            return None
    return None


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(__doc__.strip().splitlines()[2]); sys.exit(2)
    k = detect(sys.argv[1])
    if k:
        print(k); sys.exit(0)
    sys.exit(1)
