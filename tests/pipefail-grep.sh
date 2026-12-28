#!/usr/bin/env bash
# pipefail인 스크립트의 파이프 끝 grep -q를 거부함. 컨테이너를 띄우지 않음. python3 필요
# grep -q는 첫 일치에서 끝나 앞 명령이 SIGPIPE를 받고, pipefail이면 글을 찾고도 실패함
# 출력은 변수나 파일에 받은 뒤 찾음: out=$(명령) && grep -q 글 <<<"$out"
# 사용법: tests/pipefail-grep.sh          검사, 검사의 자체 검사, 고친 함수 확인
#         tests/pipefail-grep.sh <디렉터리>  그 디렉터리만 검사
# 가짜 명령과 변수는 파일에서 뽑은 함수가 부르고 읽음. 사례의 $는 펼치지 않는 글임
# shellcheck disable=SC2016,SC2034,SC2317,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
command -v python3 >/dev/null || { echo "python3 없음" >&2; exit 2; }

# 대상: pipefail이 적힌 파일, shebang 없는 셸 파일(읽어 쓰는 쪽의 pipefail을 물려받음)
scan() {
  PYTHONUTF8=1 python3 - "$1" <<'PY'
import os
import re
import sys

WORD = re.compile(r"""\s*((?:'[^']*'|"(?:\\.|[^"\\])*"|\\.|[^\s'"|;&()<>\\])+)""")
PIPE = re.compile(r"(?<![|>\\])\|&?(?!\|)")


def quiet(rest):
    """파이프 뒤 한 명령에 grep이 있고 -q를 받는지"""
    pos, grep = 0, False
    rest = re.sub(r"^[\s(!]+", "", rest)
    while m := WORD.match(rest, pos):
        word, pos = m.group(1), m.end()
        if not grep:
            grep = re.fullmatch(r"(?:\S*/)?\\?[ef]?grep", word) is not None
        elif word == "--":
            return False
        elif word in ("--quiet", "--silent") or re.fullmatch(r"-[A-Za-z0-9]*q[A-Za-z0-9]*", word):
            return True
    return False


def commands(text):
    """줄 이음(\\, |, &&)을 합친 (시작 줄, 명령)"""
    start, buf = 0, ""
    for number, line in enumerate(text.split("\n"), 1):
        if line.lstrip().startswith("#"):
            continue
        start = start if buf else number
        stripped = line.rstrip()
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
        elif re.search(r"(\||\|&|&&)$", stripped) and not re.search(r":\s*\|$", stripped):
            buf += stripped + " "
        else:
            yield start, buf + line
            buf = ""
    if buf:
        yield start, buf


found = []
for folder, dirs, files in os.walk(sys.argv[1]):
    dirs[:] = sorted(d for d in dirs if d != ".git")
    for name in sorted(files):
        path = os.path.join(folder, name)
        if name.endswith(".md") or os.path.islink(path):
            continue
        try:
            with open(path, encoding="utf-8") as f:
                text = f.read()
        except (UnicodeDecodeError, OSError):
            continue
        shell = name.endswith((".sh", ".sh.tpl"))
        if not (re.search(r"\bpipefail\b", text) or (shell and not text.startswith("#!"))):
            continue
        for number, command in commands(text):
            if any(quiet(command[m.end():]) for m in PIPE.finditer(command)):
                found.append(f"{os.path.relpath(path, sys.argv[1])}:{number}: {command.strip()}")
for line in found:
    print(line)
sys.exit(1 if found else 0)
PY
}

if [ $# -gt 0 ]; then
  scan "$1" || { echo "파이프 끝의 grep -q: 출력을 변수나 파일에 받은 뒤 찾음" >&2; exit 1; }
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
failed=0
run() {
  if "$@" >"$tmp/run.log" 2>&1; then
    echo "ok $*"
  else
    echo "FAIL $*"
    sed 's/^/    /' "$tmp/run.log"
    failed=1
  fi
}

repository_has_no_quiet_grep_after_a_pipe() { scan .; }

# 사례의 @는 grep으로 바뀜. 이 파일이 검사에 걸리지 않게 함
planted() {
  local dir=$tmp/planted
  rm -rf "${dir:?}" && mkdir -p "$dir"
  printf '#!/usr/bin/env bash\nset -uo pipefail\n%s\n' "${1//@/grep}" >"$dir/case.sh"
  scan "$dir"
}
planted_forms_are_rejected() {
  local form out bad=0
  for form in \
    'docker logs x 2>&1 | @ -q y' \
    'a | @ -F "$1" | @ -qF "$2"' \
    'a | @ -Fxq "$b"' \
    'a | e@ -q y' \
    'a | @ -E "(b|c)" -q' \
    'a | @ --quiet y' \
    'a | @ --silent y' \
    'a |& @ -q y' \
    'a | ! @ -q y' \
    'a | LC_ALL=C command @ -q y' \
    'a | docker exec -i x @ -q y' \
    'a | (@ -q y)' \
    $'a |\n  @ -q y' \
    $'a | \\\n  @ -q y' \
    $'a | @ \\\n  -q y' \
    $'a \\\n  | @ -q y' \
    $'a |\n  # 설명\n  @ -q y' \
    "docker exec x sh -c 'a | @ -q y'"; do
    out=$(planted "$form") && { echo "통과함: $form"; bad=1; }
  done
  return "$bad"
}
other_forms_pass() {
  local form bad=0
  for form in \
    '@ -q y <<<"$out"' \
    '@ -q y file || @ -q z file' \
    'a || @ -q y file' \
    'a | @ -c y' \
    'a | @ -F -- -q' \
    'a | @ y >/dev/null' \
    'a | wc -l; @ -q y file' \
    '# a | @ -q y'; do
    planted "$form" || { echo "거부함: $form"; bad=1; }
  done
  return "$bad"
}
# 저장소 사본에 넣으면 실패함. pipefail 스크립트, 공용 함수 파일, pipefail로 도는 차트 스크립트
planted_copies_fail() {
  local file copy=$tmp/copy bad=0
  for file in tests/pg-monitor.sh tests/lib/live.sh charts/bot-platform/templates/pg-security/_audit-index.sh.tpl; do
    rm -rf "${copy:?}" && mkdir -p "$copy/$(dirname "$file")" && cp "$file" "$copy/$file" || return 1
    scan "$copy" || { echo "넣기 전에 실패함: $file"; bad=1; }
    printf 'docker logs x 2>&1 | %s -q y\n' grep >>"$copy/$file"
    scan "$copy" >"$tmp/copy.out" && { echo "넣었는데 통과함: $file"; bad=1; }
  done
  return "$bad"
}

# 아래는 고친 함수를 파일에서 뽑아 가짜 명령으로 부름. 넘기는 mode:
#   found  글이 앞에 있고 출력이 긺 → 성공. 앞 grep을 거치는 자리는 일치하는 줄을 길게 냄
#   broken 글을 내고 앞 명령이 실패 → 실패
#   absent 글이 없음 → 실패
# emit <찾을 줄> [뒤에 이어질 줄]
emit() {
  [ "$mode" = absent ] || printf '%s\n' "$1"
  repeat "$([ "$mode" = absent ] && echo filler || echo "${2:-filler}")" || return 1
  [ "$mode" != broken ]
}
repeat() { LINE=$1 awk 'BEGIN { for (i = 0; i < 100000; i++) print ENVIRON["LINE"] }'; }
load() {
  local file=$1 name body
  shift
  for name in "$@"; do
    body=$(awk -v head="$name() {" 'index($0, head) == 1 { on = 1 } on { print } on && (/^}$/ || (index($0, head) == 1 && /}$/)) { exit }' "$file")
    [ -n "$body" ] || { echo "$file에 $name 없음"; exit 3; }
    eval "$body"
  done
}
# behaves <함수>: 세 mode에서 기대한 종료 코드를 냄
behaves() {
  local mode code bad=0
  for mode in found broken absent; do
    ("$1") >"$tmp/case.log" 2>&1
    code=$?
    if [ "$code" = 3 ] || { [ "$mode" = found ] && [ "$code" != 0 ]; } || { [ "$mode" != found ] && [ "$code" = 0 ]; }; then
      echo "$1 $mode: 종료 코드 $code"
      tail -c 500 "$tmp/case.log"
      bad=1
    fi
  done
  return "$bad"
}

pg_monitor_received() {
  load tests/pg-monitor.sh received
  id=x
  docker() { emit 'alert target' 'alert target'; }
  received alert target
}
pg_monitor_none_routes() {
  load tests/pg-monitor.sh none_webhook_sends_nothing
  id=x
  image() { :; }
  until_ok() { :; }
  docker() {
    case $1 in
      exec) emit none ;;
      logs) echo 'none이라 알림을 보내지 않음' ;;
    esac
  }
  none_webhook_sends_nothing
}
pg_monitor_none_log() {
  load tests/pg-monitor.sh none_webhook_sends_nothing
  id=x
  image() { :; }
  until_ok() { :; }
  docker() {
    case $1 in
      exec) echo none ;;
      logs) emit 'none이라 알림을 보내지 않음' ;;
    esac
  }
  none_webhook_sends_nothing
}
cnpg_pitr_store() {
  load tests/cnpg-pitr.sh base_backup_and_wal_reach_the_store
  cluster='' pg=x server=x
  k() { :; }
  wait_until() { :; }
  stored() {
    [ "$mode" != absent ] || return 0
    emit /buckets/entry
  }
  base_backup_and_wal_reach_the_store
}
bucket() {
  load "$1" make_bucket
  id=x
  mkdir -p "$tmp/bin"
  # sh -c 안의 weed를 가짜 실행 파일로 둠
  cat >"$tmp/bin/weed" <<'WEED'
#!/usr/bin/env bash
read -r line
[ "$line" = s3.bucket.list ] || exit 0
[ "$mode" = absent ] || echo '  pg-backup'
awk 'BEGIN { for (i = 0; i < 100000; i++) print "filler" }' || exit 1
[ "$mode" != broken ]
WEED
  chmod +x "$tmp/bin/weed"
  export mode
  docker() {
    shift 2
    PATH="$tmp/bin:$PATH" "$@"
  }
  make_bucket
}
compose_pg_bucket() { bucket tests/compose-pg.sh; }
restore_check_bucket() { bucket tests/restore-check.sh; }
restore_check_killed_result() {
  load tests/restore-check.sh killed_rehearsal_counts_as_failure
  until_ok() { :; }
  no_leftovers() { :; }
  docker() { echo 0; }
  dc() {
    case $* in
      *'/comm '*) echo 7 ;;
      *'cat /var/lib'*) emit '끝나기 전에 프로세스가 멈춤' ;;
      'ps -q'*) echo x ;;
    esac
  }
  killed_rehearsal_counts_as_failure
}
restore_check_kind_result() {
  load tests/restore-check.sh kind_results_reach_metrics
  kr() { :; }
  yq() { emit true; }
  k() { :; }
  until_ok() { :; }
  kind_results_reach_metrics
}
compose_upgrade_workflow() {
  load tests/compose-upgrade.sh workflow_runs
  temporal() { :; }
  yq() { emit WORKFLOW_EXECUTION_STATUS_RUNNING; }
  workflow_runs
}
compose_blank_key() {
  load tests/compose.sh company_without_site_rejected
  render() {
    echo 'required variable BLANK is missing a value' >&2
    return 1
  }
  pairs() { echo BLANK=; }
  sed() {
    case $2 in
      s/.\*required*) emit BLANK ;;
      *) command sed "$@" ;;
    esac
  }
  company_without_site_rejected
}
egress_response() {
  load tests/egress.sh "$1"
  marker=server
}
# head -1을 없앤 자리라 첫 줄의 상태 코드만 봄
egress_refuses_first_line() {
  local out
  egress_response refuses
  at() { printf 'HTTP/1.1 404 Not Found\n'; repeat filler; }
  refuses worker egress-worker host:443 || return 1
  at() { printf 'HTTP/1.1 200 OK\nHTTP/1.1 404 Not Found\n'; }
  out=$(refuses worker egress-worker host:443) && return 1
  at() { :; }
  out=$(refuses worker egress-worker host:443) && return 1
  return 0
}
egress_plain_first_line() {
  local out
  egress_response plain_http_refused
  hosts_of() { echo host; }
  at() { printf 'HTTP/1.1 404 Not Found\n'; repeat filler; }
  plain_http_refused || return 1
  at() { printf 'HTTP/1.1 200 OK\nHTTP/1.1 404 Not Found\n'; }
  out=$(plain_http_refused) && return 1
  at() { :; }
  out=$(plain_http_refused) && return 1
  return 0
}
# 차트가 읽지 않는 k8s: none 키 하나를 Compose가 읽음
secrets_refs() {
  load tests/secrets.sh schema_keys_are_read_by_chart
  all_refs() { echo 'other key'; }
}
secrets_schema_none() {
  secrets_refs
  schema_keys() {
    case $1 in
      *'"none"'*) emit name/key ;;
      *'| not'*) echo name/key ;;
    esac
  }
  compose_refs() { echo name/key; }
  schema_keys_are_read_by_chart
}
secrets_compose_refs() {
  secrets_refs
  schema_keys() {
    case $1 in
      *'"none"'* | *'| not'*) echo name/key ;;
    esac
  }
  compose_refs() { emit name/key; }
  schema_keys_are_read_by_chart
}
# 키를 골라 읽지 않고 볼륨으로만 읽는 Secret은 통과, 일부 키만 읽으면 거부
secrets_volume_only() {
  load tests/secrets.sh schema_keys_are_read_by_chart
  schema_keys() {
    case $1 in
      *'| not'*) echo name/key ;;
    esac
  }
  compose_refs() { :; }
  all_refs() { echo 'name *'; }
  schema_keys_are_read_by_chart || return 1
  all_refs() {
    echo 'name *'
    repeat 'name other'
  }
  ! schema_keys_are_read_by_chart
}
authz_case() {
  load tests/temporal-authz.sh denials_recorded
  dc() {
    local line role reason subject api
    case $* in
      *wget*) metrics ;;
      *logs*) logs ;;
    esac
  }
  denials_recorded
}
# 표의 모든 (역할, 이유)와 (대상, 이유, API)를 만족하는 지표와 로그
denial_metrics() {
  awk '/^worker |^unknown /' tests/temporal-authz.sh |
    awk -v value="$1" '{ printf "authz_denied_requests{reason=\"%s\",role=\"%s\"} %s\n", $2, $1, value }'
}
denial_logs() {
  awk '/^worker |^unknown /' tests/temporal-authz.sh |
    awk '{ printf "Temporal API 요청 거부 {\"subject\":\"%s\",\"reason\":\"%s\",\"api\":\"/s/%s\"}\n", $3, $2, $4 }'
}
authz_metrics() {
  metrics() {
    [ "$mode" = absent ] && return 0
    denial_metrics 1
    # 첫 (역할, 이유)에 맞는 줄을 길게 이음
    repeat "$(denial_metrics 1 | head -n 1)"
    [ "$mode" != broken ]
  }
  logs() { denial_logs; }
  authz_case
}
authz_zero_counters() {
  metrics() { denial_metrics 0; }
  logs() { denial_logs; }
  ! authz_case
}
authz_logs() {
  metrics() { denial_metrics 1; }
  logs() {
    [ "$mode" = absent ] && return 0
    denial_logs
    repeat "$(denial_logs | head -n 1)"
    [ "$mode" != broken ]
  }
  authz_case
}
authz_streaming_config() {
  load tests/temporal-authz.sh compose_streaming_stays_authorized
  yq() { echo x; }
  up() { :; }
  reflection_is_denied() { :; }
  answers() { :; }
  dc() { emit 'system.disableStreamingAuthorizer:'; }
  compose_streaming_stays_authorized
}
mtls_mismatch_log() {
  load tests/temporal-mtls.sh mismatch_is_logged
  local line='failed to load certificates: private key does not match public key'
  dc() { emit "$line" "$line"; }
  mismatch_is_logged
}

run repository_has_no_quiet_grep_after_a_pipe
run planted_forms_are_rejected
run other_forms_pass
run planted_copies_fail
for case in pg_monitor_received pg_monitor_none_routes pg_monitor_none_log cnpg_pitr_store compose_pg_bucket \
  restore_check_bucket restore_check_killed_result restore_check_kind_result compose_upgrade_workflow compose_blank_key \
  secrets_schema_none secrets_compose_refs authz_metrics authz_logs authz_streaming_config mtls_mismatch_log; do
  run behaves "$case"
done
run egress_refuses_first_line
run egress_plain_first_line
run secrets_volume_only
run authz_zero_counters

[ "$failed" = 0 ] || { echo "검사 실패"; exit 1; }
echo "모두 통과"
