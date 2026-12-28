#!/usr/bin/env bash
# 마이그레이션이 모두 성공한 뒤에만 서비스를 올림. up만 쓰면 옛 서비스를 먼저 지워 실패했을 때 남는 서비스가 없음
# 사용법: compose/deploy.sh <env 파일>...
set -euo pipefail

if [ $# -eq 0 ]; then
  echo "사용법: compose/deploy.sh <env 파일>..." >&2
  exit 2
fi
env_args=()
for file in "$@"; do
  env_args+=(--env-file "$file")
done
root=$(dirname "$0")

files=(-f "$root/compose.yaml")
pair=
compose() { docker compose "${env_args[@]}" "${files[@]}" "$@"; }

# 서버 2대 구성. pair.yaml 없이 배포하면 Postgres가 상대 서버를 모르는 설정으로 다시 떠 복제가 끊김
environment=$(compose config --environment)
case $'\n'$environment in
  *$'\n'PG_PEER_ADDRESS=[!$'\n']*) files+=(-f "$root/postgres/pair.yaml"); pair=1 ;;
esac

services=$(compose config --services)
for service in $services; do
  case $service in
    migrate-install) ;;
    migrate-*) compose run --rm -T "$service" ;;
  esac
done
if [ -z "$pair" ]; then
  compose up -d --wait
  exit
fi

# 승격한 서버는 대기가 돌아올 때까지 백업 컨테이너가 `동기 대기 없음` 경보로 unhealthy. 경보는 두고 --wait에서만 뺌
apps=()
backups=
for service in $services; do
  case $service in
    *-pg-backup) backups="$backups $service" ;;
    *) apps+=("$service") ;;
  esac
done
compose up -d
compose up -d --wait "${apps[@]}"

# 그 경보 하나만 넘기고, 떠 있지 않거나 다른 경보가 있으면 실패
for service in $backups; do
  for _ in $(seq 60); do
    health=$(compose exec -T "$service" pg-ops health) && continue 2
    # 갓 뜬 컨테이너는 첫 감시 전까지 이 문구
    [ "$health" = '감시가 멈춤' ] || break
    sleep 2
  done
  if [ "$health" != '동기 대기 없음' ]; then
    echo "${service}가 정상이 아님: ${health}" >&2
    exit 1
  fi
done
