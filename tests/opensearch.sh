#!/usr/bin/env bash
# images/opensearch의 이미지, 인증서와 보안 설정, 온톨로지의 계정. 이미지를 빌드해 데모 설정으로 띄웠다가 배포할 설정으로 바꿔 띄우고
# 끝나면 지움. OpenSearch는 한 번에 하나만 돎. 비밀값은 매번 만드는 가짜 값
# 되는 요청의 원본은 ontology의 search/opensearch/opensearch.go. 권한 표는 docs/design/opensearch.md 「계정」
# 사용법: tests/opensearch.sh [static]
#   인자 없음  전부
#   static     차트와 Compose의 설정, 이미지의 태그만. 컨테이너를 띄우지 않음
# 테스트 함수는 마지막 반복문에서 이름으로 부름. 작은따옴표 안의 $는 yq 변수. A && B || { 실패 }는 둘 중 하나라도 실패하면 실패
# shellcheck disable=SC2015,SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit

mode=${1:-all}
case $mode in all | static) ;; *) echo "사용법: tests/opensearch.sh [static]" >&2; exit 2 ;; esac
chart=charts/bot-platform
accounts=$chart/templates/opensearch
tools="docker helm yq git"
[ "$mode" = static ] || tools="$tools curl openssl crane"
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r archive; do
  [ -f "$chart/charts/$archive" ] || { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")

tmp=$(mktemp -d)
name=opensearch-test-$$
image=bot-deploy-opensearch-test:$$
cleanup() {
  docker rm -f "$name" "$name-proxy" "$name-client" "$name-plugin" >/dev/null 2>&1
  docker volume rm "$name" >/dev/null 2>&1
  docker network rm "$name" >/dev/null 2>&1
  docker image rm "$image" >/dev/null 2>&1
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

same() { diff <(printf '%s\n' "$1") <(printf '%s\n' "$2") || { echo "$3"; return 1; }; }

# --- 설정

# 두 대상이 같은 스크립트와 역할을 같은 자리에 붙이고, 계정마다 비밀값 하나씩만 더 읽음
targets_run_same_script() {
  local target file
  local -a args
  for target in local company; do
    args=(-f "values-$target.yaml")
    [ "$target" = local ] || args+=(-f tests/fixtures/values/company-site.yaml)
    helm template bot-platform "$chart" -n bot-platform "${args[@]}" >"$tmp/$target.yaml" 2>"$tmp/err" ||
      { cat "$tmp/err"; return 1; }
    for file in accounts.sh ontology-indexer.json ontology-api.json; do
      same "$(cat "$accounts/_$file.tpl")" "$(F=$file yq 'select(.kind == "ConfigMap" and .metadata.name == "opensearch-accounts") |
        .data[strenv(F)]' "$tmp/$target.yaml")" "$target: $file" || return 1
    done
    yq -N 'select(.kind == "Job" and .metadata.name == "opensearch-accounts") | .spec.template.spec.volumes[] |
      select(has("secret")) | .secret.secretName + "/" + .secret.items[].key' "$tmp/$target.yaml" >"$tmp/refs"
    same "$(printf '%s/password\n' opensearch-admin opensearch-ontology-indexer opensearch-ontology-api; echo opensearch-tls/ca.crt)" \
      "$(cat "$tmp/refs")" "$target: 읽는 비밀값" &&
      same "$(yq -N 'select(.kind == "StatefulSet" and .metadata.name == "opensearch-cluster-master") | .spec.template.spec.containers[0].image' "$tmp/$target.yaml")" \
        "$(yq -N 'select(.kind == "Job" and .metadata.name == "opensearch-accounts") | .spec.template.spec.containers[0].image' "$tmp/$target.yaml")" "$target: 이미지" || return 1
  done
  same "$(printf '../%s\n' "$accounts/_accounts.sh.tpl" "$accounts/_ontology-indexer.json.tpl" "$accounts/_ontology-api.json.tpl")" \
    "$(yq '.services.opensearch-accounts.configs[].source as $c | .configs[$c].file' compose/data.yaml)" "Compose의 파일" &&
    same "$(printf '/etc/opensearch-accounts/%s\n' accounts.sh ontology-indexer.json ontology-api.json)" \
      "$(yq '.services.opensearch-accounts.configs[].target' compose/data.yaml)" "Compose의 자리" &&
    same "$(printf '/run/secrets/%s/password\n' opensearch-admin opensearch-ontology-indexer opensearch-ontology-api; echo /run/secrets/opensearch-ca/ca.crt)" \
      "$(yq '.services.opensearch-accounts.secrets[].target' compose/data.yaml)" "Compose의 비밀값" &&
    same "$(yq '.services.opensearch.image' compose/data.yaml)" "$(yq '.services.opensearch-accounts.image' compose/data.yaml)" "Compose의 이미지"
}

# compose_text <yq 식>: Compose가 $$를 $로 바꾼 뒤의 글
compose_text() { yq "$1" compose/data.yaml | sed 's/\$\$/$/g'; }

# 두 대상이 같은 보안 설정을 쓰고 데모 설정을 만들지 않음. 앞의 테스트가 렌더링한 파일을 씀
targets_use_same_security_config() {
  local target server='select(.kind == "StatefulSet" and .metadata.name == "opensearch-cluster-master") | .spec.template.spec'
  for target in local company; do
    same "$(yq -N 'select(.kind == "ConfigMap" and .metadata.name == "opensearch-cluster-master-config") | .data["opensearch.yml"]' "$tmp/$target.yaml")" \
      "$(compose_text '.configs.opensearch-config.content')" "$target: opensearch.yml" &&
      same "$(yq -N 'select(.kind == "ConfigMap" and .metadata.name == "opensearch-internal-users") | .data["internal_users.yml"]' "$tmp/$target.yaml")" \
        "$(cat "compose/$(yq '.configs.opensearch-internal-users.file' compose/data.yaml)")" "$target: internal_users.yml" &&
      same "$(yq '.services.opensearch.environment.DISABLE_INSTALL_DEMO_CONFIG' compose/data.yaml)" \
        "$(yq -N "$server | .containers[0].env[] | select(.name == \"DISABLE_INSTALL_DEMO_CONFIG\") | .value" "$tmp/$target.yaml")" "$target: 데모 설정" &&
      same "$(yq '.services.opensearch | (.configs + .secrets)[].target | select(. == "*/config/*")' compose/data.yaml | sed 's|/certs/.*|/certs|' | sort -u)" \
        "$(yq -N "$server | .containers[0].volumeMounts[].mountPath | select(. == \"*/config/*\")" "$tmp/$target.yaml" | sort)" "$target: 자리" || return 1
  done
}

# OpenSearch에 접속하는 것은 모두 서버의 인증서를 검증함
clients_verify_server() {
  local path
  for path in "$accounts/_accounts.sh.tpl" "$chart"/templates/pg-security/_audit-{index.sh,log}.tpl compose/{data,postgres/audit}.yaml ci/compose/smoke.sh; do
    ! grep -nE 'insecure|curl( .*)? -[a-zA-Z]*k|opensearch.*http://' "$path" || { echo "$path: 검증하지 않는 접속"; return 1; }
  done
}

# --- 이미지

# 플러그인은 서버와 같은 버전만 뜸. 배포에 고정한 버전과도 같아야 바꿔 끼울 수 있음
image_is_pinned_version_with_nori() {
  local want
  want=$(yq '.images[] | select(.name == "opensearch") | .tag' versions.yaml)
  want=${want%%-*}
  [ "$(grep -c "^FROM .*docker.io/opensearchproject/opensearch:$want@sha256:[0-9a-f]\{64\}\( AS plugin\)\{0,1\}$" images/opensearch/Dockerfile)" -eq 2 ] ||
    { echo "기반 이미지가 $want 이 아님"; return 1; }
  docker build -q -t "$image" images/opensearch >"$tmp/build" 2>&1 || { cat "$tmp/build"; return 1; }
}

pinned_ref() { yq '.images[] | select(.name == "opensearch") | .repository + ":" + .tag + "@" + .digest' versions.yaml; }

# 태그의 뒤 12자는 images/opensearch/의 트리 해시. Compose의 이미지 셋도 같은 다이제스트를 씀(Helm은 tests/schema.sh가 봄)
pinned_tag_matches_source() {
  local tree version
  # 커밋하지 않은 변경도 봄. 저장소의 인덱스는 건드리지 않음
  cp "$(git rev-parse --git-path index)" "$tmp/index" &&
    GIT_INDEX_FILE=$tmp/index git add -A images/opensearch &&
    tree=$(GIT_INDEX_FILE=$tmp/index git write-tree --prefix=images/opensearch/) || return 1
  version=$(sed -n 's|^FROM docker.io/opensearchproject/opensearch:\([^@]*\)@.*|\1|p' images/opensearch/Dockerfile)
  same "ghcr.io/ai-workkit/opensearch:$version-${tree:0:12}" "$(pinned_ref | cut -d@ -f1)" "images/opensearch/의 태그" &&
    same "$(pinned_ref | sed 'p;p')" "$(yq '.services | (.opensearch, .opensearch-accounts, .pg-audit-index) | .image' compose/data.yaml)" "Compose의 이미지"
}

# files <폴더>: 파일마다 sha256과 경로
files() { (cd "$1" && find . -type f -exec openssl sha256 -r {} + | LC_ALL=C sort -k2); }

# 고정한 이미지에서 소스가 더한 것은 맨 위 층 하나. 그 층의 파일이 방금 빌드한 것과 같은지 두 아키텍처에서 봄
pinned_plugin_matches_source() {
  local arch ref layer dir=usr/share/opensearch/plugins/analysis-nori
  mkdir -p "$tmp/built/${dir%/*}" && docker create --name "$name-plugin" "$image" >/dev/null &&
    docker cp "$name-plugin:/$dir" "$tmp/built/$dir" >/dev/null 2>&1 && docker rm -v "$name-plugin" >/dev/null || return 1
  [ -n "$(files "$tmp/built")" ] || { echo "빌드한 이미지에 플러그인이 없음"; return 1; }
  ref=$(pinned_ref | sed 's/:[^:@]*@/@/')
  for arch in amd64 arm64; do
    layer=$(crane manifest --platform "linux/$arch" "$ref" | yq -p=json -oy '.layers[-1].digest') && mkdir -p "$tmp/pinned/$arch" &&
      crane blob "${ref%@*}@$layer" | tar -xz -C "$tmp/pinned/$arch" || return 1
    same "$(files "$tmp/built")" "$(files "$tmp/pinned/$arch")" "$arch 플러그인 파일" || return 1
  done
}

# code <계정> <메서드> <경로> [본문]: 그 계정으로 보낸 요청의 상태 코드. 답은 $tmp/body
code() {
  local account=$1 method=$2 path=$3
  [ $# -lt 4 ] || set -- -H 'Content-Type: application/x-ndjson' --data-binary "$4"
  [ "$1" != "$account" ] || set --
  : >"$tmp/body"
  curl -sS "${trust[@]}" -m 30 -o "$tmp/body" -w '%{http_code}' -X "$method" \
    -K <(printf 'user = "%s:%s"\n' "${account#opensearch-}" "$(cat "$tmp/secrets/$account/password")") "$@" "$url$path" 2>"$tmp/curl"
}
# expect <상태 코드> <계정> <메서드> <경로> [본문]
expect() {
  local want=$1 got
  shift
  got=$(code "$@")
  [ "$got" = "$want" ] || { echo "$1 $2 $3: 기대값 $want, 실제 값 $got"; cat "$tmp/body" "$tmp/curl"; echo; return 1; }
}
# expect_bulk <상태 코드> <계정> <경로> <본문>: 묶음 쓰기는 문서가 거부돼도 200이라 문서마다의 코드를 봄
expect_bulk() {
  local want=$1 got
  shift
  got=$(code "$1" POST "$2" "$3")
  [ "$got" != 200 ] || got=$(yq -p=json -oy '[.items[].index.status] | join(" ")' "$tmp/body")
  [ "$got" = "$want" ] || { echo "$1 $2: 기대값 $want, 실제 값 $got"; cat "$tmp/body" "$tmp/curl"; echo; return 1; }
}
# document <별칭> <제목>: 묶음 쓰기의 두 줄. $'...'는 끝의 줄바꿈을 남기려는 것
document() { doc+="{\"index\":{\"_index\":\"$1\",\"_id\":\"a\",\"version\":1,\"version_type\":\"external_gte\"}}"$'\n'"{\"title\":\"$2\"}"$'\n'; }

url=https://opensearch-cluster-master:9200
admin=opensearch-admin indexer=opensearch-ontology-indexer api=opensearch-ontology-api
old=ontology-search-20270101t000000.000 new=ontology-search-20270102t000000.000
index='{"settings":{"number_of_replicas":0,"analysis":{"tokenizer":{"korean":{"type":"nori_tokenizer","decompound_mode":"mixed"}},
  "analyzer":{"korean":{"type":"custom","tokenizer":"korean","filter":["nori_part_of_speech","lowercase"]}}}},
  "mappings":{"dynamic":"strict","properties":{"title":{"type":"text","analyzer":"korean"}}}'

run_accounts() { docker exec "$name" bash -o pipefail /etc/opensearch-accounts/accounts.sh >"$tmp/accounts" 2>&1 || { cat "$tmp/accounts"; return 1; }; }

# start_server <준비를 보는 명령> <docker create 인자>...: 같은 볼륨으로 띄우고 기다림. 컨테이너에 넣을 파일은 $tmp/root와 $tmp/config
# 파일을 붙이지 않고 복사함. Docker가 이 폴더를 볼 수 없는 기기에서도 돎
# 설정 폴더는 서버가 쓰므로 하나씩 넣음. 폴더째 복사하면 소유자가 root로 바뀌어 뜨지 못함
start_server() {
  local ready=$1 start=$SECONDS file
  shift
  chmod -R a+rX "$tmp/root" "$tmp/config"
  docker create --name "$name" --memory 1536m -p 127.0.0.1::9200 -p 127.0.0.1::9300 -v "$name:/usr/share/opensearch/data" \
    --add-host opensearch-cluster-master:127.0.0.1 -e discovery.type=single-node -e network.host=0.0.0.0 -e OPENSEARCH_JAVA_OPTS='-Xms512m -Xmx512m' \
    --entrypoint sh "$@" "$image" -euc "$(compose_text '.services.opensearch.entrypoint[2]')" >"$tmp/create" 2>&1 &&
    docker cp "$tmp/root/." "$name:/" >>"$tmp/create" 2>&1 || { cat "$tmp/create"; return 1; }
  for file in opensearch.yml opensearch-security/internal_users.yml certs; do
    [ ! -e "$tmp/config/$file" ] || docker cp "$tmp/config/$file" "$name:/usr/share/opensearch/config/$file" >>"$tmp/create" 2>&1 || { cat "$tmp/create"; return 1; }
  done
  docker start "$name" >>"$tmp/create" 2>&1 || { cat "$tmp/create"; return 1; }
  transport=$(docker port "$name" 9300 | head -1)
  trust=("${verify[@]}" --connect-to "::$(docker port "$name" 9200 | head -1)")
  until "$ready"; do
    [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] && [ $((SECONDS - start)) -lt 600 ] ||
      { echo "답하지 않음"; docker inspect -f '종료 코드 {{.State.ExitCode}}, OOM {{.State.OOMKilled}}' "$name"; docker logs --tail 40 "$name"; cat "$tmp/curl" "$tmp/health"; return 1; }
    sleep 2
  done
}
admin_answers() { [ "$(code "$admin" GET /_cluster/health)" = 200 ]; }
compose_and_host_answer() { compose_healthcheck && admin_answers; }
compose_healthcheck() { docker exec "$name" sh -c "$(compose_text '.services.opensearch.healthcheck.test[1]')" 2>"$tmp/health"; }

# demo_users: 이미지에 든 계정. demo_code <이름>: 그 계정으로 보낸 요청의 상태 코드
demo_users() { yq 'del(._meta) | keys | .[]' "$tmp/demo/opensearch-security/internal_users.yml"; }
demo_code() { curl -s "${trust[@]}" -m 30 -o /dev/null -w '%{http_code}' -u "$1:$1" "$url/_plugins/_security/authinfo"; }
# demo_certificates: 이미지가 만든 인증서와 키의 짝. with_certificate <인증서> <키>: 그 인증서로 보낸 요청의 상태 코드
demo_certificates() {
  local key
  for key in "$tmp"/demo/*-key.pem; do echo "${key%-key.pem}.pem $key"; done
}
with_certificate() { curl -s "${trust[@]}" -m 30 -o /dev/null -w '%{http_code}' --cert "$1" --key "$2" "$url/pg-audit-2027.01/_doc/1"; }
# joins <인증서> <키>: 노드 사이의 포트가 그 인증서를 받아 주는지. 1.3은 거부를 접속 뒤에 알려 1.2로 봄
joins() { openssl s_client -connect "$transport" -tls1_2 -cert "$1" -key "$2" </dev/null >"$tmp/joins" 2>&1; }

# 이미지의 기본 설정으로 떠 있던 설치를 만듦. 뒤의 거부를 볼 대조군
demo_install_starts() {
  local user cert key open=0 joined=0
  (umask 077; local/random-env.sh >"$tmp/.env") && local/secrets.sh files --env "$tmp/.env" --out "$tmp/secrets" >/dev/null &&
    compose/tls/certs.sh issue "$tmp/secrets" >/dev/null || return 1
  mkdir -p "$tmp/config" "$tmp/root/run/secrets"
  cp "$tmp/secrets/$admin/password" "$tmp/root/run/secrets/opensearch-admin-password"
  # 이미지의 인증서에는 접속하는 이름이 없음
  verify=(-k)
  : >"$tmp/health"
  start_server admin_answers || return 1
  expect 201 "$admin" PUT '/pg-audit-2027.01/_doc/1?refresh=true' '{"text":"감사 기록"}' &&
    docker cp "$name:/usr/share/opensearch/config" "$tmp/demo" >/dev/null 2>&1 || return 1
  while read -r user; do
    [ "$user" = admin ] || [ "$(demo_code "$user")" = 200 ] || { echo "데모 계정이 없음: $user"; return 1; }
  done < <(demo_users)
  while read -r cert key; do
    [ "$(with_certificate "$cert" "$key")" != 200 ] || open=$((open + 1))
    ! joins "$cert" "$key" || joined=$((joined + 1))
  done < <(demo_certificates)
  [ "$open" -gt 0 ] && [ "$joined" -gt 0 ] || { echo "데모 인증서로 되는 요청이 없음"; return 1; }
  docker stop -t 60 "$name" >/dev/null && docker rm "$name" >/dev/null
}

# mounted_certificate <폴더> <판>: Secret을 붙인 폴더와 같은 모양. 파일은 ..data를, ..data는 판마다의 폴더를 가리킴
mounted_certificate() {
  mkdir -p "$1/..$2" && cp "$tmp/secrets/opensearch-tls/"* "$1/..$2/" || return 1
  # cert-manager가 쓰는 키의 형식
  openssl ec -in "$tmp/secrets/opensearch-tls/tls.key" -out "$1/..$2/tls.key" 2>/dev/null
}

# 같은 볼륨에 배포할 설정으로 바꿔 띄움. Compose의 진입 명령과 헬스체크를 그대로 씀
server_starts() {
  local file config=$tmp/config
  mkdir -p "$config/opensearch-security" "$config/certs" "$tmp/root/etc/opensearch-accounts" "$tmp/root/run/secrets/opensearch-ca"
  yq '.opensearch.config["opensearch.yml"]' "$chart/values.yaml" >"$config/opensearch.yml"
  cp "$accounts/_internal_users.yml.tpl" "$config/opensearch-security/internal_users.yml"
  mounted_certificate "$config/certs" one && ln -s ..one "$config/certs/..data" || return 1
  for file in tls.crt tls.key ca.crt; do ln -s "..data/$file" "$config/certs/$file"; done
  for file in accounts.sh ontology-indexer.json ontology-api.json; do cp "$accounts/_$file.tpl" "$tmp/root/etc/opensearch-accounts/$file"; done
  for file in "$admin" "$indexer" "$api"; do cp -R "$tmp/secrets/$file" "$tmp/root/run/secrets/"; done
  cp "$tmp/secrets/ca.crt" "$tmp/root/run/secrets/opensearch-ca/"
  verify=(--cacert "$tmp/secrets/ca.crt")
  start_server compose_and_host_answer -e DISABLE_INSTALL_DEMO_CONFIG=true
}

# 옛 볼륨의 감사 기록은 남고 계정은 admin 하나로 새로 시작함
demo_access_is_refused() {
  local user cert key
  expect 200 "$admin" GET /pg-audit-2027.01/_doc/1 && expect 200 "$admin" GET /_plugins/_security/api/internalusers &&
    same admin "$(yq -p=json -oy 'keys | .[]' "$tmp/body")" "처음의 계정" || return 1
  while read -r user; do
    [ "$(demo_code "$user")" = 401 ] || { echo "데모 계정이 남음: $user"; return 1; }
  done < <(demo_users)
  joins "$tmp/secrets/opensearch-tls/tls.crt" "$tmp/secrets/opensearch-tls/tls.key" || { cat "$tmp/joins"; echo "자기 인증서로 노드 사이의 포트에 접속하지 못함"; return 1; }
  while read -r cert key; do
    [ "$(with_certificate "$cert" "$key")" = 401 ] || { echo "데모 인증서가 통함: ${cert##*/}"; return 1; }
    ! joins "$cert" "$key" || { echo "데모 인증서로 노드 사이의 포트에 접속함: ${cert##*/}"; return 1; }
  done < <(demo_certificates)
}

# served: 지금 내주는 인증서의 일련번호
served() { openssl s_client -connect "${trust[${#trust[@]} - 1]#::}" </dev/null 2>/dev/null | openssl x509 -noout -serial; }
# 다시 시작하지 않고 갱신된 인증서를 읽음. kubelet이 Secret을 바꾸는 방법대로 ..data의 링크를 옮김
renewed_certificate_is_served() {
  local want start=$SECONDS config=/usr/share/opensearch/config/certs
  rm -r "$tmp/secrets/opensearch-tls" "$tmp/root" && compose/tls/certs.sh issue "$tmp/secrets" >/dev/null &&
    mounted_certificate "$tmp/root" two && chmod -R a+rX "$tmp/root" && docker cp "$tmp/root/..two" "$name:$config/" >/dev/null 2>&1 || return 1
  want=$(openssl x509 -in "$tmp/secrets/opensearch-tls/tls.crt" -noout -serial)
  [ "$(served)" != "$want" ] || { echo "바꾸기 전부터 새 인증서임"; return 1; }
  docker exec -u 0 "$name" sh -ec "cd $config && ln -s ..two ..data_tmp && mv -T ..data_tmp ..data" || return 1
  until [ "$(served)" = "$want" ]; do
    [ $((SECONDS - start)) -lt 60 ] || { echo "옛 인증서를 계속 내줌"; docker logs --tail 20 "$name"; return 1; }
    sleep 2
  done
  compose_healthcheck || { cat "$tmp/health"; return 1; }
}

# --- 접속하는 쪽

pinned() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
# answer_with <인증서 이름>: 그 인증서로 opensearch-cluster-master인 척하고 무엇이든 200으로 답하는 서버
answer_with() {
  docker rm -f "$name-proxy" >/dev/null 2>&1
  cat "$tmp/secrets/$1/tls.crt" "$tmp/secrets/$1/tls.key" >"$tmp/proxy/server.pem" && chmod -R a+rX "$tmp/proxy" &&
    docker create --name "$name-proxy" --memory 64m --network "$name" --network-alias opensearch-cluster-master "$(pinned haproxy)" \
      haproxy -W -db -f /proxy/haproxy.cfg >"$tmp/create" 2>&1 &&
    docker cp "$tmp/proxy" "$name-proxy:/" >>"$tmp/create" 2>&1 && docker start "$name-proxy" >>"$tmp/create" 2>&1 || { cat "$tmp/create"; return 1; }
}
# logged <컨테이너> <grep 인자>...: grep -q는 첫 일치에서 끝나 docker logs를 실패하게 만들 수 있어(pipefail) 끝까지 읽고 셈
logged() { local from=$1; shift; [ "$(docker logs "$from" 2>&1 | grep -c "$@")" -gt 0 ]; }
requests() { docker logs "$name-proxy" 2>&1 | grep -cE '"(GET|PUT|POST|DELETE|HEAD) '; }
# as_client <이미지> <docker create 인자>... -- <명령>...: $tmp/client를 넣고 띄움. 출력은 docker logs로 봄
as_client() {
  local from=$1
  local -a args=()
  shift
  while [ "$1" != -- ]; do args+=("$1"); shift; done
  shift
  docker rm -f "$name-client" >/dev/null 2>&1
  docker create --name "$name-client" --memory 256m --network "$name" "${args[@]}" "$from" "$@" >"$tmp/create" 2>&1 &&
    docker cp "$tmp/client/." "$name-client:/" >>"$tmp/create" 2>&1 && docker start "$name-client" >>"$tmp/create" 2>&1 || { cat "$tmp/create"; return 1; }
}
run_script() { as_client "$image" --entrypoint bash -- -o pipefail "$1" && [ "$(docker wait "$name-client")" = 0 ]; }
run_collector() {
  as_client "$(pinned opentelemetry-collector-contrib)" --user 0:0 -- --config=/etc/pg-audit/collector.yaml --feature-gates=stanza.synchronousLogEmitter
}

# 맞는 인증서에는 요청을 보내고, 같은 CA의 다른 이름이면 비밀번호를 보내기 전에 멈춤
clients_stop_on_wrong_name() {
  local script file start scripts=(/etc/opensearch-accounts/accounts.sh /etc/pg-audit/index.sh)
  local log=$tmp/client/var/lib/docker/containers/probe
  mkdir -p "$tmp/proxy" "$tmp/client/run/secrets" "$tmp/client/etc/opensearch-accounts" "$tmp/client/etc/pg-audit" "$log" "$tmp/client/var/lib/otelcol"
  printf '%s\n' global '  maxconn 64' '  log stdout format raw local0' defaults '  mode http' '  log global' '  option httplog' \
    '  timeout connect 5s' '  timeout client 10s' '  timeout server 10s' 'frontend fake' '  bind :9200 ssl crt /proxy/server.pem' \
    '  http-request return status 200 content-type application/json string "{}"' >"$tmp/proxy/haproxy.cfg"
  for file in "$admin" "$indexer" "$api"; do cp -R "$tmp/secrets/$file" "$tmp/client/run/secrets/"; done
  mkdir "$tmp/client/run/secrets/opensearch" "$tmp/client/run/secrets/opensearch-ca" && cp "$tmp/secrets/$admin/password" "$tmp/client/run/secrets/opensearch/" &&
    cp "$tmp/secrets/ca.crt" "$tmp/client/run/secrets/opensearch-ca/" || return 1
  for file in accounts.sh ontology-indexer.json ontology-api.json; do cp "$accounts/_$file.tpl" "$tmp/client/etc/opensearch-accounts/$file"; done
  for file in index.sh index.json retention.json; do cp "$chart/templates/pg-security/_audit-$file.tpl" "$tmp/client/etc/pg-audit/$file"; done
  # 서버를 5분 기다리는 재시도만 뺌
  for script in "${scripts[@]}"; do
    grep -q -- '--retry 60 ' "$tmp/client$script" && sed 's/--retry 60 /--retry 0 /' "$tmp/client$script" >"$tmp/script" && cp "$tmp/script" "$tmp/client$script" || return 1
  done
  cp compose/postgres/audit.yaml "$tmp/client/etc/pg-audit/collector.yaml"
  printf '%s\n' '{"log":"2027-01-01 00:00:00.000 UTC [1] LOG:  AUDIT: SESSION,1,1,DDL,CREATE TABLE,TABLE,public.x,create table x(),<none>\n","stream":"stderr","attrs":{"com.docker.compose.service":"temporal-pg"},"time":"2027-01-01T00:00:00.000000000Z"}' >"$log/probe-json.log"
  chmod -R a+rX "$tmp/client"
  docker network create "$name" >/dev/null || return 1

  for script in "${scripts[@]}"; do
    answer_with opensearch-tls && run_script "$script" && [ "$(requests)" -gt 0 ] ||
      { docker logs --tail 20 "$name-client"; docker logs --tail 20 "$name-proxy"; echo "맞는 인증서인데 실패함: $script"; return 1; }
    answer_with pgbouncer-tls || return 1
    ! run_script "$script" || { echo "이름이 다른 인증서인데 성공함: $script"; return 1; }
    logged "$name-client" 'curl: (60) .*opensearch-cluster-master' && [ "$(requests)" -eq 0 ] ||
      { docker logs --tail 20 "$name-client"; docker logs --tail 20 "$name-proxy"; echo "이름 때문에 멈춘 것이 아님: $script"; return 1; }
  done
  answer_with opensearch-tls && run_collector || return 1
  start=$SECONDS
  until [ "$(requests)" -gt 0 ]; do
    [ $((SECONDS - start)) -lt 120 ] || { docker logs --tail 20 "$name-client"; echo "맞는 인증서인데 수집기가 보내지 않음"; return 1; }
    sleep 2
  done
  answer_with pgbouncer-tls && run_collector || return 1
  start=$SECONDS
  # 프록시는 거부된 접속도 한 줄로 적음
  until logged "$name-proxy" -i 'handshake failure'; do
    [ $((SECONDS - start)) -lt 120 ] || { docker logs --tail 20 "$name-client"; docker logs --tail 20 "$name-proxy"; echo "수집기가 이름이 다른 인증서를 거부하지 않음"; return 1; }
    sleep 2
  done
  [ "$(requests)" -eq 0 ] || { echo "이름이 다른 인증서인데 수집기가 기록을 보냄"; return 1; }
}

# --- 계정

accounts_are_created() {
  expect 401 "$indexer" GET / && expect 401 "$api" GET / && run_accounts || return 1
  local account
  for account in "$admin" "$indexer" "$api"; do
    ! grep -qF -- "$(cat "$tmp/secrets/$account/password")" "$tmp/accounts" || { echo "출력에 비밀번호가 있음: $account"; return 1; }
  done
  expect 404 "$admin" GET /.opendistro_security && expect 200 "$admin" GET /_plugins/_security/api/internalusers &&
    same 'admin ontology-api ontology-indexer' "$(yq -p=json -oy 'keys | sort | join(" ")' "$tmp/body")" "계정의 목록"
}

# 재색인의 순서 그대로: 목록, 만들기, 두 색인에 쓰기, 보이게 하기, 별칭 옮기며 옛 색인 지우기, 남은 색인 지우기
indexer_reindexes() {
  local doc=
  document "$old-write" '결제 서비스'
  document "$new-write" '결제 서비스에서'
  expect 200 "$indexer" GET '/ontology-search*/_alias' && same '{}' "$(cat "$tmp/body")" "색인이 없을 때의 목록" &&
    expect 200 "$indexer" PUT "/$old" "$index,\"aliases\":{\"$old-write\":{}}}" &&
    expect 200 "$indexer" POST "/$old-write/_refresh" &&
    expect 200 "$indexer" POST /_aliases "{\"actions\":[{\"add\":{\"index\":\"$old\",\"alias\":\"ontology-search\"}}]}" &&
    expect 200 "$indexer" PUT "/$new" "$index,\"aliases\":{\"$new-write\":{}}}" &&
    expect 200 "$indexer" GET '/ontology-search*/_alias' &&
    same "$old $new" "$(yq -p=json -oy 'keys | sort | join(" ")' "$tmp/body")" "색인 목록" &&
    expect_bulk '201 201' "$indexer" '/_bulk?require_alias=true' "$doc" &&
    expect 200 "$indexer" POST "/$new-write/_refresh" &&
    expect 200 "$indexer" POST /_aliases \
      "{\"actions\":[{\"add\":{\"index\":\"$new\",\"alias\":\"ontology-search\"}},{\"remove_index\":{\"index\":\"$old\"}}]}" &&
    expect 200 "$indexer" PUT "/$old" "$index,\"aliases\":{\"$old-write\":{}}}" &&
    expect 200 "$indexer" DELETE "/$old"
}
api_searches_korean() {
  expect 200 "$api" POST '/ontology-search/_search?allow_partial_search_results=false' '{"query":{"match":{"title":"서비스"}}}' &&
    same 1 "$(yq -p=json -oy '.hits.hits | length' "$tmp/body")" "조사를 뗀 낱말로 찾은 수"
}

# 색인기는 문서를 읽거나 찾지 못하고 있는 색인의 매핑과 설정을 바꾸지 못함
indexer_has_nothing_else() {
  expect 403 "$indexer" POST /ontology-search/_search '{}' && expect 403 "$indexer" GET /ontology-search/_doc/a &&
    expect 403 "$indexer" DELETE /ontology-search/_doc/a &&
    expect 403 "$indexer" PUT "/$new/_mapping" '{"properties":{"x":{"type":"keyword"}}}' &&
    expect 403 "$indexer" PUT "/$new/_settings" '{"index":{"blocks.write":true}}' && stays_out "$indexer"
}
# 만드는 중이라 별칭이 없는 색인은 찾는 쪽에 보이지 않음
api_has_nothing_else() {
  expect 200 "$indexer" PUT "/$old" "$index,\"aliases\":{\"$old-write\":{}}}" &&
    expect 403 "$api" POST "/$old/_search" '{}' && expect 403 "$api" POST '/ontology-search*/_search' '{}' &&
    expect 200 "$indexer" DELETE "/$old" || return 1
  local doc=
  document "$new-write" x
  expect_bulk 403 "$api" '/_bulk?require_alias=true' "$doc" && expect 403 "$api" PUT /ontology-search/_doc/b '{"title":"x"}' &&
    expect 403 "$api" GET /ontology-search/_doc/a && expect 403 "$api" GET /ontology-search/_mapping &&
    expect 403 "$api" GET '/ontology-search*/_alias' && expect 403 "$api" POST /ontology-search/_refresh &&
    expect 403 "$api" PUT /ontology-search && expect 403 "$api" PUT /ontology-search-x && expect 403 "$api" DELETE "/$new" &&
    expect 403 "$api" POST /_aliases "{\"actions\":[{\"remove\":{\"index\":\"$new\",\"alias\":\"ontology-search\"}}]}" && stays_out "$api"
}
# stays_out <계정>: 감사 기록, 다른 색인, 계정, 클러스터 설정에 닿지 못함
stays_out() {
  expect 403 "$1" GET '/pg-audit-*/_search' && expect 403 "$1" GET /pg-audit-2027.01/_doc/1 &&
    expect 403 "$1" GET '/pg-audit-*/_alias' && expect 403 "$1" PUT /pg-audit-2027.01/_doc/2 '{"text":"x"}' &&
    expect_bulk 403 "$1" /pg-audit-2027.01/_bulk $'{"index":{"_id":"2"}}\n{"text":"x"}\n' &&
    expect 403 "$1" POST /pg-audit-2027.01/_refresh && expect 403 "$1" DELETE /pg-audit-2027.01 &&
    expect 403 "$1" PUT /pg-audit-2027.02 && expect 403 "$1" PUT /other && expect 403 "$1" GET /_cat/indices &&
    expect 403 "$1" GET /_cluster/health && expect 403 "$1" POST /_msearch $'{"index":"pg-audit-2027.01"}\n{}\n' &&
    expect 403 "$1" POST /_aliases '{"actions":[{"add":{"index":"pg-audit-2027.01","alias":"ontology-search"}}]}' &&
    expect 403 "$1" POST /_aliases '{"actions":[{"remove_index":{"index":"pg-audit-2027.01"}}]}' &&
    expect 403 "$1" DELETE /_plugins/_ism/policies/pg-audit && expect 403 "$1" GET /_plugins/_security/api/internalusers &&
    expect 403 "$1" PUT /_cluster/settings '{"persistent":{"action.auto_create_index":"true"}}'
}

# 다시 실행하면 바뀐 비밀번호로 바꾸고 옛 비밀번호는 거부됨
rerun_changes_password() {
  local old_password
  old_password=$(cat "$tmp/secrets/$api/password")
  printf '%s-2' "$old_password" >"$tmp/secrets/$api/password"
  cp "$tmp/secrets/$api/password" "$tmp/new-password" && chmod 644 "$tmp/new-password" &&
    docker cp "$tmp/new-password" "$name:/run/secrets/$api/password" >/dev/null 2>&1 && run_accounts &&
    expect 200 "$api" POST /ontology-search/_search '{}' || return 1
  printf '%s' "$old_password" >"$tmp/secrets/$api/password"
  expect 401 "$api" POST /ontology-search/_search '{}'
}

# admin의 비밀번호는 비밀값이 아니라 이 요청으로 바뀜
admin_password_changes() {
  local old_password
  old_password=$(cat "$tmp/secrets/$admin/password")
  expect 200 "$admin" PUT /_plugins/_security/api/internalusers/admin "{\"password\": \"$old_password-2\", \"backend_roles\": [\"admin\"]}" &&
    expect 401 "$admin" GET /pg-audit-2027.01/_doc/1 || return 1
  printf '%s-2' "$old_password" >"$tmp/secrets/$admin/password"
  # 헬스체크가 읽는 파일
  docker cp "$tmp/secrets/$admin/password" "$name:/run/secrets/opensearch-admin-password" >/dev/null 2>&1 &&
    docker exec -u 0 "$name" chmod 644 /run/secrets/opensearch-admin-password &&
    expect 200 "$admin" GET /pg-audit-2027.01/_doc/1
}

ran=0 failed=0
tests=(targets_run_same_script targets_use_same_security_config clients_verify_server pinned_tag_matches_source)
[ "$mode" = static ] || tests+=(image_is_pinned_version_with_nori pinned_plugin_matches_source demo_install_starts server_starts
  demo_access_is_refused accounts_are_created indexer_reindexes api_searches_korean indexer_has_nothing_else api_has_nothing_else
  rerun_changes_password admin_password_changes renewed_certificate_is_served clients_stop_on_wrong_name)
for t in "${tests[@]}"; do
  ran=$((ran + 1))
  if "$t"; then
    echo "ok $t"
  else
    echo "FAIL $t"
    failed=$((failed + 1))
    # 뒤의 테스트가 기대는 것
    case $t in image_is* | *_starts | accounts_are_created) break ;; esac
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
