#!/usr/bin/env bash
# brain-drain — host-측 refine·brainify 자동 드레인 (parser-drain 의 형제, claude -p 헤드리스).
#
#   Phase R (refine): refine.py scan →
#       action=promote → refine.py promote        (결정형, claude 0)
#       action=refine  → claude -p "/refine --headless <dir>"   (diverge 만, vision, 1건씩)
#   Phase B (brainify): brainify.py scan →
#       미brainify 항목 → claude -p "/brainify --headless <item>"  (판단+commit, 1건씩)
#
# 트리거: brain-drain.timer (host systemd-user, OnUnitInactiveSec=10min).
# parser-drain 와 분리(file-state 로만 연결: refined.md / dedup 마커). 서로 호출 안 함.
# 안전: 별도 flock(concurrency=1) + per-item 실패격리 + 항목당·드레인당 비용상한.
# 정책: automate-first/weekly-audit — 헤드리스는 묻지 않고 낙관배치+플래그(주간 감사가 교정).
set -euo pipefail

export PATH="/home/ben/.nvm/versions/node/v24.15.0/bin:/usr/local/bin:$PATH"

export SB_DATA="${SB_DATA:-$HOME/projects/2nd-brain-vault}"   # 정본 vault (= REFINE_VAULT/BRAINIFY_VAULT)
export REFINE_VAULT="$SB_DATA"
export BRAINIFY_VAULT="$SB_DATA"
REFINE_PY="${REFINE_PY:-$HOME/.claude/skills/refine/refine.py}"
BRAINIFY_PY="${BRAINIFY_PY:-$HOME/.claude/skills/brainify/brainify.py}"
CLAUDE_BIN="${CLAUDE_BIN:-$HOME/.local/bin/claude}"
GEMINI_BIN="${GEMINI_BIN:-$HOME/.nvm/versions/node/v24.15.0/bin/gemini}"
MODEL="${BRAIN_DRAIN_MODEL:-claude-opus-4-7}"
CLAUDE_TIMEOUT="${CLAUDE_TIMEOUT:-600}"          # claude 호출당 상한(초)
CAP_REFINE="${CAP_REFINE:-2.50}"                 # diverge refine 항목당 $ 상한 (2026-07-03: 0.50→1.50→2.50. 대용량 다페이지 한글PDF 비전검증이 $0.9 안팎+스파이크로 $1.5 초과 abort→재시도마다 ~$1.5 헛번. cap 올려 1회 완주가 더 쌈)
CAP_BRAINIFY="${CAP_BRAINIFY:-2.50}"             # brainify 항목당 토큰-환산 상한 (2026-07-03: 0.75→1.50. refine 과 동일 — 큰 문서 brainify 가 $0.75 코앞이라 순간초과 abort→재시도-번. 값은 토큰×정가 환산, 실결제 아님)
CAP_GLOBAL="${CAP_GLOBAL:-50.00}"                # 드레인 1회 누적 토큰-환산 상한 (2026-07-03: 5→50. MAX 요금제는 건당결제 아닌 사용량한도라 달러-스로틀 무의미 → 백필 가속. 한 런이 ~50건 소진 후 2분 뒤 재발화=거의 연속. 실결제 아님)
LOG="${BRAIN_DRAIN_LOG:-$HOME/.local/state/brain-drain.log}"
mkdir -p "$(dirname "$LOG")"
log(){ echo "$(date -Is) $*" >>"$LOG"; }

# ── Telegram 활동 보고 (옵션2: 처리한 항목이 있을 때만 발송, 빈 실행은 침묵) ──
# 봇 토큰 = host-local openclaw.json(미동기 secret) 재사용. chat = Dr. Ben. 둘 다 env 오버라이드.
# 문안 생성·발송 자체는 drain-report.py 가 진다(아래 보고 블록). 여기서는 자격만 정한다.
TG_CHAT="${BRAIN_DRAIN_TG_CHAT:-8669227844}"
OPENCLAW_JSON="${OPENCLAW_JSON:-$HOME/.openclaw/openclaw.json}"

HEADLESS_DIRECTIVE='무인 cron 드레인에서 헤드리스로 실행 중. 사용자가 없으니 절대 질문하지 말 것.
automate-first/weekly-audit 정책: 모호하면 묻지 말고 낙관 배치 후 플래그(para_review: pending /
parse_confidence|refine_confidence: low). 이미 처리된 항목(already_brainified / refined.md 존재)은 skip.
반드시 helper(refine.py/brainify.py)로 commit 하거나, 사유를 남기고 skip 하며 끝낼 것.
인자로 받은 그 1건만 처리할 것 — scan 에 보이는 다른 항목은 건드리지 말 것(commit 이 기계적으로 거부함).'

# ── 모드: --alert-only = 파싱·편입 없이 **현재 포기 목록만** 재발송 ──
# 원칙: 모든 알림은 자동발화와 1회성 호출 양쪽이 된다(brain-system README §알림 수동 발사).
# 읽기 전용이라 flock 도 잡지 않는다 — 드레인이 도는 중에도 안전하다.
if [ "${1:-}" = "--alert-only" ]; then
  DB="${BRAIN_DRAIN_FAILDB:-$HOME/.local/state/brain-drain-fails.tsv}"
  BRAIN_DRAIN_TG_CHAT="${BRAIN_DRAIN_TG_CHAT:-8669227844}" \
  OPENCLAW_JSON="${OPENCLAW_JSON:-$HOME/.openclaw/openclaw.json}" \
  DBPATH="$DB" HOSTN="$(hostname)" python3 - <<'PYA' | tee -a "$LOG"
import json, os, sys, urllib.parse, urllib.request, datetime
from pathlib import Path
db = Path(os.environ["DBPATH"]); rows = []
if db.exists():
    for line in db.read_text(encoding="utf-8").splitlines():
        f = line.split("\t")
        if len(f) >= 2 and f[0].strip():
            rows.append((f[0], f[1], f[3] if len(f) > 3 else ""))
# 포기(>=MAX)와 재시도 대기(<MAX)를 가른다 — 헬스체크와 같은 기준이어야 두 보고가 안 어긋난다.
MAXF = int(os.environ.get("BRAIN_DRAIN_MAX_FAILS", "2"))
pending = [r for r in rows if int(r[1]) < MAXF]
rows = [r for r in rows if int(r[1]) >= MAXF]
now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M KST")
head = f"[드레인 포기] 누적 {len(rows)}건 · {os.environ['HOSTN']}\n{now}\n\n1. 연속 실패로 중단된 항목"
tail_note = f"\n\n(재시도 대기 {len(pending)}건 — 아직 포기 아님)" if pending else ""
if not rows:
    text = head + "\n1-1. 없음 [o]" + tail_note   # 0건도 보낸다 — 물어본 사람에게 '깨끗하다'가 답이다
else:
    lines = [head]
    for i, (it, cnt, why) in enumerate(rows[:5], 1):
        lines.append(f"1-{i}. {it[:56]} [x]\n      {cnt}회 실패: {why[:80]}\n      sources/00_inbox/{it}")
    if len(rows) > 5:
        lines.append(f"1-6. …외 {len(rows)-5}건 [x]")
    lines.append("\n재시도: BRAIN_DRAIN_RETRY_FAILED=1 bash automation/brain-drain/brain-drain.sh")
    text = "\n".join(lines) + tail_note
tok = os.environ.get("BRAIN_DRAIN_TG_TOKEN") or ""
if not tok:
    try:
        tok = json.loads(Path(os.environ["OPENCLAW_JSON"]).read_text(encoding="utf-8"))["channels"]["telegram"]["botToken"]
    except Exception:
        tok = ""
if not tok:
    print("tg: no token — skip. 문안:"); print(text); raise SystemExit(0)
data = urllib.parse.urlencode({"chat_id": os.environ["BRAIN_DRAIN_TG_CHAT"], "text": text,
                               "disable_web_page_preview": "true"}).encode()
urllib.request.urlopen(urllib.request.Request(f"https://api.telegram.org/bot{tok}/sendMessage", data=data), timeout=20)
print(f"tg: --alert-only 포기 {len(rows)}건 발송")
PYA
  exit 0
fi

# ── concurrency=1 (parser-drain 와 별도 락) ──
exec 9>"/run/user/$(id -u)/brain-drain.lock"
flock -n 9 || { log "already running, skip"; exit 0; }
command -v "$CLAUDE_BIN" >/dev/null 2>&1 || { log "no claude: $CLAUDE_BIN"; exit 0; }

SPENT="0"
FAIL_REASON=""
REFINED_N=0; BRAINIFIED_N=0; RENOTED_N=0; PRUNED_N=0; FAIL_N=0; BUDGET_HIT=0   # 활동 카운터(끝에서 Telegram 보고 판단)
REFINE_ITEMS=(); BRAINIFY_ITEMS=(); RENOTE_ITEMS=(); PRUNE_ITEMS=()            # 처리 결과에 "어떤 항목" 나열용 라벨(2026-09-16 신설)
ITEM_SEP=$'\x1e'
join_items(){ local IFS="$ITEM_SEP"; echo -n "$*"; }   # $1... → \x1e 로 이어붙인 한 문자열
budget_left(){ python3 -c "import sys;print(1 if float('$SPENT')<float('$CAP_GLOBAL') else 0)"; }

# ── 연속 실패 항목 포기 (2026-08-07) ──────────────────────────────────────────
#
# 같은 항목이 반복 실패해도 멈추는 장치가 없었다. 실패해도 노트가 안 생기니 인박스에 남고,
# 2분 뒤 재발화가 **영원히** 같은 항목을 다시 태운다. 실패 1회당 최대 CAP_BRAINIFY(2.50 환산)라
# 방치하면 하루 수백 환산이 조용히 나간다(2026-08-07: 첨부 hwp 2개 항목이 $1.62 에서 abort →
# 상한을 올려 2회째에 풀렸지만, 안 풀리는 항목이었다면 그대로 무한 반복이었다).
#
# parser-drain 의 `.parse-error` 와 같은 사상 — **실패한 건 다시 안 건드린다**. 다만 인박스 항목은
# 성공하면 폴더째 이동해 사라지므로 마커를 항목 *안에* 두면 이력이 같이 사라진다. 그래서 밖에 둔다.
# 재시도는 명시적으로: BRAIN_DRAIN_RETRY_FAILED=1 (상한을 올렸거나 원인을 고친 뒤 일괄 재시도).
FAILDB="${BRAIN_DRAIN_FAILDB:-$HOME/.local/state/brain-drain-fails.tsv}"
MAX_FAILS="${BRAIN_DRAIN_MAX_FAILS:-2}"
GIVEUP=()          # 이번 런에서 **새로** 포기 확정된 항목 (끝에서 한 번에 알린다)
touch "$FAILDB" 2>/dev/null || true

fail_count(){   # $1=item → 누적 실패 횟수(없으면 0)
  awk -F'	' -v k="$1" '$1==k{print $2; found=1} END{if(!found) print 0}' "$FAILDB" 2>/dev/null | head -1
}
fail_bump(){    # $1=item $2=사유 → 횟수+1 로 갱신, 새 횟수를 stdout
  local item="$1" why="$2" cur new tmp
  cur="$(fail_count "$item")"; new=$((cur+1))
  tmp="$(mktemp)"
  awk -F'	' -v k="$item" '$1!=k' "$FAILDB" 2>/dev/null >"$tmp" || true
  printf '%s	%s	%s	%s
' "$item" "$new" "$(date -Is)" "${why:0:200}" >>"$tmp"
  mv -f "$tmp" "$FAILDB"
  printf '%s' "$new"
}
fail_clear(){   # $1=item → 성공했으니 대장에서 제거
  local tmp; tmp="$(mktemp)"
  awk -F'	' -v k="$1" '$1!=k' "$FAILDB" 2>/dev/null >"$tmp" || true
  mv -f "$tmp" "$FAILDB"
}
fail_giveup(){  # $1=item → 포기 상태인가(재시도 지시가 없을 때만 유효)
  [ "${BRAIN_DRAIN_RETRY_FAILED:-0}" = 1 ] && return 1
  [ "$(fail_count "$1")" -ge "$MAX_FAILS" ]
}

gemini_run(){
  local prompt="$1" gbin
  gbin="$(command -v gemini 2>/dev/null || echo "$GEMINI_BIN")"
  if [ ! -x "$gbin" ]; then
    log "gemini binary not executable: $gbin"
    return 1
  fi
  log "gemini fallback start: $prompt"

  # ★ 예전엔 여기서 /refine 요청을 받으면 **verdict 와 무관하게 `refine.py promote`(docling 무조건
  #   채택)** 를 먼저 돌렸다(2026-08-05 도입). Phase R 이 /refine 으로 넘기는 건 diverge 뿐이라, 이 지름길은
  #   "두 파서가 갈린 문서를 비전검증 없이 docling 으로 확정"하는 것과 같았다. Gemini CLI 는 도입 다음 날
  #   (2026-08-06, IneligibleTierError)부터 죽어 있었으므로 이 지름길이 Gemini 경로가 한 일의 전부였다 —
  #   374건이 그렇게 승격됐고, 그중 스캔 한글 PDF 49건은 docling 이 OCR 언어 불일치로 한자 쓰레기를 낸 쪽을
  #   채택했다(2026-10-16 FutureChem 계약서로 발견). diverge 는 LLM 비전검증(Claude) 또는 refine.py 의
  #   결정형 한글 비율 게이트(scan 이 action=promote 로 내려줌)만 통과시킨다. 지름길 제거.

  local skill_instruction=""
  if [[ "$prompt" == *"/refine"* ]]; then
    skill_instruction="$(cat "$HOME/.claude/skills/refine/SKILL.md" 2>/dev/null || true)"
  elif [[ "$prompt" == *"/brainify"* ]]; then
    skill_instruction="$(cat "$HOME/.claude/skills/brainify/SKILL.md" 2>/dev/null || true)"
  fi

  local full_prompt="$HEADLESS_DIRECTIVE

--- SKILL GUIDELINES ---
$skill_instruction

--- TASK ---
Execute: $prompt"

  if ( cd "$SB_DATA" && timeout "$CLAUDE_TIMEOUT" "$gbin" -p "$full_prompt" ) </dev/null >>"$LOG" 2>&1; then
    log "gemini fallback ok: $prompt"
    return 0
  else
    log "gemini fallback FAIL: $prompt"
    return 1
  fi
}

# ── 사용량 한도는 실패가 아니다 (2026-11-27) ───────────────────────────────────
# Claude 구독의 세션 한도는 **기다리면 풀리는 일시 사정**인데, 예전엔 문서 자체의 실패와 똑같이
# rc=1 로 세었다. 그래서 한도에 걸린 40분(2026-11-20 20:09~20:47) 동안 인박스 27건이 2~5분 간격
# 재발화에 차례로 "2회 실패 → 포기 확정" 됐고, 한도가 풀린 뒤에도 일주일간 멈춰 있었다.
# 예산 소진(rc=2)과 같은 부류다 — 항목 잘못이 아니므로 실패 대장에 올리지 않는다(rc=3).
# 한 번 걸리면 ① 이번 런의 남은 호출을 전부 건너뛰고(같은 벽을 계속 두드리지 않는다)
# ② 쿨다운 동안 다음 런들도 claude 호출 없이 지나간다. 풀리면 저절로 재개된다.
LIMIT_HIT=0
LIMIT_STAMP="${BRAIN_DRAIN_LIMIT_STAMP:-$HOME/.local/state/brain-drain-limit.stamp}"
LIMIT_COOLDOWN_MIN="${BRAIN_DRAIN_LIMIT_COOLDOWN_MIN:-20}"
if [ -f "$LIMIT_STAMP" ]; then
  if [ -n "$(find "$LIMIT_STAMP" -mmin "-$LIMIT_COOLDOWN_MIN" 2>/dev/null)" ]; then
    LIMIT_HIT=1; FAIL_REASON="$(cat "$LIMIT_STAMP" 2>/dev/null || echo 'Claude 세션한도 초과')"
  else
    rm -f "$LIMIT_STAMP"
  fi
fi
limit_trip(){   # 한도 감지 시 호출 — 이번 런 차단 + 쿨다운 시작
  LIMIT_HIT=1
  printf '%s\n' "${FAIL_REASON:-Claude 세션한도 초과}" >"$LIMIT_STAMP" 2>/dev/null || true
  log "limit: 사용량 한도 — 실패로 세지 않고 ${LIMIT_COOLDOWN_MIN}분 쉬어 간다 ($FAIL_REASON)"
}

# claude -p 1회. $1=슬래시 프롬프트, $2=항목 $ 상한. 반환 0=ok,1=실패,2=예산소진,3=사용량 한도(일시)
# ★ stdin 은 반드시 /dev/null (2026-12-08): 이 함수는 `while read … done < <(목록)` 안에서 불린다.
#   stdin 을 물려주면 claude 가 **남은 목록을 삼켜** 루프가 첫 LLM 호출 뒤 끝난다 — 런당 refine 1건·
#   brainify 1건·renote 1건만 처리됐고(로그 실측: 런당 brainify 최대 1), 인박스 우선 정렬 때문에
#   PARA 로 옮겨진 stub 의 refine 은 새 메일이 들어오는 한 차례가 오지 않았다.
claude_run(){
  local prompt="$1" cap="$2" tmp rc
  if [ "$LIMIT_HIT" = 1 ]; then
    log "skip(사용량 한도 대기): $prompt"; return 3
  fi
  if [ "$(budget_left)" != 1 ]; then
    log "BUDGET exhausted (\$$SPENT/\$$CAP_GLOBAL) — skip: $prompt"; return 2
  fi
  tmp="$(mktemp)"
  if ( cd "$SB_DATA" && timeout "$CLAUDE_TIMEOUT" "$CLAUDE_BIN" -p "$prompt" \
        --model "$MODEL" --permission-mode bypassPermissions \
        --output-format json --max-budget-usd "$cap" \
        --append-system-prompt "$HEADLESS_DIRECTIVE" ) </dev/null >"$tmp" 2>>"$LOG"; then
    rc=0
  else
    rc=$?; log "claude FAIL/timeout (rc=$rc): $prompt"
    log "claude FAIL output tail: $(tail -c 2000 "$tmp" 2>/dev/null | tr '\n' ' ')"
    
    # 429 Rate Limit 감지 및 리셋 시각 추출
    if grep -q -i "session limit\|resets.*pm\|resets.*am\|status\":429\|api_error_status\":429" "$tmp" 2>/dev/null; then
      FAIL_REASON="$(python3 - "$tmp" <<'PY'
import json, sys, re
try:
    content = open(sys.argv[1]).read()
    m = re.search(r'resets\s+([0-9:]+\s*[ap]m)', content, re.IGNORECASE)
    if m:
        print(f"Claude 세션한도 초과 · {m.group(1)} 리셋 예정")
    else:
        print("Claude 세션한도 초과")
except Exception:
    print("Claude 세션한도 초과")
PY
)"
      log "Rate limit detected: $FAIL_REASON"
      if gemini_run "$prompt"; then
        FAIL_REASON=""
        rm -f "$tmp"
        return 0
      fi
      limit_trip; rm -f "$tmp"; return 3
    fi
    rm -f "$tmp"; return 1
  fi
  # total_cost_usd 누적 + is_error 점검
  read -r err cost turns < <(python3 - "$tmp" <<'PY'
import json,sys
try:
    d=json.load(open(sys.argv[1]))
    print(int(bool(d.get("is_error"))), d.get("total_cost_usd",0), d.get("num_turns",0))
except Exception:
    print(1,0,0)
PY
)
  if [ "$err" = 1 ]; then
    SPENT="$(python3 -c "print(round(float('$SPENT')+float('$cost'),6))")"
    log "claude is_error (\$$cost, ${turns}t, run=\$$SPENT): $prompt"
    log "claude is_error output tail: $(tail -c 2000 "$tmp" 2>/dev/null | tr '\n' ' ')"
    
    # is_error 시에도 rate limit 확인
    if grep -q -i "session limit\|resets.*pm\|resets.*am\|status\":429\|api_error_status\":429" "$tmp" 2>/dev/null; then
      FAIL_REASON="$(python3 - "$tmp" <<'PY'
import json, sys, re
try:
    content = open(sys.argv[1]).read()
    m = re.search(r'resets\s+([0-9:]+\s*[ap]m)', content, re.IGNORECASE)
    if m:
        print(f"Claude 세션한도 초과 · {m.group(1)} 리셋 예정")
    else:
        print("Claude 세션한도 초과")
except Exception:
    print("Claude 세션한도 초과")
PY
)"
      log "Rate limit detected in is_error: $FAIL_REASON"
      if gemini_run "$prompt"; then
        FAIL_REASON=""
        rm -f "$tmp"
        return 0
      fi
      limit_trip; rm -f "$tmp"; return 3
    fi
    rm -f "$tmp"; return 1
  fi
  rm -f "$tmp"
  SPENT="$(python3 -c "print(round(float('$SPENT')+float('$cost'),6))")"
  log "claude ok (\$$cost, ${turns}t, run=\$$SPENT): $prompt"; return 0
}

# 무인 드레인 실행 엔진
# USE_GEMINI_FIRST=1 -> Gemini CLI 우선 1차 시도 후 필요시 Claude fallback
# ★ 기본값 0 (2026-10-16). Gemini CLI 개인 티어는 2026-08-06 부터 `IneligibleTierError`(Antigravity 로
#   이전 요구)로 **매 호출 실패**해 왔다(로그 615회) — "Gemini 우선" 은 실제로는 Claude 로 가는 우회로였고,
#   보고서 머리글만 "Gemini 2.5 Flash" 로 거짓을 썼다. 다시 켜려면 gemini 바이너리가 실제로 응답하는지
#   (`gemini -p "ping"`) 확인하고 1 로.
USE_GEMINI_FIRST="${USE_GEMINI_FIRST:-0}"

engine_run() {
  local prompt="$1" cap="$2"
  if [ "$USE_GEMINI_FIRST" = "1" ]; then
    log "engine_run (Gemini 우선): $prompt"
    if gemini_run "$prompt"; then
      return 0
    else
      log "gemini 시도 실패/미지원 -> Claude fallback: $prompt"
      claude_run "$prompt" "$cap"
      return $?
    fi
  else
    claude_run "$prompt" "$cap"
    return $?
  fi
}

# ── Phase R: refine ──
# 스캔 범위 = sources 전체(2026-08-05). 예전엔 기본값(00_inbox)만 봐서, PARA 로 분류돼 인박스를
# 떠난 자료의 _parse 는 영원히 refine 되지 않았다 — 실측 결과 그렇게 묶인 게 72건이었는데
# 드레인은 매번 "refine 0건"을 보고했다. refined.md 가 없으면 brainify 가 stub(parse_confidence:low)을
# 쓰므로, 그 침묵이 곧 파싱오류 플래그의 공급원이었다.
# 정렬상 sources/00_inbox 가 먼저 나오므로 신규 유입이 여전히 우선 처리된다.
log "=== brain-drain start ==="
refine_json="$(python3 "$REFINE_PY" scan --root "$SB_DATA/sources" 2>>"$LOG" || echo '{}')"
while IFS=$'\t' read -r action pdir; do
  [ -z "$action" ] && continue
  case "$action" in
    promote)
      if python3 "$REFINE_PY" promote "$pdir" >>"$LOG" 2>&1; then
        log "promote ok: $pdir"; REFINED_N=$((REFINED_N+1)); REFINE_ITEMS+=("$(basename "$pdir" | sed 's/_parse$//')")
      else log "promote FAIL: $pdir"; FAIL_N=$((FAIL_N+1)); fi ;;
    refine)
      engine_run "/refine --headless \"$pdir\"" "$CAP_REFINE" && rc=0 || rc=$?
      # 사후 커밋 검증(2026-07-16): 작업을 끝내고 종료만 비정상인 false-fail 억제 —
      # refined.md 가 생겼으면 완료로 재집계 (실사례: 커밋 후 rc=1 로 죽어 '⚠ 실패' 오보고)
      if [ "${rc:-1}" = 1 ] && { [ -f "$pdir/refined.md" ] || [ -f "$SB_DATA/$pdir/refined.md" ]; }; then
        log "post-check: refined.md 존재 — 완료(비정상 종료)로 재집계: $pdir"; rc=0
      fi
      case "${rc:-1}" in
        0) REFINED_N=$((REFINED_N+1)); REFINE_ITEMS+=("$(basename "$pdir" | sed 's/_parse$//')");;
        2) BUDGET_HIT=1;;
        3) ;;   # 사용량 한도(일시) — 실패 아님
        *) FAIL_N=$((FAIL_N+1));;
      esac ;;
  esac
done < <(python3 - <<PY
import json
d=json.loads('''$refine_json''' or '{}')
for it in d.get("items",[]):
    a=it.get("action","")
    if a in ("promote","refine"):
        print(f"{a}\t{it['parse_dir']}")
PY
)

# ── Phase B: brainify ──
# 오디오(폰 음성녹음)는 제외 — 선별 게이트(2026-07-13): 전사(parser-drain)까지만 자동,
# PARA 편입은 Dr. Ben 지시의 대화형 /brainify 전용(사적 녹음이 무인 편입되는 것 방지).
# 해당 항목은 00_inbox 에 남는 게 정상. 권위: brainify SKILL §오디오 + workflows/mobile-voice-capture.md
brainify_json="$(python3 "$BRAINIFY_PY" scan 2>>"$LOG" || echo '{}')"
while IFS= read -r item; do
  [ -z "$item" ] && continue
  # 이미 포기 확정된 항목은 건드리지 않는다(재시도는 BRAIN_DRAIN_RETRY_FAILED=1).
  if fail_giveup "$item"; then
    log "skip(포기 $(fail_count "$item")회 실패): $item"; continue
  fi
  # ★ 담당 항목을 helper 에 못박는다 (2026-10-19): brainify.py commit 은 이 값과 다른 항목을 거부한다.
  #   SKILL 의 "턴당 1항목" 만으론 안 지켜졌다 — 2026-10-01 한 세션이 scan 에 보인 4건을 전부 커밋했고
  #   그중 parser-drain 이 파싱 중이던 xlsx 가 폴더째 옮겨져 유령 실패 마커가 남았다.
  export BRAINIFY_HEADLESS_ITEM="$item"
  engine_run "/brainify --headless \"$item\"" "$CAP_BRAINIFY" && rc=0 || rc=$?
  unset BRAINIFY_HEADLESS_ITEM
  # 사후 커밋 검증(2026-07-16): false-fail '⚠ 실패' 텔레그램 오보고 억제.
  # ① 인박스에서 사라짐(이동 커밋) ② 남아 있어도 scan 이 already_brainified 판정(노트 커밋)
  # — 어느 쪽이든 작업은 끝났고 종료만 비정상이었던 것 → 완료로 재집계.
  if [ "${rc:-1}" = 1 ]; then
    case "$item" in /*) probe="$item";; *) probe="$SB_DATA/sources/00_inbox/$item";; esac
    if [ ! -e "$probe" ]; then
      log "post-check: 인박스에서 이동됨(커밋) — 완료(비정상 종료)로 재집계: $item"; rc=0
    elif python3 "$BRAINIFY_PY" scan 2>/dev/null | ITEM="$item" python3 -c '
import json, os, sys
d = json.load(sys.stdin)
hit = next((it for it in d.get("items", []) if it.get("item") == os.environ["ITEM"]), None)
sys.exit(0 if hit and hit.get("already_brainified") else 1)
'; then
      log "post-check: already_brainified 판정(노트 커밋) — 완료(비정상 종료)로 재집계: $item"; rc=0
    fi
  fi
  # ★ rc=0 이어도 편입됐다고 믿지 않는다 (2026-12-08): 헤드리스는 `via: pending-drain` 항목을
  #   커밋 없이 건너뛰고 정상 종료한다. 그걸 "편입 1건"으로 세면 2분마다 같은 항목으로 거짓 보고가
  #   나간다(실측: 한 항목이 6회 연속 "편입 1건", 실제 커밋은 마지막 1회). 인박스에 그대로 있고
  #   already_brainified 도 아니면 건너뛴 것 → rc=4(집계 없음, 실패도 아님).
  if [ "${rc:-1}" = 0 ]; then
    case "$item" in /*) probe="$item";; *) probe="$SB_DATA/sources/00_inbox/$item";; esac
    if [ -e "$probe" ] && ! python3 "$BRAINIFY_PY" scan 2>/dev/null | ITEM="$item" python3 -c '
import json, os, sys
d = json.load(sys.stdin)
hit = next((it for it in d.get("items", []) if it.get("item") == os.environ["ITEM"]), None)
sys.exit(0 if hit and hit.get("already_brainified") else 1)
'; then
      log "건너뜀(커밋 없음 — 편입으로 세지 않음): $item"; rc=4
    fi
  fi
  case "${rc:-1}" in
    0) fail_clear "$item"; BRAINIFIED_N=$((BRAINIFIED_N+1)); BRAINIFY_ITEMS+=("$(basename "$item")");;
    4) ;;               # 커밋 없이 건너뜀(파싱 대기 등) — 편입도 실패도 아님
    2) BUDGET_HIT=1;;   # 드레인 전체 예산 소진 — 항목 잘못이 아니므로 실패로 세지 않는다
    3) ;;               # 사용량 한도(일시) — 같은 이유로 실패 대장에 올리지 않는다
    *) nf="$(fail_bump "$item" "${FAIL_REASON:-brainify 실패(rc=${rc:-1})}")"
       FAIL_N=$((FAIL_N+1))
       if [ "$nf" -ge "$MAX_FAILS" ]; then
         log "포기 확정(${nf}/${MAX_FAILS}회): $item"
         GIVEUP+=("$item|$nf|${FAIL_REASON:-brainify 실패(rc=${rc:-1})}")
       else
         log "실패 ${nf}/${MAX_FAILS}회 — 다음 런에서 재시도: $item"
       fi;;
  esac
done < <(python3 - <<PY
import json
AUDIO = (".m4a", ".mp3", ".wav", ".ogg", ".opus", ".aac", ".amr")
d=json.loads('''$brainify_json''' or '{}')
for it in d.get("items",[]):
    if it.get("already_brainified"):
        continue
    if it.get("parsing"):
        continue                      # parser-drain 이 지금 파싱 중(_parse/*.tmp + 잠금) — 다음 틱에 refined 와 함께 (2026-10-19)
    if it.get("pending_drain"):
        continue                      # parser-drain 대기열(아직 손 안 댄 첨부) — Claude 를 부르지 않고 기다린다 (2026-12-08)
    if it["item"].lower().endswith(AUDIO):
        continue                      # 선별 게이트 — 대화형 brainify 전용
    print(it["item"])
PY
)

# ── Phase C: renote — 뒤늦게 도착한 풀텍스트로 stub 노트 재작성 (2026-08-05 신설) ──
# parse_confidence:low 는 "노트를 쓸 때 refined.md 가 없었다"는 뜻인데, Phase R 이 나중에 그걸
# 만들어도 노트는 저절로 안 고쳐진다(Phase B 의 scan 은 인박스 미처리 항목만 본다). 그 틈에서
# 파싱은 끝났는데 플래그만 남아 매일 '파싱오류'로 보고되던 게 이 Phase 의 존재 이유다.
# ready(_parse 전부에 refined.md 존재)만 집는다 — 아직 refine 대기인 건 다음 틱이 채운다.
while IFS= read -r note; do
  [ -z "$note" ] && continue
  [ "$(budget_left)" = 1 ] || { BUDGET_HIT=1; log "budget hit — renote 중단"; break; }
  engine_run "/brainify --headless --renote \"$note\"" "$CAP_BRAINIFY" && rc=0 || rc=$?
  # 사후 검증: renote-write 가 남기는 renoted: 마커가 생겼으면 완료(종료만 비정상인 false-fail 억제).
  if [ "${rc:-1}" = 1 ] && grep -q "^renoted:" "$SB_DATA/$note" 2>/dev/null; then
    log "post-check: renoted 마커 존재 — 완료(비정상 종료)로 재집계: $note"; rc=0
  fi
  case "${rc:-1}" in
    0) RENOTED_N=$((RENOTED_N+1)); RENOTE_ITEMS+=("$(basename "$note" .md)");;
    2) BUDGET_HIT=1;;
    3) ;;   # 사용량 한도(일시) — 실패 아님
    *) FAIL_N=$((FAIL_N+1));;
  esac
done < <(python3 "$BRAINIFY_PY" renote-scan 2>>"$LOG" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for it in d.get("items", []):
    if it.get("ready"):
        print(it["note"])
')

# ── 실패 대장 정리 + 포기 알림 (2026-08-07) ──
# 인박스에서 사라진 항목(= 결국 편입됐거나 사람이 치운 것)의 줄은 지운다. 안 그러면 대장이
# 영원히 자라고, 같은 이름이 다시 들어왔을 때 옛 실패 횟수를 물려받아 첫 시도부터 포기한다.
if [ -s "$FAILDB" ]; then
  tmpdb="$(mktemp)"
  while IFS=$'\t' read -r it cnt ts why; do
    [ -z "$it" ] && continue
    case "$it" in /*) probe="$it";; *) probe="$SB_DATA/sources/00_inbox/$it";; esac
    [ -e "$probe" ] && printf '%s\t%s\t%s\t%s\n' "$it" "$cnt" "$ts" "$why" >>"$tmpdb"
  done <"$FAILDB"
  mv -f "$tmpdb" "$FAILDB"
fi

# 포기 확정 즉시 알림 — parser-drain 의 실패 알림과 같은 규약(번호식·무이모지·줄끝 표식).
if [ "${#GIVEUP[@]}" -gt 0 ]; then
  gmsg="[드레인 포기] ${#GIVEUP[@]}건 · $(hostname)
$(date '+%Y-%m-%d %H:%M KST')

1. ${MAX_FAILS}회 연속 실패 — 자동 처리 중단"
  gi=0
  for g in "${GIVEUP[@]}"; do
    gi=$((gi+1))
    gitem="${g%%|*}"; grest="${g#*|}"; gcnt="${grest%%|*}"; gwhy="${grest#*|}"
    gmsg="${gmsg}
1-${gi}. $(printf '%s' "$gitem" | cut -c1-56) [x]
      ${gcnt}회 실패: $(printf '%s' "$gwhy" | cut -c1-80)
      sources/00_inbox/${gitem}"
  done
  gmsg="${gmsg}

재시도: BRAIN_DRAIN_RETRY_FAILED=1 bash automation/brain-drain/brain-drain.sh"
  BRAINIFY_PY="$BRAINIFY_PY" BRAIN_DRAIN_TG_TOKEN="${BRAIN_DRAIN_TG_TOKEN:-}" \
  BRAIN_DRAIN_TG_CHAT="$TG_CHAT" OPENCLAW_JSON="$OPENCLAW_JSON" \
  python3 - "$gmsg" <<'PYSEND' >>"$LOG" 2>&1 || log "tg: 포기 알림 발송 실패(non-fatal)"
import json, os, sys, urllib.parse, urllib.request
from pathlib import Path
text = sys.argv[1]
tok = os.environ.get("BRAIN_DRAIN_TG_TOKEN") or ""
if not tok:
    try:
        tok = json.loads(Path(os.environ["OPENCLAW_JSON"]).read_text(encoding="utf-8"))["channels"]["telegram"]["botToken"]
    except Exception:
        tok = ""
if not tok:
    print("tg: no token — 포기 알림 skip. 문안:"); print(text); raise SystemExit(0)
data = urllib.parse.urlencode({"chat_id": os.environ.get("BRAIN_DRAIN_TG_CHAT", "8669227844"),
                               "text": text, "disable_web_page_preview": "true"}).encode()
urllib.request.urlopen(urllib.request.Request(f"https://api.telegram.org/bot{tok}/sendMessage", data=data), timeout=20)
print("tg: 포기 알림 발송 완료")
PYSEND
  log "포기 알림 ${#GIVEUP[@]}건 발송"
fi

# ── Phase D: prune-inbox — 편입 끝났는데 남은 중복 재캡처 정리 (2026-08-06 신설) ──
# 같은 스레드가 다시 캡처되면 Phase B 는 already_brainified 로 **건너뛰기만** 하고 치우지
# 않아 인박스가 조용히 불어난다(실측: 13개 중 4개가 잔재). 결정형이라 LLM·예산과 무관.
# 삭제 게이트는 brainify.py cmd_prune_inbox 주석 참조 — 내용 해시가 완전히 같을 때만 지운다.
prune_json="$(python3 "$BRAINIFY_PY" prune-inbox 2>>"$LOG" || echo '{}')"
PRUNED_N="$(printf '%s' "$prune_json" | python3 -c "
import json,sys
try: print(json.load(sys.stdin).get('removed',0))
except Exception: print(0)
" 2>/dev/null || echo 0)"
[ "${PRUNED_N:-0}" -gt 0 ] 2>/dev/null && log "prune-inbox: ${PRUNED_N}건 정리(내용 해시 동일 잔재)"
while IFS= read -r it; do
  [ -n "$it" ] && PRUNE_ITEMS+=("$it")
done < <(printf '%s' "$prune_json" | python3 -c "
import json,sys
try:
    for it in json.load(sys.stdin).get('removed_items', []):
        print(it.get('item',''))
except Exception:
    pass
" 2>/dev/null || true)

log "=== brain-drain done (run=\$$SPENT) ==="

# ── 활동 보고 (Telegram) — 처리한 항목이 있을 때만. 빈 실행(inbox 0)은 침묵 → 스팸 없음 ──
# 문안 생성·발송은 drain-report.py 가 전담한다(2026-08-05). 이 보고와 아침 brain-health 보고가
# 같은 방에 섞여 오므로 문법을 통일했다 — 번호식·무이모지·줄끝 [o]/[!]/[x]. 규약 원본은
# automation/health/health-report.py 의 docstring.
ACTIVITY=$((REFINED_N + BRAINIFIED_N + RENOTED_N + PRUNED_N + FAIL_N))
if [ "$ACTIVITY" -gt 0 ]; then
  EXTRA_ARGS=()
  if [ -n "$FAIL_REASON" ]; then
    EXTRA_ARGS+=(--fail-reason "$FAIL_REASON")
  fi
  # 보고서 머리글의 엔진 라벨은 **실제 경로**를 적는다. 모델명을 박아 두면(옛 "Gemini 2.5 Flash" /
  # "Claude 3.5 Sonnet") 둘 다 사실과 달라진다 — claude -p 는 로그인 계정의 기본 모델을 쓴다.
  ENGINE_LABEL="Claude Code 헤드리스"
  [ "${USE_GEMINI_FIRST:-0}" = "1" ] && ENGINE_LABEL="Gemini 우선 → Claude 폴백"
  BRAINIFY_PY="$BRAINIFY_PY" \
  BRAIN_DRAIN_TG_TOKEN="${BRAIN_DRAIN_TG_TOKEN:-}" BRAIN_DRAIN_TG_CHAT="$TG_CHAT" \
  OPENCLAW_JSON="$OPENCLAW_JSON" \
  python3 "$(dirname "${BASH_SOURCE[0]}")/drain-report.py" \
    --refine "$REFINED_N" --brainify "$BRAINIFIED_N" --renote "$RENOTED_N" --prune "$PRUNED_N" \
    --fail "$FAIL_N" --budget "$BUDGET_HIT" --mode "무인 드레인" --engine "$ENGINE_LABEL" \
    --refine-items "$(join_items "${REFINE_ITEMS[@]}")" \
    --brainify-items "$(join_items "${BRAINIFY_ITEMS[@]}")" \
    --renote-items "$(join_items "${RENOTE_ITEMS[@]}")" \
    --prune-items "$(join_items "${PRUNE_ITEMS[@]}")" \
    "${EXTRA_ARGS[@]}" \
    >>"$LOG" 2>&1 || log "tg: report failed (non-fatal — 드레인 결과는 유효)"
  log "tg: report sent (refine=$REFINED_N brainify=$BRAINIFIED_N renote=$RENOTED_N fail=$FAIL_N budget=$BUDGET_HIT)"
fi
