#!/usr/bin/env bash
# images/opensearch의 이미지와 온톨로지의 OpenSearch 계정. 이미지를 빌드해 하나만 띄우고 끝나면 지움. 비밀값은 매번 만드는 가짜 값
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
trap 'docker rm -f -v "$name" "$name-plugin" >/dev/null 2>&1; docker image rm "$image" >/dev/null 2>&1; rm -rf "$tmp"' EXIT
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
    same "$(printf '%s/password\n' opensearch-admin opensearch-ontology-indexer opensearch-ontology-api)" "$(cat "$tmp/refs")" "$target: 읽는 비밀값" &&
      same "$(yq -N 'select(.kind == "StatefulSet" and .metadata.name == "opensearch-cluster-master") | .spec.template.spec.containers[0].image' "$tmp/$target.yaml")" \
        "$(yq -N 'select(.kind == "Job" and .metadata.name == "opensearch-accounts") | .spec.template.spec.containers[0].image' "$tmp/$target.yaml")" "$target: 이미지" || return 1
  done
  same "$(printf '../%s\n' "$accounts/_accounts.sh.tpl" "$accounts/_ontology-indexer.json.tpl" "$accounts/_ontology-api.json.tpl")" \
    "$(yq '.services.opensearch-accounts.configs[].source as $c | .configs[$c].file' compose/data.yaml)" "Compose의 파일" &&
    same "$(printf '/etc/opensearch-accounts/%s\n' accounts.sh ontology-indexer.json ontology-api.json)" \
      "$(yq '.services.opensearch-accounts.configs[].target' compose/data.yaml)" "Compose의 자리" &&
    same "$(printf '/run/secrets/%s/password\n' opensearch-admin opensearch-ontology-indexer opensearch-ontology-api)" \
      "$(yq '.services.opensearch-accounts.secrets[].target' compose/data.yaml)" "Compose의 비밀값" &&
    same "$(yq '.services.opensearch.image' compose/data.yaml)" "$(yq '.services.opensearch-accounts.image' compose/data.yaml)" "Compose의 이미지"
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
  curl -sk -m 30 -o "$tmp/body" -w '%{http_code}' -X "$method" \
    -K <(printf 'user = "%s:%s"\n' "${account#opensearch-}" "$(cat "$tmp/secrets/$account/password")") "$@" "$url$path"
}
# expect <상태 코드> <계정> <메서드> <경로> [본문]
expect() {
  local want=$1 got
  shift
  got=$(code "$@")
  [ "$got" = "$want" ] || { echo "$1 $2 $3: 기대값 $want, 실제 값 $got"; cat "$tmp/body"; echo; return 1; }
}
# expect_bulk <상태 코드> <계정> <경로> <본문>: 묶음 쓰기는 문서가 거부돼도 200이라 문서마다의 코드를 봄
expect_bulk() {
  local want=$1 got
  shift
  got=$(code "$1" POST "$2" "$3")
  [ "$got" != 200 ] || got=$(yq -p=json -oy '[.items[].index.status] | join(" ")' "$tmp/body")
  [ "$got" = "$want" ] || { echo "$1 $2: 기대값 $want, 실제 값 $got"; cat "$tmp/body"; echo; return 1; }
}
# document <별칭> <제목>: 묶음 쓰기의 두 줄. $'...'는 끝의 줄바꿈을 남기려는 것
document() { doc+="{\"index\":{\"_index\":\"$1\",\"_id\":\"a\",\"version\":1,\"version_type\":\"external_gte\"}}"$'\n'"{\"title\":\"$2\"}"$'\n'; }

admin=opensearch-admin indexer=opensearch-ontology-indexer api=opensearch-ontology-api
old=ontology-search-20270101t000000.000 new=ontology-search-20270102t000000.000
index='{"settings":{"number_of_replicas":0,"analysis":{"tokenizer":{"korean":{"type":"nori_tokenizer","decompound_mode":"mixed"}},
  "analyzer":{"korean":{"type":"custom","tokenizer":"korean","filter":["nori_part_of_speech","lowercase"]}}}},
  "mappings":{"dynamic":"strict","properties":{"title":{"type":"text","analyzer":"korean"}}}'

run_accounts() { docker exec "$name" bash -o pipefail /etc/opensearch-accounts/accounts.sh >"$tmp/accounts" 2>&1 || { cat "$tmp/accounts"; return 1; }; }

server_starts() {
  local file start=$SECONDS
  (umask 077; local/random-env.sh >"$tmp/.env") && local/secrets.sh files --env "$tmp/.env" --out "$tmp/secrets" >/dev/null || return 1
  mkdir -p "$tmp/run/secrets" "$tmp/etc/opensearch-accounts"
  for file in accounts.sh ontology-indexer.json ontology-api.json; do cp "$accounts/_$file.tpl" "$tmp/etc/opensearch-accounts/$file"; done
  for file in "$admin" "$indexer" "$api"; do cp -R "$tmp/secrets/$file" "$tmp/run/secrets/"; done
  chmod -R a+rX "$tmp/run" "$tmp/etc"
  # 파일을 붙이지 않고 복사함. Docker가 이 폴더를 볼 수 없는 기기에서도 돎
  docker create --name "$name" --memory 1536m -p 127.0.0.1::9200 --add-host opensearch-cluster-master:127.0.0.1 \
    -e discovery.type=single-node -e OPENSEARCH_JAVA_OPTS='-Xms512m -Xmx512m' --entrypoint sh "$image" -euc '
      OPENSEARCH_INITIAL_ADMIN_PASSWORD=$(cat /run/secrets/opensearch-admin/password)
      export OPENSEARCH_INITIAL_ADMIN_PASSWORD
      exec ./opensearch-docker-entrypoint.sh opensearch' >"$tmp/create" 2>&1 &&
    docker cp "$tmp/run/secrets" "$name:/run/" >>"$tmp/create" 2>&1 &&
    docker cp "$tmp/etc/opensearch-accounts" "$name:/etc/" >>"$tmp/create" 2>&1 &&
    docker start "$name" >>"$tmp/create" 2>&1 || { cat "$tmp/create"; return 1; }
  url=https://$(docker port "$name" 9200 | head -1)
  until [ "$(code "$admin" GET /_cluster/health)" = 200 ]; do
    [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] && [ $((SECONDS - start)) -lt 600 ] ||
      { echo "답하지 않음"; docker inspect -f '종료 코드 {{.State.ExitCode}}, OOM {{.State.OOMKilled}}' "$name"; docker logs --tail 20 "$name"; return 1; }
    sleep 2
  done
  expect 201 "$admin" PUT '/pg-audit-2027.01/_doc/1?refresh=true' '{"text":"감사 기록"}'
}

# --- 계정

accounts_are_created() {
  expect 401 "$indexer" GET / && expect 401 "$api" GET / && run_accounts || return 1
  local account
  for account in "$admin" "$indexer" "$api"; do
    ! grep -qF -- "$(cat "$tmp/secrets/$account/password")" "$tmp/accounts" || { echo "출력에 비밀번호가 있음: $account"; return 1; }
  done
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

ran=0 failed=0
tests=(targets_run_same_script pinned_tag_matches_source)
[ "$mode" = static ] || tests+=(image_is_pinned_version_with_nori pinned_plugin_matches_source server_starts accounts_are_created indexer_reindexes
  api_searches_korean indexer_has_nothing_else api_has_nothing_else rerun_changes_password)
for t in "${tests[@]}"; do
  ran=$((ran + 1))
  if "$t"; then
    echo "ok $t"
  else
    echo "FAIL $t"
    failed=$((failed + 1))
    # 뒤의 테스트가 기대는 것
    case $t in image_is* | server_starts | accounts_are_created) break ;; esac
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
