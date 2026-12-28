# 백업 플러그인을 떼고 승격

명령의 `k`, `primary`, `sql`은 [명령 준비](README.md#명령-준비). 형태 A만. `pg`에는 주 서버를 잃은 클러스터 이름을 넣음

백업 플러그인(`plugin-barman-cloud`)이 멈춘 채 주 서버를 잃으면 운영자는 자동 승격을 하지 않음. 플러그인을 되살리지 못할 때만 `Cluster`에서 플러그인을 떼어 승격시킴. 자동으로 우회하지 않고 사람이 정함. 2부터 4까지는 같은 셸에서 이어서 실행

## 뗀 동안 잃는 것

- WAL 보관이 끊김. CNPG는 [WAL을 보낼 곳이 없으면 성공을 돌려줌](https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/pkg/management/postgres/archiver/archiver.go). Postgres는 그 WAL을 지우지만 저장소에는 가지 않음. 다시 붙여도 그 구간의 WAL은 돌아오지 않음
- 시점 복구: 떼기 전에 저장소에 닿은 마지막 WAL까지와, 다시 붙인 뒤 [새 전체 백업](#4-새-전체-백업)이 끝난 시각부터만 됨. 그 사이의 시각으로는 복구하지 못함
- WAL 아카이브 경보는 이 상태를 알리지 않음. 아카이브가 성공으로 세어지기 때문
- 예약 백업 가운데 플러그인 방식은 실패하고, 보관 기간이 지난 백업의 삭제도 멈춤

## 판단 기준

아래가 모두 맞을 때 뗌. 하나라도 아니면 1에 머묾. 정한 사람과 시각을 [장애 기록](rehearsals.md#기록-양식)에 남김

- 쓰기가 멈춰 있음(`PostgresPrimaryMissing`)
- [플러그인 되살리기](#1-플러그인-되살리기)를 했는데 RTO(2분) 안에 준비되지 않거나, 되살릴 원인(이미지, 인증서, 노드)을 바로 고치지 못함
- 쓰기 중단이 뗀 구간의 시점 복구를 잃는 것보다 큰 손해임. 방금 잘못된 쓰기나 마이그레이션이 있었으면 떼기 전에 [시점 복구](../postgres-cnpg-restore.md)가 필요한지부터 정함

## 1. 플러그인 되살리기

```sh
k get deployment,pod -l app.kubernetes.io/name=plugin-barman-cloud -o wide
k rollout restart deployment -l app.kubernetes.io/name=plugin-barman-cloud
```

- 뜨지 않는 이유는 [운영자 장애의 되살리기](operator-down.md#되살리기), `NotReady` 노드에 걸렸으면 [운영자와 플러그인 되살리기](primary-missing.md#2-운영자와-플러그인-되살리기)
- 준비되면 운영자를 다시 띄움(`k delete pod -l app.kubernetes.io/name=cloudnative-pg`). 이 경우 아래 단계는 필요 없음

## 2. 플러그인을 떼고 승격

떼는 것은 셋. `plugins`, 그리고 [원격지 replica cluster](../postgres-dr.md)를 켠 환경의 `replica`와 `externalClusters`. `externalClusters`도 같은 플러그인을 써서 남겨 두면 운영자가 계속 멈춤. 대기 데이터센터의 `Cluster`에서는 하지 않음. `replica`를 빼면 승격이 되고 [데이터센터 전환](../postgres-dr.md)의 격리 확인을 건너뜀

떼기 전의 값을 파일로 남김. 다시 붙일 때 씀. 대기 데이터센터이거나 `plugins`가 이미 없으면 파일을 만들지 않고 아무것도 바꾸지 않음

```sh
field() { k get cluster "$pg" -o jsonpath="{.spec.$1}"; }
old=$(primary)
k get objectstore postgres-backup -o jsonpath='{.status.serverRecoveryWindow}{"\n"}'
date -u +%FT%TZ
if [ "$(field replica.self)" != "$(field replica.primary)" ]; then
  echo '대기 데이터센터의 Cluster라 떼지 않음'
else
  if [ ! -s "$pg-detached.json" ] && [ -n "$(field plugins)" ]; then
    replica=$(field replica)
    external=$(field externalClusters)
    printf '{"spec":{"plugins":%s,"replica":%s,"externalClusters":%s}}' \
      "$(field plugins)" "${replica:-null}" "${external:-null}" >"$pg-detached.json"
  fi
  test -s "$pg-detached.json" &&
    k patch cluster "$pg" --type=merge -p '{"spec":{"plugins":null,"replica":null,"externalClusters":null}}'
fi
```

```sh
until [ "$(primary)" != "$old" ]; do sleep 2; done
primary
sql 'SELECT pg_is_in_recovery()'
```

- `primary`가 1분 넘게 그대로면 운영자를 다시 띄움(`k delete pod -l app.kubernetes.io/name=cloudnative-pg`). 그래도 `Preventing failover`가 보이면 주 서버 말고 대기도 잃은 것이라 [정족수 부족](primary-missing.md#3-정족수-부족)을 이어서 함
- 뗀 동안 Argo CD에서 동기화하지 않음. 값 파일의 세 값이 다시 붙어 조정이 멈춤
- 다른 클러스터도 주 서버를 잃었으면 `pg`를 바꿔 반복. 주 서버가 살아 있는 클러스터는 떼지 않음

## 3. 플러그인을 다시 붙이기

[1](#1-플러그인-되살리기)의 방법으로 플러그인을 먼저 되살림. 붙이면 인스턴스를 하나씩 다시 띄우고 switchover를 한 번 해 쓰기가 잠깐 끊김

```sh
k rollout status deployment -l app.kubernetes.io/name=plugin-barman-cloud --timeout=180s &&
  test -s "$pg-detached.json" &&
  k patch cluster "$pg" --type=merge -p "$(cat "$pg-detached.json")"
```

모든 인스턴스에 플러그인의 사이드카가 다시 들어가고 클러스터가 정상이 될 때까지 기다림

```sh
instances=$(k get cluster "$pg" -o jsonpath='{.spec.instances}')
until [ "$(k get pod -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" \
  -o jsonpath='{range .items[*]}{.spec.initContainers[*].name}{"\n"}{end}' | grep -c plugin-barman-cloud)" = "$instances" ] &&
  [ "$(k get cluster "$pg" -o jsonpath='{.status.readyInstances} {.status.phase}')" = "$instances Cluster in healthy state" ]; do
  sleep 5
done
rm "$pg-detached.json"
```

## 4. 새 전체 백업

이 백업이 끝나야 그 뒤의 시점 복구가 다시 됨. 끝날 때까지 장애를 닫지 않음

```sh
backup=$pg-after-bypass-$(date -u +%Y%m%d%H%M%S)
printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Backup\nmetadata: {name: %s}\nspec:\n  cluster: {name: %s}\n  method: plugin\n  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}\n' \
  "$backup" "$pg" | k create -f -
k wait "backup/$backup" --for=jsonpath='{.status.phase}'=completed --timeout=1800s
```

```sh
sql 'SELECT pg_switch_wal()'
sql 'SELECT last_archived_wal, last_archived_time, last_failed_time FROM pg_stat_archiver'
k get objectstore postgres-backup -o jsonpath='{.status.serverRecoveryWindow}{"\n"}'
date -u +%FT%TZ
```

- `last_archived_time`이 4를 시작한 뒤이고 `last_failed_time`보다 늦은지 확인. 아카이브는 뒤에서 돌아 바로 조회하면 옛 시각이 보일 수 있으니 1분 안에 다시 조회
- `serverRecoveryWindow`의 `lastSuccessfulBackupTime`이 방금 백업의 시각인지 확인
- 장애 기록에 뗀 시각과 백업이 끝난 시각을 적음. 그 사이가 시점 복구를 못 하는 구간
