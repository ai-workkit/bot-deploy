#!/usr/bin/env bash
# Temporal DB를 원격 백업에서 복구한 뒤 디스패처를 다시 돌려도 같은 이벤트가 두 번 시작되지 않는지. 절차는 docs/runbooks/temporal/restore.md
# Compose의 runtime-pg, temporal-pg, 두 백업, Temporal 서버와 실제 디스패처(bot-runtime)만 띄움. 원격 저장소는 SeaweedFS 컨테이너
#   1. 커서가 복구 시점보다 앞: Temporal만 옛 시점으로 돌아감
#   2. 커서가 뒤: runtime-pg만 옛 시점으로 돌아가고 Temporal에는 실행이 남음
# 원격 저장소와 끊긴 동안 서버를 잃은 것으로 어긋남을 만듦. 두 저장소의 복구 시점이 언제 갈라지는지가 정해져 있음
# docker, yq, go, openssl, python3가 필요함. 앞 단계의 결과를 뒤에서 쓰므로 실패하면 멈춤. 만든 것은 끝날 때 지움
# 테스트 함수는 마지막 반복문에서 이름으로 부름. 작은따옴표 안의 $는 컨테이너의 셸이 풂. A && B || C는 둘 중 하나라도 실패하면 C
# shellcheck disable=SC2015,SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh
need docker yq go openssl python3

runtime_module=github.com/ai-workkit/bot-runtime
runtime_version=v0.0.0-20261231122518-a58c6d7a41cd
runbook=docs/runbooks/temporal

id=temporal-restore-$$
# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/$id.XXXXXX")
cleanup() {
  docker rm -fv "$id-dispatcher" "$id-s3" >/dev/null 2>&1
  [ ! -f "$tmp/test.env" ] || dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
  echo "$*"
  return 1
}
dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$id" \
    --env-file env/local.env --env-file "$tmp/test.env" -f compose/compose.yaml "$@"
}
sql() { dc exec -T -u postgres runtime-pg psql -XAtq -v ON_ERROR_STOP=1 -d runtime -c "$1"; }
image() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
tctl() { dc run --rm --no-deps -T --entrypoint temporal temporal-namespaces "$@" 2>"$tmp/cli" || { cat "$tmp/cli" >&2; return 1; }; }

# --- 원격 저장소와 복구

remote_on() { docker network connect --alias s3.test "${id}_backup" "$id-s3"; }
remote_off() { docker network disconnect "${id}_backup" "$id-s3"; }
bucket_made() {
  docker exec "$id-s3" sh -c 'echo "s3.bucket.create --name pg-backup" | weed shell >/dev/null 2>&1
    echo s3.bucket.list | weed shell 2>/dev/null | grep pg-backup' >/dev/null 2>&1
}
backed_up() { [ "$(dc exec -T "$1-pg-backup" pg-ops status 2>/dev/null | grep -cE '^ +full backup:')" -ge 2 ]; }
# archived <runtime|temporal>: 지금까지의 WAL이 두 저장소에 도착할 때까지 기다림
archived() { dc exec -T "$1-pg-backup" pg-ops check >"$tmp/check" 2>&1 || { cat "$tmp/check"; return 1; }; }
up() {
  dc up -d --wait --wait-timeout 300 --quiet-pull --pull "${PULL:-missing}" "$@" >"$tmp/up" 2>&1 ||
    { cat "$tmp/up"; dc logs --tail 40 "$@"; return 1; }
}

# lose_and_restore <runtime|temporal>: 서버의 디스크와 같은 서버의 저장소를 잃고 원격 저장소의 최신 시점으로 복구. 끊긴 원격도 다시 이음
lose_and_restore() {
  local pg=$1-pg started
  # 원격이 끊긴 동안 정상 종료하면 남은 WAL을 보내려고 2분을 기다림. 서버를 잃은 것이므로 바로 끊음
  dc kill "$pg" "$pg-backup" >/dev/null 2>&1 && dc rm -fv "$pg" "$pg-backup" >/dev/null 2>&1 &&
    docker volume rm "${id}_$pg-data" "${id}_$pg-wal" >/dev/null &&
    docker run --rm -v "${id}_postgres-backup-data:/repo" --entrypoint sh "$(image postgresql)" \
      -euc 'rm -rf "/repo/archive/$1" "/repo/backup/$1"' - "$1" && remote_on || return 1
  sed -i.bak 's/^PG_INIT=.*/PG_INIT=restore/' "$tmp/test.env"
  started=$SECONDS
  up "$pg" || return 1
  sed -i.bak 's/^PG_INIT=.*/PG_INIT=deny/' "$tmp/test.env"
  restored_at=$(dc logs --no-log-prefix "$pg" 2>&1 | sed -n 's/^postgres: 복구 완료.*마지막 heartbeat //p' | tail -n 1)
  [ -n "$restored_at" ] || fail "복구한 시각이 로그에 없음" || return 1
  echo "측정: $pg 복구 $((SECONDS - started))초, 마지막 heartbeat $restored_at"
}

# --- 이벤트와 실행

# put <이벤트>...: 관문처럼 넣음. 이미 받은 키면 넣지 않음(bot-runtime의 inbox/store.go)
put() {
  local key
  for key in "$@"; do
    sql "WITH fresh AS (
           INSERT INTO inbox_dedupe (source, dedupe_key, received_at) VALUES ('github', '$key', now())
           ON CONFLICT DO NOTHING RETURNING received_at)
         INSERT INTO inbox (source, dedupe_key, received_at, state, tenant, type, body_role, body_origin, body)
         SELECT 'github', '$key', received_at, 'stored', 'example-org', 'push', 'data', 'github_webhook',
                '{\"repository\": {\"full_name\": \"example-org/deploy\"}}' FROM fresh" || return 1
  done
}
cursor() { sql "SELECT last_id FROM inbox_cursor WHERE consumer = 'dispatcher'"; }
caught_up() { [ "$(sql "SELECT last_id = (SELECT max(id) FROM inbox) FROM inbox_cursor WHERE consumer = 'dispatcher'")" = t ]; }

# runs: Temporal에 있는 이벤트 실행마다 <이벤트> <run ID>. 끝난 실행도 나옴. 같은 이벤트가 두 번 시작됐으면 두 줄
runs() {
  tctl workflow list -n bot-runtime --limit 1000 -o json >"$tmp/list" &&
    yq -p=json -r '.[] | .execution | select(.workflowId == "deploy-verify:github:*") |
      (.workflowId | sub("^deploy-verify:github:", "")) + " " + .runId' "$tmp/list" | sort
}
# has_runs <이벤트>...: 실행이 정확히 이 이벤트마다 하나씩인지. 조회 저장소에는 조금 늦게 나옴
has_runs() { [ "$(runs | cut -d' ' -f1)" = "$(printf '%s\n' "$@" | sort)" ]; }
runs_are() { wait_until 60 "실행 $*" has_runs "$@" || { runs; return 1; }; }
# same_runs <앞서 적은 파일>: 그때의 실행이 모두 같은 run ID로 남아 있는지
same_runs() {
  local lost
  lost=$(comm -23 "$1" <(runs))
  [ -z "$lost" ] || fail "실행이 사라지거나 다시 시작됨: $lost"
}

dispatcher_starts() {
  docker rm -f "$id-dispatcher" >/dev/null 2>&1
  docker run -d --name "$id-dispatcher" --network "${id}_data" --network "${id}_app" --user "$(id -u):$(id -g)" \
    -v "$tmp/dispatcher:/d:ro" --env-file "$tmp/dispatcher.env" --entrypoint /d/dispatcher \
    "$(yq '.services.temporal-namespaces.image' compose/data.yaml)" run -bots /d/bots -settings /d/settings.json >/dev/null &&
    wait_until 60 "디스패처 시작" said '"msg":"run 시작"' || { docker logs --tail 20 "$id-dispatcher"; return 1; }
}
said() { docker logs "$id-dispatcher" 2>&1 | grep -F -- "$1" >/dev/null; }
# logged <started|already_started>: 지금 디스패처가 그렇게 남긴 이벤트. 한 번에 하나씩
logged() { docker logs "$id-dispatcher" 2>&1 | sed -n "s/.*\"msg\":\"$1\",\"task_id\":\"deploy-verify:github:\([^\"]*\)\".*/\1/p" | sort | paste -sd ' ' -; }
# logs_are <started> <already_started>
logs_are() {
  [ "$(logged started)" = "$1" ] && [ "$(logged already_started)" = "$2" ] ||
    fail "시작 「$(logged started)」, 거부 「$(logged already_started)」. 기대: 시작 「$1」, 거부 「$2」"
}

# --- 단계

# bot-runtime의 디스패처, 마이그레이션, 예시 정의를 고정한 버전으로 받음
dispatcher_builds() {
  local dir
  mkdir -p "$tmp/dispatcher" "$tmp/src" &&
    (
      cd "$tmp/src" && go mod init restore && go get "$runtime_module/cmd/dispatcher@$runtime_version" &&
        CGO_ENABLED=0 GOOS=linux GOARCH=$(docker version -f '{{.Server.Arch}}') \
          go build -trimpath -ldflags='-s -w' -o "$tmp/dispatcher/dispatcher" "$runtime_module/cmd/dispatcher"
    ) || return 1
  dir=$(cd "$tmp/src" && go list -m -f '{{.Dir}}' "$runtime_module") &&
    cp -R "$dir/examples/bots" "$dir/migrations" "$tmp/dispatcher/" && chmod -R u+w "$tmp/dispatcher" || return 1
  cat >"$tmp/dispatcher/settings.json" <<'JSON'
{"slack_apps": {"chat": "A0EXAMPLE", "notify": "A0EXAMPL2"}, "values": {"doc_answer_rooms": [], "code_research_rooms": [],
 "deploy_config_repositories": ["example-org/deploy"], "deploy_report_room": ["C0EXAMPLE"]}}
JSON
}

servers_start() {
  local file
  make_secrets "$tmp" && mkdir "$tmp/s3" || return 1
  # secrets-owner가 소유자를 바꾸므로 디스패처는 사본을 씀
  cp -R "$tmp/secrets/bot-dispatcher-tls" "$tmp/secrets/ca.crt" "$tmp/dispatcher/" || return 1
  printf '{"write": "test", "keys": {"test": "%s"}}\n' "$(openssl rand -base64 32)" >"$tmp/dispatcher/keyring.json"
  (umask 077 && cat >"$tmp/dispatcher.env") <<ENV
DATABASE_URL=postgres://bot_dispatcher:$(cat "$tmp/secrets/bot-dispatcher-db/password")@runtime-pg-rw:5432/runtime?sslmode=verify-full&sslrootcert=/d/ca.crt
TEMPORAL_ADDRESS=bot-platform-temporal-frontend:7233
TEMPORAL_NAMESPACE=bot-runtime
TEMPORAL_TLS_SERVER_CA_CERT_PATH=/d/bot-dispatcher-tls/ca.crt
TEMPORAL_TLS_CLIENT_CERT_PATH=/d/bot-dispatcher-tls/tls.crt
TEMPORAL_TLS_CLIENT_KEY_PATH=/d/bot-dispatcher-tls/tls.key
TEMPORAL_TLS_SERVER_NAME=temporal-frontend
TEMPORAL_CODEC_KEYRING_FILE=/d/keyring.json
ENV
  AK=$(cat "$tmp/secrets/postgres-backup-s3/access-key") SK=$(cat "$tmp/secrets/postgres-backup-s3/secret-key") \
    yq -n -o=json '{"identities": [{"name": "backup", "credentials": [{"accessKey": strenv(AK),
      "secretKey": strenv(SK)}], "actions": ["Admin", "Read", "Write", "List", "Tagging"]}]}' >"$tmp/s3/s3.json"
  chmod 644 "$tmp/s3/s3.json"
  docker run -d --name "$id-s3" -v "$tmp/s3:/conf:ro" "$(image seaweedfs)" \
    server -dir=/data -ip.bind=0.0.0.0 -master.volumeSizeLimitMB=100 -volume.max=50 -filer -s3 \
    -s3.port=8333 -s3.config=/conf/s3.json >/dev/null && wait_until 60 "버킷" bucket_made || return 1
  cat >"$tmp/test.env" <<ENV
BOT_SECRETS_DIR=$tmp/secrets
PG_INIT=allow
POSTGRES_BACKUP_ENDPOINT_URL=http://s3.test:8333
POSTGRES_BACKUP_BUCKET=pg-backup
ENV
  dc up --no-start --quiet-pull --pull "${PULL:-missing}" backup-relay >"$tmp/up" 2>&1 && remote_on ||
    { cat "$tmp/up"; return 1; }
  up temporal runtime-pg-backup temporal-pg-backup || return 1
  dc run --rm --no-deps -T temporal-namespaces >"$tmp/up" 2>&1 && dc run --rm --no-deps -T runtime-pg-roles >"$tmp/up" 2>&1 ||
    { cat "$tmp/up"; return 1; }
  for file in "$tmp"/dispatcher/migrations/*.sql; do
    { echo 'SET ROLE runtime;'; cat "$file"; } |
      dc exec -T -u postgres runtime-pg psql -Xq -v ON_ERROR_STOP=1 -d runtime -f - || return 1
  done
  # 관문이 시작할 때 하는 일
  sql "SELECT inbox_add_partition((now() AT TIME ZONE 'UTC')::date + n) FROM generate_series(0, 1) n" >/dev/null || return 1
  wait_until 180 "runtime-pg의 첫 백업" backed_up runtime && wait_until 180 "temporal-pg의 첫 백업" backed_up temporal
}

events_start_once() {
  dispatcher_starts && put a1 a2 a3 && runs_are a1 a2 a3 || return 1
  # 끝난 실행도 거부되는지 보려고 하나를 끝냄
  tctl workflow terminate -n bot-runtime -w deploy-verify:github:a1 --reason 리허설 >/dev/null || return 1
  runs >"$tmp/kept" && archived temporal
}

# 여기부터 원격 저장소에 WAL이 가지 않음. a4와 a5의 실행은 temporal-pg와 함께 사라지고 커서는 그 뒤에 있음
temporal_is_restored_behind_cursor() {
  remote_off && put a4 a5 && runs_are a1 a2 a3 a4 a5 && wait_until 30 "커서" caught_up || return 1
  docker rm -f "$id-dispatcher" >/dev/null
  dc rm -fsv temporal >/dev/null 2>&1
  lose_and_restore temporal && up temporal temporal-pg-backup || return 1
  runs_are a1 a2 a3 && same_runs "$tmp/kept"
}

# 디스패처는 커서 뒤만 읽으므로 잃은 실행은 스스로 돌아오지 않음. 런북의 되돌리기가 필요한 이유
restart_alone_starts_only_new_events() {
  dispatcher_starts && put a6 && runs_are a1 a2 a3 a6 && same_runs "$tmp/kept" && logs_are a6 ''
}

rewind_refuses_bad_since() {
  local since want
  while IFS='|' read -r since want; do
    if rewind "$since" >"$tmp/rewind" 2>&1; then fail "받아들임: $since"; return; fi
    grep -F "$want" "$tmp/rewind" >/dev/null || { cat "$tmp/rewind"; return 1; }
  done <<'CASES'
2026-12-31 09:00:00|since 형식
2026-01-01 09:00:00+09|29일보다 오래됨
CASES
}
rewind() { dc exec -T -u postgres runtime-pg env PGOPTIONS='-c search_path=pg_catalog' psql -X -d runtime -v since="$1" -f - <$runbook/rewind-cursor.sql; }

# 잃은 a4와 a5만 다시 시작하고, 남은 실행은 끝난 것까지 거부됨. 돌고 있는 디스패처를 그대로 두고 되돌림
rewound_cursor_starts_only_lost_runs() {
  local since
  runs >"$tmp/before"
  since=$(sql "SELECT '$restored_at'::timestamptz - interval '1 hour'") && rewind "$since" || return 1
  [ "$(sql "SELECT tgenabled FROM pg_trigger WHERE tgname = 'inbox_cursor_forward'")" = O ] || fail "트리거가 꺼져 있음" || return 1
  runs_are a1 a2 a3 a4 a5 a6 && wait_until 30 "커서" caught_up && same_runs "$tmp/before" || return 1
  logs_are 'a4 a5 a6' 'a1 a2 a3 a6'
}

# b1은 저장됐지만 커서를 옮기기 전 시점, b2는 저장되기 전 시점으로 runtime-pg가 돌아감. b2는 웹훅을 다시 보낸 것으로 봄
runtime_restored_behind_temporal_starts_nothing() {
  local before
  docker rm -f "$id-dispatcher" >/dev/null
  before=$(cursor) && put b1 && archived runtime && remote_off && dispatcher_starts && put b2 &&
    runs_are a1 a2 a3 a4 a5 a6 b1 b2 && wait_until 30 "커서" caught_up && runs >"$tmp/before" || return 1
  docker rm -f "$id-dispatcher" >/dev/null
  lose_and_restore runtime || return 1
  [ "$(cursor)" = "$before" ] || fail "커서가 옛 시점이 아님: $(cursor), 기대 $before" || return 1
  [ "$(sql "SELECT string_agg(dedupe_key, ' ' ORDER BY id) FROM inbox WHERE dedupe_key LIKE 'b%'")" = b1 ] ||
    fail "b1만 남아 있지 않음" || return 1
  put b2 && dispatcher_starts && wait_until 30 "커서" caught_up || return 1
  logs_are '' 'b1 b2' && runs_are a1 a2 a3 a4 a5 a6 b1 b2 && same_runs "$tmp/before"
}

for step in dispatcher_builds servers_start events_start_once temporal_is_restored_behind_cursor \
  restart_alone_starts_only_new_events rewind_refuses_bad_since rewound_cursor_starts_only_lost_runs \
  runtime_restored_behind_temporal_starts_nothing; do
  run "$step"
  grep '^측정:' "$tmp/out"
  if [ "$failed" -gt 0 ]; then
    docker logs --tail 20 "$id-dispatcher" 2>&1 | cut -c1-400
    break
  fi
done
finish
