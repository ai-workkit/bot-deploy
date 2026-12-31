#!/usr/bin/env bash
# 내장 SeaweedFS의 계정마다 되는 요청과 거부되는 요청. SeaweedFS 하나만 띄우고 끝나면 지움. 비밀값은 매번 만드는 가짜 값
# 권한의 원본: 큰 본문은 bot-runtime의 docs/design/tasks/rt-claim.md 「설정」
set -uo pipefail
cd "$(dirname "$0")/.." || exit

for tool in docker yq curl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
tmp=$(mktemp -d)
name=s3-accounts-$$
trap 'docker rm -f -v "$name" >/dev/null 2>&1; rm -rf "$tmp"' EXIT

(umask 077; local/random-env.sh >"$tmp/.env") && local/secrets.sh files --env "$tmp/.env" --out "$tmp/secrets" >/dev/null || exit 2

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
  local image bucket start=$SECONDS
  image=$(yq '.services.seaweedfs.image' compose/obs.yaml 2>/dev/null)
  # 파일을 붙이지 않고 복사함. Docker가 이 폴더를 볼 수 없는 기기에서도 돎
  docker create --name "$name" --memory 512m -p 127.0.0.1::8333 "$image" server -ip=127.0.0.1 -ip.bind=0.0.0.0 \
    -master.volumeSizeLimitMB=100 -filer -s3 -s3.port=8333 -s3.config=/s3.json >"$tmp/create" 2>&1 &&
    install -m 0644 "$tmp/secrets/langfuse-s3/seaweedfs_s3_config" "$tmp/s3.json" &&
    docker cp "$tmp/s3.json" "$name:/s3.json" >>"$tmp/create" 2>&1 && docker start "$name" >>"$tmp/create" 2>&1
  # shellcheck disable=SC2181  # 위 명령 가운데 하나라도 실패하면
  [ $? -eq 0 ] || { cat "$tmp/create"; return 1; }
  url=http://$(docker port "$name" 8333 | head -1)
  until [ "$(code langfuse-s3 GET /)" = 200 ]; do
    [ $((SECONDS - start)) -lt 90 ] || { echo "90초 안에 답하지 않음"; docker logs --tail 20 "$name"; return 1; }
    sleep 1
  done
  for bucket in $(yq '.langfuse.s3.allInOne.s3.createBuckets[].name' charts/bot-platform/values.yaml); do
    weed_shell "s3.bucket.create --name $bucket" >"$tmp/shell" 2>&1
    head_bucket 200 langfuse-s3 "$bucket" || { cat "$tmp/shell"; return 1; }
  done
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
    expect 403 claim-s3-dispatcher DELETE /bot-runtime-claim && stays_out claim-s3-dispatcher
}
claim_worker_only_reads() {
  expect 200 claim-s3-worker GET /bot-runtime-claim/claim/one || return 1
  [ "$(cat "$tmp/body")" = body ] || { echo "내용이 다름"; return 1; }
  head_bucket 403 claim-s3-worker bot-runtime-claim &&
    expect 403 claim-s3-worker GET '/bot-runtime-claim?list-type=2' &&
    expect 403 claim-s3-worker PUT /bot-runtime-claim/claim/three -d body &&
    expect 403 claim-s3-worker DELETE /bot-runtime-claim/claim/one && stays_out claim-s3-worker
}
# stays_out <Secret>: 다른 용도의 버킷에 닿지 못함
stays_out() {
  local bucket
  for bucket in langfuse langfuse-events postgres-backup; do
    head_bucket 403 "$1" "$bucket" && expect 403 "$1" PUT "/$bucket/claim/x" -d body &&
      expect 403 "$1" GET "/$bucket?list-type=2" || return 1
  done
}
deleted_body_leaves_no_version() {
  expect 200 langfuse-s3 GET '/bot-runtime-claim?versions' || return 1
  ! grep -q 'claim/two' "$tmp/body" || { cat "$tmp/body"; return 1; }
}

ran=0 failed=0
for t in claim_bucket_is_in_every_target store_starts claim_dispatcher_writes_and_deletes claim_dispatcher_has_nothing_else claim_worker_only_reads \
  deleted_body_leaves_no_version; do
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
