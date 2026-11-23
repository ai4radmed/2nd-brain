#!/usr/bin/env python3
"""hwp(바이너리) → hwpx(OWPML) 변환 — 판본 고정 neolord0/hwp2hwpx (2026-11-23).

왜: hwp_refine.py 의 hwp 경로(soffice+H2Orestart→docx→pandoc)가 내용을 잃고 있었다.
2026-11-23 kimbi 실측 — vault hwp 830건을 hwp2hwpx→OWPML 로 다시 뽑아 기존 refined.md 와 비교:
  · 동일·사실상 동일 457 · 배치·서식만 차이 93
  · 새 쪽이 더 많음 279 (합계 15만여 자, 22건은 본문 절반 이상 손실 — 회의록류)
  · 옛 쪽이 더 많음 1 (사람이 표를 손으로 복원한 문서 — 회귀 아님)
radsafety-laws(scripts/_hwp2hwpx.py)에서 먼저 검증한 같은 판본·같은 방식이다.

판본 고정: 원본 저장소를 캐시 폴더에 PIN 커밋으로 체크아웃, 의존 jar 는 Maven Central 에서
받아 sha1 대조. PIN·jar 를 올리는 건 의도적 행위 — radsafety-laws 쪽 selftest(한컴 변환본 6건
대조)를 같이 돌려 확인한 판본만 쓴다.
캐시: ${XDG_CACHE_HOME:-~/.cache}/hwp2hwpx (머신마다 처음 한 번 빌드, 이후 네트워크 없음).
빌드: javac 가 없으면 `java -m jdk.compiler/com.sun.tools.javac.Main`.
"""
import hashlib, os, shutil, subprocess, sys, urllib.request

REPO_URL = "https://github.com/neolord0/hwp2hwpx.git"
PIN = "62d95b9"      # 2026-10-26 "PR#18 한글 저장본과 대조해 찾은 HWP → HWPX 변환 차이 10가지 수정"
JARS = {             # pom.xml 이 요구하는 판본 그대로 — sha1 = Maven Central 공시값
    "hwplib-1.1.10.jar": ("kr/dogfoot/hwplib/1.1.10", "64335f538b584957a0860d16c09ba47285b65e3a"),
    "hwpxlib-1.0.9.jar": ("kr/dogfoot/hwpxlib/1.0.9", "e10a0d019d0d7d3b449e7fd2b78cf1fcdb28b011"),
}
VENDOR = os.path.join(os.environ.get("XDG_CACHE_HOME", os.path.expanduser("~/.cache")), "hwp2hwpx")
SRC = os.path.join(VENDOR, "src")
LIB = os.path.join(VENDOR, "lib")
CLASSES = os.path.join(VENDOR, f"classes-{PIN}")
CLI = os.path.join(os.path.dirname(os.path.abspath(__file__)), "hwp2hwpx", "Conv.java")


def available():
    return shutil.which("java") is not None


def _git(*a, cwd=None):
    return subprocess.run(["git", *a], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def _javac():
    if shutil.which("javac"):
        return ["javac"]
    return ["java", "-m", "jdk.compiler/com.sun.tools.javac.Main"]


def ensure():
    """PIN 판본을 빌드해 둔다. 이미 있으면 네트워크·컴파일 없음. 반환 = java 클래스패스."""
    cp = os.pathsep.join([CLASSES] + [os.path.join(LIB, j) for j in JARS])
    stamp = os.path.join(CLASSES, ".cli-sha1")
    cli_sha = hashlib.sha1(open(CLI, "rb").read()).hexdigest()
    if os.path.exists(stamp) and open(stamp).read() == cli_sha:
        return cp
    os.makedirs(LIB, exist_ok=True)
    for jar, (path, sha) in JARS.items():
        dst = os.path.join(LIB, jar)
        if not os.path.exists(dst) or hashlib.sha1(open(dst, "rb").read()).hexdigest() != sha:
            data = urllib.request.urlopen(f"https://repo1.maven.org/maven2/{path}/{jar}", timeout=60).read()
            if hashlib.sha1(data).hexdigest() != sha:
                raise RuntimeError(f"{jar}: sha1 불일치 — 받은 파일을 쓰지 않는다")
            open(dst, "wb").write(data)
    if not os.path.isdir(os.path.join(SRC, ".git")):
        _git("clone", "--quiet", REPO_URL, SRC)
    if not _git("rev-parse", "HEAD", cwd=SRC).startswith(PIN):
        try:
            _git("checkout", "--quiet", PIN, cwd=SRC)
        except subprocess.CalledProcessError:
            _git("fetch", "--quiet", "origin", cwd=SRC)
            _git("checkout", "--quiet", PIN, cwd=SRC)
    shutil.rmtree(CLASSES, ignore_errors=True)
    os.makedirs(CLASSES)
    javas = [os.path.join(d, f) for d, _, fs in os.walk(os.path.join(SRC, "src", "main", "java"))
             for f in fs if f.endswith(".java")]
    r = subprocess.run(_javac() + ["-nowarn", "-encoding", "UTF-8", "-cp",
                                   os.pathsep.join(os.path.join(LIB, j) for j in JARS),
                                   "-d", CLASSES] + javas + [CLI], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError("hwp2hwpx 빌드 실패: " + r.stderr[-800:])
    open(stamp, "w").write(cli_sha)
    return cp


def convert(pairs):
    """[(hwp, hwpx 출력)] → {hwp: hwpx} (성공분만). 실패는 stderr 에 남기고 호출부가 폴백."""
    if not pairs:
        return {}
    cp = ensure()
    done = {}
    for i in range(0, len(pairs), 200):      # 인자 길이 제한 회피
        chunk = pairs[i:i + 200]
        args = [x for p in chunk for x in p]
        r = subprocess.run(["java", "-cp", cp, "Conv"] + args, capture_output=True, text=True, timeout=1200)
        outs = {o: h for h, o in chunk}
        for line in r.stdout.splitlines():
            if line.startswith("OK "):
                o = line[3:]
                if os.path.exists(o) and os.path.getsize(o) > 0:
                    done[outs[o]] = o
            elif line.startswith("FAIL "):
                print("  ? hwp2hwpx " + line[5:][:160], file=sys.stderr)
    return done


if __name__ == "__main__":
    print(ensure())
