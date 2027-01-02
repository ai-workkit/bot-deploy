#!/usr/bin/env bash
# Compose의 인증서 만료 경보 검사. 설명은 docs/design/tls.md 「만료 경보」
# 사용법: tests/tls-probe.sh [static|live]
#   인자 없음  전부
#   static     규칙 테스트, 쿠버네티스 경보와의 대조, 보는 인증서가 빠지지 않았는지. promtool이 없으면 docker로 돌림
#   live       13일 남은 인증서로 띄워 경보가 울리고, 파일만 바꾸면 그대로이고, 다시 띄우면 풀리는지. 만든 것은 끝나면 지움
# 테스트 함수는 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

mode=${1:-all}
case $mode in
  all | live) tools="yq docker openssl" ;;
  static) tools="yq" ;;
  *) echo "사용법: tests/tls-probe.sh [static|live]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

# 맥의 VM은 홈 폴더만 공유하므로 저장소 안(git 밖)에 둠
id=tlsprobe$$
tmp=$PWD/out/$id
probe=compose/monitor/tls-probe.sh
rules=alerts/compose-tls.yaml
mkdir -p "$tmp"

image() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$id" \
    --env-file env/local.env --env-file "$tmp/live.env" -f compose/compose.yaml -f "$tmp/fast.yaml" "$@"
}
cleanup() {
  [ ! -e "$tmp/fast.yaml" ] || dc down -v --timeout 1 >/dev/null 2>&1
  # 리눅스에서는 컨테이너의 root가 비밀값 파일의 소유자를 바꿔 둠
  rm -rf "${tmp:?}" 2>/dev/null ||
    docker run --rm --network none -v "$PWD/out:/out" "$(image busybox)" rm -rf "/out/$id"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

promtool_run() {
  if command -v promtool >/dev/null; then promtool "$@"; return; fi
  docker run --rm --network none -v "$PWD:/repo:ro" -w /repo --entrypoint promtool "$(image prometheus)" "$@"
}

ran=0 failed=0
run() {
  ran=$((ran + 1))
  if "$1" >"$tmp/log" 2>&1; then
    echo "ok $1"
  else
    echo "FAIL $1"
    sed 's/^/    /' "$tmp/log"
    failed=$((failed + 1))
  fi
}

# --- static

rules_pass_their_tests() {
  promtool_run check rules --lint=all --lint-fatal "$rules" && promtool_run test rules alerts/tests/compose-tls_test.yaml
}

# 두 대상에서 같은 이름의 경보가 같은 기간에 울림
alert_matches_kubernetes() {
  local name=CertificateExpiresWithin14Days helm=charts/bot-platform/templates/tls/alerts.yaml file
  for file in "$helm" "$rules"; do
    grep -A3 "alert: $name\$" "$file" >"$tmp/rule" || { echo "$file: $name 없음"; return 1; }
    if ! grep -qF -- '- time() < 14 * 86400' "$tmp/rule" || ! grep -qx ' *for: 1h' "$tmp/rule"; then
      echo "$file:"
      cat "$tmp/rule"
      return 1
    fi
  done
}

# 서버로 쓰는 인증서는 모두 봄. temporal-*는 서버가 스스로 세고(alerts/temporal-tls.yaml) edge-tls는 차트의 목록 밖
every_server_certificate_is_probed() {
  diff <({ yq '.tls.certificates | to_entries | .[] | select(.value.usages[] == "server auth") | .key' charts/bot-platform/values.yaml |
    grep -vxE 'temporal-(internode|frontend)-tls'; echo edge-tls; } | sort) \
    <(sed -n '/<<LIST$/,/^LIST$/p' "$probe" | sed '1d;$d' | cut -d' ' -f1 | sort)
}

# --- live

# until_ok <초> <명령>...
until_ok() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || { echo "시간 안에 되지 않음: $*"; dc logs --tail 20 tls-probe; return 1; }
    sleep 2
  done
}
# firing <경보>: 울리는 인증서 이름을 한 줄에 하나씩
firing() {
  dc exec -T prometheus promtool query instant http://127.0.0.1:9090 "ALERTS{alertname=\"$1\",alertstate=\"firing\"}" 2>&1 |
    sed -n 's/.*[{ ]name="\([^"]*\)".*/\1/p' | sort
}
fires_for() { [ "$(firing "$1")" = "$2" ]; }
served=$'edge-tls\nontology-pg-server-tls\npgbouncer-tls\nruntime-pg-server-tls'

# 리눅스에서는 secrets-owner가 소유자를 바꿔 두어 운영처럼 root로 발급함
as_owner() {
  if [ -w "$tmp/secrets/temporal-frontend-tls/tls.key" ]; then "$@"; else sudo -n env "PATH=$PATH" "$@"; fi
}
issue_all() {
  as_owner env CERT_DAYS="$1" compose/tls/certs.sh issue "$tmp/secrets" &&
    as_owner env CERT_DAYS="$1" compose/proxy/cert.sh issue "$tmp/secrets" webhook.localhost
}

# 지속 시간과 확인 간격만 줄이고 나머지는 배포할 것 그대로
starts_with_13_day_certificates() {
  local name
  sed 's/for: 1h$/for: 5s/' "$rules" >"$tmp/rules.yaml"
  sed 's/^interval=300$/interval=3/' "$probe" >"$tmp/tls-probe.sh"
  if [ "$(grep -c 'for: 5s$' "$tmp/rules.yaml")" != 2 ] || ! grep -qx interval=3 "$tmp/tls-probe.sh"; then
    echo "시간을 바꾸지 못함"
    return 1
  fi
  printf 'configs:\n  compose-tls-alerts: {file: "%s"}\n  tls-probe: {file: "%s"}\n' \
    "$tmp/rules.yaml" "$tmp/tls-probe.sh" >"$tmp/fast.yaml"
  yq '.secrets[].keys[].env | select(. != null)' secrets.schema.yaml | while read -r name; do
    echo "$name=$(openssl rand -hex 32)"
  done >"$tmp/dotenv"
  chmod 600 "$tmp/dotenv"
  printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PG_INIT=allow PROXY_HTTPS_PORT=0 >"$tmp/live.env"
  local/secrets.sh files --env "$tmp/dotenv" --out "$tmp/secrets" >/dev/null &&
    CERT_DAYS=13 compose/tls/certs.sh issue "$tmp/secrets" &&
    CERT_DAYS=13 compose/proxy/cert.sh issue "$tmp/secrets" webhook.localhost || return 1
  dc up -d --wait --wait-timeout 300 --quiet-pull pgbouncer proxy tls-probe node-exporter prometheus || { dc logs --tail 30; return 1; }
}

short_certificates_fire() { until_ok 120 fires_for CertificateExpiresWithin14Days "$served"; }

# 띄우지 않은 Postgres 둘과 OpenSearch는 만료 시각을 모름
silent_services_are_reported() {
  until_ok 120 fires_for CertificateExpiryUnknown $'langfuse-pg-server-tls\nopensearch-tls\ntemporal-pg-server-tls'
}

# 파일 검사는 통과하지만 서비스는 옛 인증서를 내주는 상태
renewed_files_alone_do_not_resolve() {
  issue_all 90 && as_owner compose/tls/certs.sh check "$tmp/secrets" || return 1
  sleep 40
  fires_for CertificateExpiresWithin14Days "$served" || { echo "다시 띄우지 않았는데 풀림. 남은 것:"; firing CertificateExpiresWithin14Days; return 1; }
}

# 하나를 다시 띄우면 그것만, 모두 다시 띄우면 모두 풀림
restarted_services_resolve() {
  dc up -d --force-recreate --no-deps --wait proxy &&
    until_ok 120 fires_for CertificateExpiresWithin14Days "${served#*$'\n'}" || return 1
  dc restart runtime-pg ontology-pg && dc up -d --force-recreate --no-deps --wait pgbouncer &&
    until_ok 120 fires_for CertificateExpiresWithin14Days ''
}

if [ "$mode" != live ]; then
  run rules_pass_their_tests
  run alert_matches_kubernetes
  run every_server_certificate_is_probed
fi
if [ "$mode" != static ]; then
  run starts_with_13_day_certificates
  # 뒤 단계는 앞 단계가 띄운 것을 씀
  if [ "$failed" -eq 0 ]; then
    run short_certificates_fire
    run silent_services_are_reported
    run renewed_files_alone_do_not_resolve
    run restarted_services_resolve
  fi
fi
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
