#!/usr/bin/env bash
# secrets.schema.yaml의 Secret·키를 환경별 형태로 만듦. 값은 화면과 로그에 쓰지 않음
# 사용법과 형식은 docs/design/secrets.md
# bash -x로 불러도 값이 추적 출력에 남지 않게 함
set +x
set -euo pipefail
umask 077

usage='사용법:
  local/secrets.sh files [--env 파일] [--out 폴더]        .env로 비밀값 파일(0600) 생성
  local/secrets.sh check [--out 폴더]                     비밀값 파일의 키와 파일·폴더 권한 검사
  local/secrets.sh k8s --context 이름 [--env 파일]        .env로 Secret 적용
  local/secrets.sh external --store 이름 [--store-kind 종류] [--remote-prefix 접두어]
                                                          ExternalSecret 매니페스트 출력'

root=$(cd "$(dirname "$0")/.." && pwd)
schema=$root/secrets.schema.yaml
namespace=bot-platform

die() {
  echo "secrets.sh: $*" >&2
  exit 1
}

[ $# -gt 0 ] || die "$usage"
cmd=$1
shift
case $cmd in
  files) allowed=' --env --out ' ;;
  check) allowed=' --out ' ;;
  k8s) allowed=' --env --context ' ;;
  external) allowed=' --store --store-kind --remote-prefix ' ;;
  *) die "$usage" ;;
esac

env_file=$root/.env
out=$root/out/secrets
context=
store=
store_kind=ClusterSecretStore
remote_prefix=bot-platform/
while [ $# -gt 0 ]; do
  case $allowed in
    *" $1 "*) ;;
    *) die "${cmd}에 없는 인자가 있음"$'\n'"$usage" ;;
  esac
  if [ $# -lt 2 ] || [ -z "$2" ]; then die "$1 뒤에 값이 없음"; fi
  case $1 in
    --env) env_file=$2 ;;
    --out) out=$2 ;;
    --context) context=$2 ;;
    --store) store=$2 ;;
    --store-kind) store_kind=$2 ;;
    --remote-prefix) remote_prefix=$2 ;;
  esac
  shift 2
done

command -v yq >/dev/null || die "yq 없음"

# <Secret>|<키>|<env 이름>|<derive>|<k8s에서 만드는 주체>
# shellcheck disable=SC2016  # $s와 $by는 yq 변수
entries=$(yq -r '.secrets[] | .name as $s | (.k8s // "") as $by | .keys[] |
  [$s, .key, .env // "", .derive // "", $by] | join("|")' "$schema")
[ -n "$entries" ] || die "secrets.schema.yaml에 키가 없음"

# 권한이 정확히 0600인 일반 파일인지. 인자가 -H면 심볼릭 링크를 따라감
mode_0600() {
  [ -n "$(find "$@" -prune -type f -perm 600)" ]
}

# 소유자만 쓰는 폴더인지. 리눅스에서 상위 폴더의 setgid를 물려받은 2700도 같게 봄
private_dir() {
  [ -n "$(find -H "$1" -prune -type d \( -perm 700 -o -perm 2700 \))" ]
}

# 저장소 안의 대상은 git이 무시하는 경로만 받음
# 심볼릭 링크를 풀고 -ef로 비교해 경로 표기가 달라도 저장소 안인지 알아냄
require_ignored() {
  local secret key var derive by dir rest rel rc
  # 저장소가 아닌 복사본에는 커밋될 곳이 없음
  [ -e "$root/.git" ] || return 0
  while IFS='|' read -r secret key var derive by; do
    dir=$out/$secret
    case $dir in /*) ;; *) dir=$PWD/$dir ;; esac
    rest=$key
    while [ ! -d "$dir" ]; do
      [ "${dir##*/}" != .. ] || die "없는 폴더 뒤에 ..이 있음: $out"
      rest=${dir##*/}/$rest
      dir=${dir%/*}
      dir=${dir:-/}
    done
    dir=$(cd -P "$dir" && pwd -P)
    rel=
    while [ ! "$dir" -ef "$root" ] && [ "$dir" != / ]; do
      rel=${dir##*/}/$rel
      dir=${dir%/*}
      dir=${dir:-/}
    done
    [ "$dir" -ef "$root" ] || continue
    rc=0
    git -C "$root" check-ignore -q -- "$rel$rest" || rc=$?
    # 1은 무시되지 않음. 그 밖은 git이 답하지 못한 것(소유자가 다른 저장소 등)
    case $rc in
      0) ;;
      1) die "저장소 안인데 git이 무시하지 않는 경로: $out/$secret/$key" ;;
      *) die "git이 실패해(종료 코드 $rc) 무시 여부를 확인하지 못함: $out/$secret/$key"$'\n'"위의 git 오류 확인. 저장소 소유자가 달라 거부되면 docs/design/secrets.md의 safe.directory 안내를 따름" ;;
    esac
  done <<<"$entries"
}

env_names=()
env_values=()

# .env를 실행하지 않고 읽음. 오류에는 줄 번호와 변수 이름만 씀
load_env() {
  local line n=0 name value seen=' '
  [ -f "$env_file" ] || die "비밀값 파일이 없음: $env_file"
  mode_0600 -H "$env_file" || die "권한이 0600이 아님: $env_file (chmod 600)"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    case $line in '' | '#'*) continue ;; esac
    [[ $line =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || die "$env_file ${n}번째 줄: 이름=값 형식이 아님"
    name=${line%%=*}
    value=${line#*=}
    case $value in
      \"* | \'*) die "$env_file ${n}번째 줄: ${name} 값을 따옴표 없이 적음" ;;
      [[:space:]]* | *[[:space:]]) die "$env_file ${n}번째 줄: ${name} 값의 앞뒤에 공백이나 CR이 있음" ;;
    esac
    case $seen in *" $name "*) die "$env_file ${n}번째 줄: ${name}이 두 번 나옴" ;; esac
    seen="$seen$name "
    env_names+=("$name")
    env_values+=("$value")
  done <"$env_file"
}

# 결과는 found에 둠
lookup() {
  local i
  found=
  for ((i = 0; i < ${#env_names[@]}; i++)); do
    if [ "${env_names[$i]}" = "$1" ]; then
      found=${env_values[$i]}
      return
    fi
  done
}

# 이 명령이 만드는 설정에 넣을 계정
seaweedfs_accounts() {
  CMD=$cmd yq -r '.secrets[] | select(has("seaweedfs") and (.seaweedfsOnly // strenv(CMD)) == strenv(CMD)) | .name' "$schema"
}

# seaweedfs_config <값을 찾는 함수>
# 내장 SeaweedFS의 S3 계정 설정. 첫 계정은 Langfuse 차트가 만드는 것과 같은 구조이고 나머지는 스키마의 정책만 받음
# 함수는 <Secret> <키>를 받아 found를 정함. 값은 인자가 아닌 환경 변수로 yq에 넘김
seaweedfs_config() {
  local get=$1 config ak name
  "$get" langfuse-s3 accessKey
  ak=$found
  "$get" langfuse-s3 secretKey
  config=$(AK=$ak SK=$found yq -n -o=json -I0 '{"identities": [{"name": strenv(AK),
    "credentials": [{"accessKey": strenv(AK), "secretKey": strenv(SK)}],
    "actions": ["Admin", "Read", "Write", "List", "Tagging"]}]}')
  for name in $(seaweedfs_accounts); do
    "$get" "$name" access-key
    ak=$found
    "$get" "$name" secret-key
    # shellcheck disable=SC2016  # $policy는 yq 변수
    config=$(CONFIG=$config NAME=$name AK=$ak SK=$found yq -o=json -I0 '
      (.secrets[] | select(.name == strenv(NAME)) | {"Version": "2012-10-17", "Statement": .seaweedfs} | to_json(0)) as $policy |
      strenv(CONFIG) | from_json |
      .identities += [{"name": strenv(NAME), "credentials": [{"accessKey": strenv(AK), "secretKey": strenv(SK)}],
        "policyNames": [strenv(NAME)]}] |
      .policies += [{"name": strenv(NAME), "content": $policy}]' "$schema")
  done
  # Postgres 백업을 이 저장소에 두는 곳은 로컬 쿠버네티스뿐. 다른 대상에는 원격 저장소의 키를 넣지 않음
  if [ "$cmd" = k8s ]; then
    "$get" postgres-backup-s3 access-key
    ak=$found
    "$get" postgres-backup-s3 secret-key
    config=$(CONFIG=$config AK=$ak SK=$found yq -n -o=json -I0 'strenv(CONFIG) | from_json |
      .identities += [{"name": "postgres-backup", "credentials": [{"accessKey": strenv(AK), "secretKey": strenv(SK)}],
        "actions": ["Read:postgres-backup", "Write:postgres-backup", "List:postgres-backup", "Tagging:postgres-backup"]}]')
  fi
  printf '%s' "$config"
}

# 스키마의 <Secret> <키>에 맞는 .env 값
env_value() {
  lookup "$(awk -F'|' -v s="$1" -v k="$2" '$1 == s && $2 == k { print $3 }' <<<"$entries")"
}

# PgBouncer의 userlist.txt, OpenSearch 헬스체크의 curl 설정, 계정을 만드는 JSON이 큰따옴표 안에 그대로 넣는 비밀번호
# *-db는 PgBouncer를 거치는 서비스 역할(docs/design/roles.md)
goes_into_quotes() {
  case $1 in
    *-db | opensearch-*) return 0 ;;
    *) return 1 ;;
  esac
}

# .env의 값을 $work/<Secret>/<키> 파일로 만듦. 빠진 키가 하나라도 있으면 아무것도 내보내지 않음
stage() {
  local secret key var derive by missing=() quoted=()
  load_env
  while IFS='|' read -r secret key var derive by; do
    [ -n "$var" ] || continue
    lookup "$var"
    [ -n "$found" ] || missing+=("$var")
    if goes_into_quotes "$secret"; then
      case $found in *[\"\\]*) quoted+=("$var") ;; esac
    fi
  done <<<"$entries"
  [ ${#missing[@]} -eq 0 ] || die "$env_file에 없거나 빈 키: ${missing[*]}"
  [ ${#quoted[@]} -eq 0 ] || die "$env_file에서 큰따옴표나 역슬래시가 든 값(인증 설정이 깨짐): ${quoted[*]}"

  while IFS='|' read -r secret key var derive by; do
    mkdir -p "$work/$secret"
    case $derive in
      '')
        lookup "$var"
        printf '%s' "$found" >"$work/$secret/$key"
        ;;
      seaweedfs)
        seaweedfs_config env_value >"$work/$secret/$key"
        ;;
      *) die "모르는 derive: $derive" ;;
    esac
  done <<<"$entries"
}

make_work() {
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
}

write_files() {
  local secret key var derive by count=0
  make_work
  stage
  require_ignored
  # 한 곳이라도 쓸 수 없으면 아무 파일도 바꾸지 않게 대상 경로를 모두 확인한 뒤에 옮김
  while IFS='|' read -r secret key var derive by; do
    # 컨테이너 런타임이 없는 파일 자리에 폴더를 만들면 mv가 그 안으로 들어감
    [ ! -d "$out/$secret/$key" ] || die "파일 자리에 폴더가 있음: $out/$secret/$key"
  done <<<"$entries"
  mkdir -p "$out"
  chmod 700 "$out"
  while IFS='|' read -r secret key var derive by; do
    mkdir -p "$out/$secret"
    chmod 700 "$out/$secret"
  done <<<"$entries"
  while IFS='|' read -r secret key var derive by; do
    mv -f "$work/$secret/$key" "$out/$secret/$key"
    count=$((count + 1))
  done <<<"$entries"
  echo "비밀값 파일 ${count}개 생성: $out"
}

check_files() {
  local secret key var derive by file dir rc bad=0 count=0
  require_ignored
  # 빈 줄은 $out 자체
  while IFS= read -r secret; do
    dir=$out${secret:+/$secret}
    if [ -d "$dir" ] && ! private_dir "$dir"; then
      echo "secrets.sh: 권한 0700인 폴더가 아님: $dir" >&2
      bad=1
    fi
  done < <(echo; cut -d'|' -f1 <<<"$entries" | uniq)
  while IFS='|' read -r secret key var derive by; do
    file=$out/$secret/$key
    count=$((count + 1))
    if [ ! -e "$file" ]; then
      echo "secrets.sh: 빠진 키: $secret/$key" >&2
      bad=1
    elif ! mode_0600 "$file"; then
      echo "secrets.sh: 권한 0600인 일반 파일이 아님: $file" >&2
      bad=1
    elif [ ! -s "$file" ]; then
      echo "secrets.sh: 빈 파일: $file" >&2
      bad=1
    elif goes_into_quotes "$secret"; then
      rc=0
      grep -q '["\]' "$file" || rc=$?
      # 1은 없음. 그 밖은 파일을 읽지 못한 것
      case $rc in
        0)
          echo "secrets.sh: 큰따옴표나 역슬래시가 든 값(인증 설정이 깨짐): $file" >&2
          bad=1
          ;;
        1) ;;
        *)
          echo "secrets.sh: 읽지 못해 값의 문자를 확인하지 못함: $file" >&2
          bad=1
          ;;
      esac
    fi
  done <<<"$entries"
  [ "$bad" -eq 0 ] || exit 1
  echo "비밀값 파일 ${count}개 확인: $out"
}

apply_k8s() {
  local secret key var derive by args name
  [ -n "$context" ] || die "k8s에는 --context가 필요함. 현재 컨텍스트를 대신 쓰지 않음"
  command -v kubectl >/dev/null || die "kubectl 없음"
  make_work
  stage
  : >"$work/manifests.yaml"
  for name in $(cut -d'|' -f1 <<<"$entries" | uniq); do
    args=()
    while IFS='|' read -r secret key var derive by; do
      if [ "$secret" != "$name" ] || [ -n "$by" ]; then continue; fi
      args+=("--from-file=$key=$work/$secret/$key")
    done <<<"$entries"
    [ ${#args[@]} -gt 0 ] || continue
    echo --- >>"$work/manifests.yaml"
    kubectl create secret generic "$name" -n "$namespace" "${args[@]}" \
      --dry-run=client -o yaml >>"$work/manifests.yaml"
  done
  # 서버 측 적용은 값이 든 last-applied 주석을 남기지 않음
  kubectl --context "$context" apply --server-side --field-manager=bot-platform-secrets \
    -f "$work/manifests.yaml"
}

# <Secret> <키> 자리에 넣어 두었다가 템플릿으로 바꿀 이름
external_name() {
  case $1 in
    langfuse-s3) found=__$2__ ;;
    *) found=__$1_$2__ found=${found//-/_} ;;
  esac
}

external_manifests() {
  local name keys derived doc template accounts
  [ -n "$store" ] || die "external에는 --store가 필요함"
  # 저장소에서 받은 값을 External Secrets의 템플릿이 같은 구조로 조립함
  template=$(seaweedfs_config external_name | sed 's/"__\([A-Za-z0-9_]*\)__"/{{ .\1 | toJson }}/g')
  accounts=$(seaweedfs_accounts)
  for name in $(cut -d'|' -f1 <<<"$entries" | uniq); do
    keys=$(awk -F'|' -v s="$name" '$1 == s && $4 == "" && $5 == "" { print $2 }' <<<"$entries")
    [ -n "$keys" ] || continue
    doc=$(NAME=$name NS=$namespace STORE=$store KIND=$store_kind REMOTE=$remote_prefix$name KEYS=$keys \
      yq -n '{"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret",
        "metadata": {"name": strenv(NAME), "namespace": strenv(NS)},
        "spec": {"secretStoreRef": {"name": strenv(STORE), "kind": strenv(KIND)},
          "target": {"name": strenv(NAME)},
          "data": [strenv(KEYS) | split("\n") | .[] |
            {"secretKey": ., "remoteRef": {"key": strenv(REMOTE), "property": .}}]}}')
    derived=$(awk -F'|' -v s="$name" '$1 == s && $4 == "seaweedfs" { print $2 }' <<<"$entries")
    if [ -n "$derived" ]; then
      # 템플릿을 쓰면 적은 키만 Secret에 남으므로 받은 키도 모두 적음
      doc=$(TEMPLATE=$template KEYS=$keys DERIVED=$derived \
        yq '.spec.target.template.data = ([strenv(KEYS) | split("\n") | .[] |
            {"key": ., "value": "{{ ." + . + " }}"}] | from_entries) |
          .spec.target.template.data[strenv(DERIVED)] = strenv(TEMPLATE)' <<<"$doc")
      # 다른 Secret의 키는 템플릿만 읽고 이 Secret에 남지 않음
      # shellcheck disable=SC2016  # $a와 $k는 yq 변수
      doc=$(ACCOUNTS=$accounts PREFIX=$remote_prefix \
        yq '.spec.data += [strenv(ACCOUNTS) | split("\n") | .[] | . as $a | ("access-key", "secret-key") | . as $k |
          {"secretKey": ($a + "_" + $k | sub("-", "_")), "remoteRef": {"key": strenv(PREFIX) + $a, "property": $k}}]' <<<"$doc")
    fi
    printf -- '---\n%s\n' "$doc"
  done
}

case $cmd in
  files) write_files ;;
  check) check_files ;;
  k8s) apply_k8s ;;
  external) external_manifests ;;
esac
