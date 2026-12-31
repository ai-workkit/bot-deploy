# 격리된 대기 되돌리기

A만 해당. 명령의 `k`, `primary`, `sql`은 [명령 준비](README.md#명령-준비).

- 증상: `PostgresReplicaDiverged`(티켓, 격리 5분 뒤), `ReplicaDiverged` 이벤트, 대기 하나가 `1/2`, `kubectl get cluster`의 `READY`가 하나 모자람
- CNPG가 「주 서버와 타임라인이 갈라졌다」고 본 대기를 세워 둔 것. 스스로 돌아오지 않고, 볼륨을 새로 만들어야 풀림
- 영향: 다른 대기가 살아 있으면 쓰기는 됨. 그동안 주 서버나 남은 대기를 잃으면 쓰기가 멈추고 자동 승격이 되지 않을 수 있음([이유](../../design/postgres.md#cloudnativepg-클러스터-값)). 노드 점검과 업그레이드를 미룸
- 주석 `cnpg.io/fencedInstances`를 지워도 운영자가 다시 세움

## 1. 확인

```sh
k get cluster "$pg" -o jsonpath='{.status.divergedInstances}{"\n"}'
k get pod -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" -L cnpg.io/instanceRole
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
```

- 첫 명령이 비어 있으면 이 절차가 아님. 사람이 세운 것이면 [동기 대기 없음](sync-standby-missing.md#1-확인)
- `streaming`인 대기가 하나도 없으면 [동기 대기 없음](sync-standby-missing.md)이 먼저

## 2. 정말 갈라졌는지

대기의 볼륨을 지우면 거기에만 있는 쓰기도 사라짐. `standby`에는 1에서 본 이름을 넣음

```sh
standby=runtime-pg-3
k logs "$standby" -c postgres | grep -E 'forked off current database system timeline|is not in this server.s history'
```

| 결과 | 할 일 |
|---|---|
| 줄이 없음 | 운영자가 잘못 판정한 경우([알려진 결함](../../design/postgres.md#장애-조치-뒤-격리되는-대기)). 3으로 |
| 줄이 있음 | 정말 갈라짐. 새 주 서버에 없는 쓰기가 그 볼륨에 있음. 옛 주 서버가 응답한 커밋일 수도 있어 두 볼륨(`<대기>`, `<대기>-wal`)의 스냅샷을 뜬 뒤 3으로. 스냅샷 없이 지우는 것은 사람이 정함 |
| 격리 뒤 파드가 다시 떠서 앞의 로그가 없음 | 갈라진 것으로 보고 스냅샷부터 |

## 3. 대기를 새로 만들기

DB 크기만큼 시간이 걸림. 격리된 대기가 없거나, 주 서버이거나, 다른 대기가 `streaming`이 아니면 지우지 않음

```sh
standby=$(k get cluster "$pg" -o go-template='{{range $name, $_ := .status.divergedInstances}}{{$name}}{{"\n"}}{{end}}' | head -n 1)
streaming=$(k exec -c postgres "$(primary)" -- psql -XAtc "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'")
if [ -z "$standby" ] || [ "$standby" = "$(primary)" ] || [ "${streaming:-0}" -lt 1 ]; then
  echo "지우지 않음: 격리된 대기 '$standby', streaming인 대기 ${streaming:-모름}개"
else
  k delete "pvc/$standby" "pvc/$standby-wal" "pod/$standby" --wait=false
fi
```

- 격리된 대기가 둘이면 하나가 돌아온 뒤 다시 실행
- 운영자가 같은 이름으로 볼륨과 파드를 새로 만들고 격리를 풂

## 4. 돌아왔는지

```sh
until [ -z "$(k get cluster "$pg" -o jsonpath='{.status.divergedInstances}')" ] &&
  [ "$(k get cluster "$pg" -o jsonpath='{.status.readyInstances}')" = "$(k get cluster "$pg" -o jsonpath='{.spec.instances}')" ]; do
  sleep 5
done
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
```

- 대기 둘이 모두 `streaming`, `quorum`이면 끝. 경보도 풀림

## 테스트

`tests/cnpg-failover.sh`가 PR마다 대기 하나를 격리시키고 3과 4의 명령을 그대로 실행함
