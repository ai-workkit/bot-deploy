#!/usr/bin/env bash
# 내장 SeaweedFS의 계정마다 되는 요청과 거부되는 요청. SeaweedFS 하나만 띄우고 끝나면 지움. 비밀값은 매번 만드는 가짜 값
# 권한의 원본: 큰 본문은 bot-runtime의 docs/design/tasks/rt-claim.md 「설정」, 액션 기록은 ontology의 docs/design/worm-export.md 「권한」
# 설정은 계정이 모두 든 로컬 쿠버네티스의 것. 클러스터에는 닿지 않고 kubectl apply를 가로챔
set -uo pipefail
cd "$(dirname "$0")/.." || exit

for tool in docker yq curl kubectl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
tmp=$(mktemp -d)
name=s3-accounts-$$
trap 'docker rm -f -v "$name" >/dev/null 2>&1; rm -rf "$tmp"' EXIT

(umask 077; local/random-env.sh >"$tmp/.env") && local/secrets.sh files --env "$tmp/.env" --out "$tmp/secrets" >/dev/null || exit 2
mkdir "$tmp/bin"
cat >"$tmp/bin/kubectl" <<STUB
#!/usr/bin/env bash
case " \$* " in
  *' apply '*) while [ \$# -gt 1 ]; do [ "\$1" = -f ] && cp "\$2" "$tmp/apply.yaml"; shift; done ;;
  *) exec "$(command -v kubectl)" "\$@" ;;
esac
STUB
chmod +x "$tmp/bin/kubectl"
PATH=$tmp/bin:$PATH local/secrets.sh k8s --context fake --env "$tmp/.env" >/dev/null &&
  yq -r 'select(.metadata.name == "langfuse-s3") | .data.seaweedfs_s3_config' "$tmp/apply.yaml" | base64 -d >"$tmp/s3.json" || exit 2

weed_shell() { docker exec "$name" sh -c 'echo "$1" | weed shell -master=127.0.0.1:9333 -filer=127.0.0.1:8888' sh "$1"; }

# code <Secret> <메서드> <경로> [curl 인자...]: 그 계정으로 보낸 요청의 상태 코드. 답은 $tmp/body
code() {
  local account=$1 method=$2 path=$3 access=access-key secret=secret-key
  shift 3
  [ "$account" != langfuse-s3 ] || { access=accessKey; secret=secretKey; }
  : >"$tmp/body"
  printf 'user = "%s:%s"\n' "$(cat "$tmp/secrets/$account/$access")" "$(cat "$tmp/secrets/$account/$secret")" |
    curl -K - -s -m 20 -o "$tmp/body" -w '%{http_code}' --aws-sigv4 aws:amz:us-east-1:s3 -X "$method" "$@" "$url$path"
}
# expect <상태 코드> <Secret> <메서드> <경로> [curl 인자...]
expect() {
  local want=$1 got
  shift
  got=$(code "$@")
  [ "$got" = "$want" ] || { echo "$1 $2 $3: 기대값 $want, 실제 값 $got"; cat "$tmp/body"; return 1; }
}
head_bucket() { expect "$1" "$2" HEAD "/$3" -I; }

# 값 파일이 버킷 목록을 통째로 덮으므로 대상마다 봄
claim_bucket_is_in_every_target() {
  local file loop
  for file in charts/bot-platform/values.yaml values-local.yaml values-company.yaml; do
    [ "$(yq '.langfuse.s3.allInOne.s3.createBuckets[] | select(.name == "bot-runtime-claim") | keys | join(",")' "$file")" = name ] ||
      { echo "$file: bot-runtime-claim이 없거나 기한, 버전 관리가 있음"; return 1; }
  done
  { loop=$(yq '.services.langfuse-buckets.entrypoint[2]' compose/obs.yaml 2>/dev/null) && grep -q '^ *for bucket in .* bot-runtime-claim' <<<"$loop"; } ||
    { echo "Compose에 bot-runtime-claim이 없음"; return 1; }
}

store_starts() {
  local image bucket lock start=$SECONDS
  image=$(yq '.services.seaweedfs.image' compose/obs.yaml 2>/dev/null)
  # 파일을 붙이지 않고 복사함. Docker가 이 폴더를 볼 수 없는 기기에서도 돎
  docker create --name "$name" --memory 512m -p 127.0.0.1::8333 "$image" server -ip=127.0.0.1 -ip.bind=0.0.0.0 \
    -master.volumeSizeLimitMB=100 -filer -s3 -s3.port=8333 -s3.config=/s3.json >"$tmp/create" 2>&1 &&
    chmod 0644 "$tmp/s3.json" &&
    docker cp "$tmp/s3.json" "$name:/s3.json" >>"$tmp/create" 2>&1 && docker start "$name" >>"$tmp/create" 2>&1
  # shellcheck disable=SC2181  # 위 명령 가운데 하나라도 실패하면
  [ $? -eq 0 ] || { cat "$tmp/create"; return 1; }
  url=http://$(docker port "$name" 8333 | head -1)
  until [ "$(code langfuse-s3 GET /)" = 200 ]; do
    [ $((SECONDS - start)) -lt 90 ] || { echo "90초 안에 답하지 않음"; docker logs --tail 20 "$name"; return 1; }
    sleep 1
  done
  # 명령은 차트의 bucket-hook과 같음
  while read -r bucket lock; do
    weed_shell "s3.bucket.create --name $bucket$([ "$lock" != true ] || echo ' --withLock')" >"$tmp/shell" 2>&1
    [ "$lock" != true ] || weed_shell "s3.bucket.lock -name $bucket -enable" >>"$tmp/shell" 2>&1
    head_bucket 200 langfuse-s3 "$bucket" || { cat "$tmp/shell"; return 1; }
  done < <(yq '.langfuse.s3.allInOne.s3.createBuckets[] | .name + " " + (.objectLock // false | tostring)' charts/bot-platform/values.yaml)
}

# HeadBucket은 디스패처가 시작할 때 부름. 거부되면 프로세스가 시작하지 않음
claim_dispatcher_writes_and_deletes() {
  head_bucket 200 claim-s3-dispatcher bot-runtime-claim &&
    expect 200 claim-s3-dispatcher GET '/bot-runtime-claim?list-type=2' &&
    expect 200 claim-s3-dispatcher PUT /bot-runtime-claim/claim/one -d body &&
    expect 200 claim-s3-dispatcher PUT /bot-runtime-claim/claim/two -d body &&
    expect 204 claim-s3-dispatcher DELETE /bot-runtime-claim/claim/two
}
claim_dispatcher_has_nothing_else() {
  expect 403 claim-s3-dispatcher GET /bot-runtime-claim/claim/one &&
    expect 403 claim-s3-dispatcher PUT /bot-runtime-claim/other -d body &&
    expect 403 claim-s3-dispatcher PUT '/bot-runtime-claim?versioning' \
      -d '<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>' &&
    expect 403 claim-s3-dispatcher DELETE /bot-runtime-claim && stays_out claim-s3-dispatcher bot-runtime-claim
}
claim_worker_only_reads() {
  expect 200 claim-s3-worker GET /bot-runtime-claim/claim/one || return 1
  [ "$(cat "$tmp/body")" = body ] || { echo "내용이 다름"; return 1; }
  head_bucket 403 claim-s3-worker bot-runtime-claim &&
    expect 403 claim-s3-worker GET '/bot-runtime-claim?list-type=2' &&
    expect 403 claim-s3-worker PUT /bot-runtime-claim/claim/three -d body &&
    expect 403 claim-s3-worker DELETE /bot-runtime-claim/claim/one && stays_out claim-s3-worker bot-runtime-claim
}
# stays_out <Secret> <자기 버킷>: 다른 버킷에 닿지 못함
stays_out() {
  local bucket
  for bucket in langfuse langfuse-events postgres-backup bot-runtime-claim action-log-worm action-log-body; do
    [ "$bucket" != "$2" ] || continue
    head_bucket 403 "$1" "$bucket" && expect 403 "$1" PUT "/$bucket/claim/x" -d body &&
      expect 403 "$1" GET "/$bucket?list-type=2" || return 1
  done
}
deleted_body_leaves_no_version() {
  expect 200 langfuse-s3 GET '/bot-runtime-claim?versions' || return 1
  ! grep -q 'claim/two' "$tmp/body" || { cat "$tmp/body"; return 1; }
}

action_log_buckets_differ() {
  expect 200 langfuse-s3 GET '/action-log-worm?object-lock' || return 1
  grep -q '<ObjectLockEnabled>Enabled<' "$tmp/body" || { cat "$tmp/body"; return 1; }
  expect 200 langfuse-s3 GET '/action-log-body?versioning' || return 1
  # 켰다가 멈춘 상태도 안 됨. 지운 본문이 옛 버전으로 남음
  ! grep -q '<Status>' "$tmp/body" || { cat "$tmp/body"; return 1; }
}
dump=/action-log-worm/action-log/2027-01-01.jsonl
days_ahead() { python3 -c 'import datetime, sys
print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1"; }
retention() { echo "<Retention><Mode>COMPLIANCE</Mode><RetainUntilDate>$(days_ahead "$1")</RetainUntilDate></Retention>"; }
put_dump() {
  expect "$1" "$2" PUT "$dump" -d dump -H 'If-None-Match: *' -H 'x-amz-object-lock-mode: COMPLIANCE' \
    -H "x-amz-object-lock-retain-until-date: $(days_ahead 2)"
}
# 목록은 코드가 부르는 대로 접두어를 붙임. 버전 번호는 version에 둠
reads_dump() {
  expect 200 "$1" GET '/action-log-worm?prefix=action-log%2F&versions=' || return 1
  version=$(sed -n 's|.*<VersionId>\([^<]*\)</VersionId>.*|\1|p' "$tmp/body" | head -1)
  [ -n "$version" ] || { echo "버전이 없음"; cat "$tmp/body"; return 1; }
  expect 200 "$1" GET "$dump?retention=&versionId=$version" && grep -q '<Mode>COMPLIANCE<' "$tmp/body" &&
    expect 200 "$1" GET "$dump?versionId=$version" && [ "$(cat "$tmp/body")" = dump ]
}
# 지우기, 보관 기간 줄이기, 접두어 밖에 쓰기
cannot_undo_dump() {
  expect 403 "$1" DELETE "$dump?versionId=$version" && expect 403 "$1" DELETE "$dump" &&
    expect 403 "$1" PUT "$dump?retention=&versionId=$version" -d "$(retention 1)" &&
    expect 403 "$1" PUT /action-log-worm/other -d x && expect 403 "$1" DELETE /action-log-worm && stays_out "$1" action-log-worm
}
export_writes_locked_dump_once() {
  put_dump 200 action-log-s3-export && put_dump 412 action-log-s3-export && reads_dump action-log-s3-export &&
    expect 200 action-log-s3-export PUT "$dump?retention=&versionId=$version" -d "$(retention 3)" &&
    cannot_undo_dump action-log-s3-export
}
verify_only_reads() {
  reads_dump action-log-s3-verify && cannot_undo_dump action-log-s3-verify &&
    put_dump 403 action-log-s3-verify && expect 403 action-log-s3-verify PUT /action-log-worm/action-log/new -d x &&
    expect 403 action-log-s3-verify PUT "$dump?retention=&versionId=$version" -d "$(retention 4)"
}
backup_writes_and_deletes_but_never_reads() {
  expect 200 action-log-s3-backup GET '/action-log-body?versioning' &&
    expect 200 action-log-s3-backup PUT /action-log-body/action-body/a.json -d x &&
    expect 200 action-log-s3-backup GET '/action-log-body?list-type=2&prefix=action-body%2F' &&
    grep -q 'action-body/a.json' "$tmp/body" || return 1
  expect 403 action-log-s3-backup GET /action-log-body/action-body/a.json &&
    expect 204 action-log-s3-backup DELETE /action-log-body/action-body/a.json &&
    expect 403 action-log-s3-backup PUT /action-log-body/other -d x &&
    expect 403 action-log-s3-backup PUT '/action-log-body?versioning' \
      -d '<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>' && stays_out action-log-s3-backup action-log-body
}

ran=0 failed=0
for t in claim_bucket_is_in_every_target store_starts claim_dispatcher_writes_and_deletes claim_dispatcher_has_nothing_else claim_worker_only_reads \
  deleted_body_leaves_no_version action_log_buckets_differ export_writes_locked_dump_once verify_only_reads \
  backup_writes_and_deletes_but_never_reads; do
  ran=$((ran + 1))
  if "$t"; then
    echo "ok $t"
  else
    echo "FAIL $t"
    failed=$((failed + 1))
    [ "$t" != store_starts ] || break
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
