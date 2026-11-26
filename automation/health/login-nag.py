#!/usr/bin/env python3
"""login-nag.py — 게이트웨이 Claude 로그인 만료를 **따로, 눈에 띄게** 알린다.

    python3 login-nag.py            # 조건에 해당하면 텔레그램 1통. 정상이면 침묵.
    python3 login-nag.py --no-send  # 문안만 출력(시험)
    python3 login-nag.py --force    # 발송 간격·시각 규칙 무시하고 지금 판정

왜 따로 있는가 (2026-11-20):
  아침 헬스체크는 이 만료를 **12일 연속 정확히 보고했다** — 11-07 부터 "곧 만료", 11-09 부터 [긴급].
  그런데도 11-14 만료 뒤 엿새(148회 연속 401, `1 저장` 93건 적체)가 지나서야 조치됐다. 감지 실패가
  아니라 *전달 실패*였다:
    · 06:41 에 오는 34줄짜리 정기 보고의 한 줄이었다. 머리말은 "문제 1건 (32/34 정상)" — 멀쩡해 보인다.
    · "자동 재로그인 열쇠 남은 기간 — 3일째 [x]" 는 **무엇이 멈추는지**를 말하지 않는다.
    · 할 일(명령 한 줄)이 긴 조치 문장 속에 묻혀 있었다.
    · 만료 순간 실패 항목의 이름이 바뀌어(유효기간 → 보유) 연속일 카운트가 끊겼고, 11-15·16 이틀은
      [긴급] 이 오히려 사라졌다.
  그래서 이 알림은 정기 보고와 **분리된 한 통**으로, 결과(무엇이 멈춘다) → 할 일(복사할 한 줄) 순서로,
  사람이 책상에 있을 시간에 보낸다. 임박할수록 자주 보낸다.

발송 규칙 (타이머가 하루 4번 부른다 — 06:45·09:30·14:00·20:00):
  · 만료 7~4일 전        하루 1통 (09:30)
  · 만료 3일 전 ~ 만료 후  부를 때마다 (하루 4통)
  · 정상(7일 넘게 남음)    침묵
  같은 시간대 중복은 상태 파일로 막는다.

판정은 자격 파일만 읽는다(네트워크·컨테이너 호출 0) — 게이트웨이가 죽어 있어도 돈다.
발화 머신에서만 울린다: brain-health.timer 가 꺼진 머신(=자동발화 off)에서는 침묵(/cron 과 정합).
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

HOME = Path.home()
OPENCLAW_HOME = Path(os.path.expanduser(os.environ.get("OPENCLAW_HOME", str(HOME / ".openclaw"))))
CREDS = OPENCLAW_HOME / ".claude/.credentials.json"
STATE_DIR = Path(os.environ.get("HEALTH_STATE_DIR", HOME / ".local/state"))
LOGIN_STATE = Path(os.environ.get("HEALTH_LOGIN_STATE", STATE_DIR / "claude-login.state"))
NAG_STATE = Path(os.environ.get("HEALTH_NAG_STATE", STATE_DIR / "claude-login-nag.json"))
BACKLOG = STATE_DIR / "brain-health-gmail-backlog.json"
WARN_DAYS = float(os.environ.get("HEALTH_REFRESH_WARN_DAYS", "7"))
URGENT_DAYS = float(os.environ.get("HEALTH_NAG_URGENT_DAYS", "3"))
ASSUMED_DAYS = float(os.environ.get("HEALTH_REFRESH_TOKEN_DAYS", "28"))
DAILY_HOUR = 9          # 7~4일 전 구간에서 하루 1통을 보내는 시간대(09:30 발화)


def _json(p: Path) -> dict:
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return {}


def status() -> tuple[str, float | None, str]:
    """(상태, 남은 일수, 만료 시각 문자열). 상태 = ok | soon | urgent | expired | unknown."""
    if not CREDS.is_file():
        return "unknown", None, ""
    o = _json(CREDS).get("claudeAiOauth", {})
    if not o.get("refreshToken"):
        return "expired", None, ""            # 갱신 열쇠가 비었다 = 이미 죽었거나 곧 죽는다(자가복구 불가)
    exp = o.get("refreshTokenExpiresAt")
    if exp:
        exp_s = exp / 1000
    else:                                      # 구버전 자격 포맷 — 로그인 기록 + 가정 수명
        la = _json(LOGIN_STATE).get("login_at")
        if not la:
            return "unknown", None, ""
        exp_s = la + ASSUMED_DAYS * 86400
    d = (exp_s - time.time()) / 86400
    until = datetime.fromtimestamp(exp_s).strftime("%m월 %d일 %H:%M")
    if d <= 0:
        return "expired", d, until
    if d < URGENT_DAYS:
        return "urgent", d, until
    if d < WARN_DAYS:
        return "soon", d, until
    return "ok", d, until


def firing_host() -> bool:
    """이 머신이 발화 머신인가 — brain-health.timer 가 켜져 있을 때만 울린다."""
    if os.environ.get("HEALTH_NAG_ANY_HOST") == "1":
        return True
    try:
        r = subprocess.run(["systemctl", "--user", "is-enabled", "brain-health.timer"],
                           capture_output=True, text=True, timeout=10)
        return r.stdout.strip() == "enabled"
    except Exception:
        return True        # 판정 불가면 알리는 쪽이 안전


def message(st: str, d: float | None, until: str) -> str:
    cmd = f"CLAUDE_CONFIG_DIR={OPENCLAW_HOME}/.claude claude auth login"
    backlog = len(_json(BACKLOG))
    if st == "expired":
        head = "[조치 필요] Gmail 브레인화가 멈춰 있습니다"
        why = "게이트웨이 Claude 로그인이 만료됐습니다" + (f" ({until})" if until else "")
    else:
        left = f"{d:.0f}일" if d >= 1 else f"{d * 24:.0f}시간"
        head = f"[조치 필요] Gmail 브레인화가 {left} 뒤 멈춥니다"
        why = f"게이트웨이 Claude 로그인이 {until} 에 만료됩니다"
    lines = [
        head,
        "",
        f"원인: {why}",
        "영향: 라벨 붙인 메일의 캡처·일정 등록·회신 초안·알림이 전부 정지"
        + (f" (지금 대기 {backlog}건)" if st == "expired" and backlog else ""),
        "",
        "할 일 (1분): kimbi 터미널에 아래 한 줄 → 브라우저 로그인",
        cmd,
        "",
        '끝나면 Claude Code 에 "게이트웨이 로그인했다" 한마디 — 재시작·확인은 Claude 가 합니다.',
    ]
    if st != "expired":
        lines.append("미리 해도 됩니다. 만료 전에 하면 끊김이 없습니다.")
    return "\n".join(lines)


def due(st: str, now: datetime, force: bool) -> bool:
    if force:
        return True
    slot = now.strftime("%Y-%m-%d") + ("" if st == "soon" else f"T{now.hour:02d}")
    if st == "soon" and now.hour != DAILY_HOUR:
        return False
    return _json(NAG_STATE).get("last_slot") != slot


def mark(st: str, now: datetime) -> None:
    slot = now.strftime("%Y-%m-%d") + ("" if st == "soon" else f"T{now.hour:02d}")
    try:
        NAG_STATE.parent.mkdir(parents=True, exist_ok=True)
        NAG_STATE.write_text(json.dumps({"last_slot": slot, "status": st, "sent_at": now.isoformat(timespec="seconds")},
                                        ensure_ascii=False), encoding="utf-8")
    except Exception:
        pass


def _report_mod():
    spec = importlib.util.spec_from_file_location("health_report", Path(__file__).resolve().with_name("health-report.py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--no-send", action="store_true")
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args()

    st, d, until = status()
    now = datetime.now()
    print(f"{now.isoformat(timespec='seconds')} login-nag status={st} days_left={None if d is None else round(d, 1)} until={until}")
    if st in ("ok", "unknown"):
        return 0                                    # unknown 은 아침 헬스체크가 따로 보고한다
    if not a.no_send and not firing_host():
        print("발화 머신 아님(brain-health.timer 꺼짐) — 침묵")
        return 0
    if not due(st, now, a.force or a.no_send):
        print("이번 시간대는 이미 알림 — 생략")
        return 0
    text = message(st, d, until)
    print(text)
    if a.no_send:
        return 0
    rep = _report_mod()
    token, chat = rep.telegram_token(), os.environ.get("HEALTH_TG_CHAT", "8669227844")
    if not token or not chat:
        print("텔레그램 자격 미설정 — 발송 생략", file=sys.stderr)
        return 2
    rep.send_telegram(text, token, chat)
    mark(st, now)
    print("발송 완료")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:          # 알림 실패가 조용히 묻히지 않게 — journal 에 남긴다
        print(f"login-nag 실패: {e}", file=sys.stderr)
        sys.exit(1)
