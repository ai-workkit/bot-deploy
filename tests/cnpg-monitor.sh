#!/usr/bin/env bash
# CNPG 운영자와 백업 플러그인 중단 경보의 kind 검사. 규칙 테스트와 설정 대조는 tests/pg-monitor.sh
# 노드 1개짜리 kind에 차트의 operators 단계(NetworkPolicy 포함)를 설치하고 차트의 Prometheus를 얹음. 끝나면 지움
# 경보의 지속 시간 5분을 그대로 기다려 20분 안팎이 걸림
# 테스트 함수는 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
operator=bot-platform-cloudnative-pg
plugin=bot-platform-plugin-barman-cloud

for tool in helm yq kind kubectl docker crane; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

tmp=$(mktemp -d)
kind_name=
cleanup() {
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig"
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# shellcheck source=tests/lib/cnpg-backup.sh
. tests/lib/cnpg-backup.sh

# query <식>: 결과가 없으면 빈 출력. 질의가 실패하면 실패
query() { k exec statefulset/prometheus -- promtool query instant http://127.0.0.1:9090 "$1" 2>"$tmp/query.err"; }
has() { [ -n "$(query "$1")" ]; }
# lacks <식>: 질의가 성공하고 결과가 없음
lacks() { local out; out=$(query "$1") && [ -z "$out" ]; }
firing() { has "ALERTS{alertname=\"$1\",alertstate=\"firing\"}"; }
ready() { has "cnpg:component:ready{job=\"$1\"} >= 1"; }
both_ready() { ready cnpg-operator && ready barman-plugin; }
rolled_out() {
  k rollout status "deployment/$operator" --timeout=300s >/dev/null &&
    k rollout status "deployment/$plugin" --timeout=300s >/dev/null
}

create_cluster() {
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=cnpg-monitor-$$
  kind create cluster --name "$kind_name" --image "$node_image" --wait 180s || return 1
  preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar prometheus || return 1
  install_cert_manager || return 1
  # 운영자 말고는 이 검사에 필요 없음
  helm install bot-platform "$chart" -n "$ns" --create-namespace -f values-local.yaml \
    --set tags.data=false,tags.services=false,tls.clusterIssuer=local-ca,clickhouse-operator.manager.replicas=0 >/dev/null || return 1
  rolled_out || return 1
  helm template bot-platform "$chart" -n "$ns" -f values-local.yaml --set tags.operators=false,tags.services=false |
    yq 'select(((.kind == "ServiceAccount" or .kind == "Role" or .kind == "RoleBinding" or .kind == "StatefulSet") and
        .metadata.name == "prometheus") or
      ((.kind == "ClusterRole" or .kind == "ClusterRoleBinding") and .metadata.name == "bot-platform-prometheus") or
      (.kind == "ConfigMap" and (.metadata.name == "prometheus" or (.metadata.name | test("^bot-platform-.*-alerts$")))))' \
      >"$tmp/prometheus.yaml" || return 1
  k apply -f "$tmp/prometheus.yaml" >/dev/null &&
    k rollout status statefulset/prometheus --timeout=300s >/dev/null
}

both_are_scraped() {
  wait_until 180 "운영자와 플러그인의 지표" both_ready || { query 'up'; return 1; }
  lacks 'ALERTS{alertname=~"PostgresOperatorDown|PostgresBackupPluginDown"}'
}

# 다시 띄우기와 차트 업그레이드(파드 교체)를 지나는 동안 울리지 않음
restart_and_upgrade_do_not_fire() {
  k rollout restart "deployment/$operator" "deployment/$plugin" >/dev/null && rolled_out || return 1
  wait_until 180 "재시작 뒤 지표" both_ready || return 1
  # Argo CD처럼 렌더링해 적용함. 파드 템플릿이 바뀌어 차트를 올릴 때와 같이 파드가 교체됨
  helm template bot-platform "$chart" -n "$ns" -f values-local.yaml --set tags.data=false,tags.services=false \
    --set-string cloudnative-pg.podAnnotations.upgrade=1,plugin-barman-cloud.podAnnotations.upgrade=1 |
    a=$operator b=$plugin yq 'select(.kind == "Deployment" and (.metadata.name == strenv(a) or .metadata.name == strenv(b)))' \
      >"$tmp/upgrade.yaml" || return 1
  k apply -f "$tmp/upgrade.yaml" >"$tmp/applied" || return 1
  [ "$(grep -c ' configured$' "$tmp/applied")" = 2 ] || { echo "Deployment 둘이 바뀌지 않음:"; cat "$tmp/applied"; return 1; }
  rolled_out && wait_until 180 "업그레이드 뒤 지표" both_ready || return 1
  lacks 'max_over_time(ALERTS{alertname=~"PostgresOperatorDown|PostgresBackupPluginDown",alertstate="firing"}[15m])'
}

# stops <Deployment> <job> <울릴 경보> <울리지 않을 경보>
stops() {
  local since=$SECONDS
  k scale "deployment/$1" --replicas=0 >/dev/null || return 1
  wait_until 480 "$3" firing "$3" || { query 'up'; query ALERTS; return 1; }
  echo "$1를 0개로 줄인 뒤 $((SECONDS - since))초에 $3"
  lacks "ALERTS{alertname=\"$4\"}" || { echo "$4도 떠 있음"; return 1; }
  since=$SECONDS
  k scale "deployment/$1" --replicas=1 >/dev/null || return 1
  wait_until 300 "$3 해소" lacks "ALERTS{alertname=\"$3\"}" || return 1
  ready "$2" || { echo "$2의 준비된 파드 없이 해소됨"; return 1; }
  echo "$1를 되살린 뒤 $((SECONDS - since))초에 해소"
}
operator_stop_fires_and_resolves() { stops "$operator" cnpg-operator PostgresOperatorDown PostgresBackupPluginDown; }
plugin_stop_fires_and_resolves() { stops "$plugin" barman-plugin PostgresBackupPluginDown PostgresOperatorDown; }

diagnose() {
  echo "--- 진단"
  k get pods -o wide
  k get events --sort-by=.lastTimestamp | tail -n 30
  k logs statefulset/prometheus --tail=30
  cat "$tmp/query.err" 2>/dev/null
}

run=0
# 앞 단계가 띄운 것을 다음 단계가 쓰므로 실패하면 멈춤
step() {
  run=$((run + 1))
  if "$@"; then
    echo "ok $1"
  else
    echo "FAIL $1"
    diagnose
    exit 1
  fi
}

step create_cluster
step both_are_scraped
step restart_and_upgrade_do_not_fire
step operator_stop_fires_and_resolves
step plugin_stop_fires_and_resolves
echo "${run}개 실행, 0개 실패"
