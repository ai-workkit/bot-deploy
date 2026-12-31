# Temporal DB 복구 뒤 디스패처 맞추기

`temporal-pg`나 `runtime-pg`를 백업에서 복구한 뒤 빠진 실행을 다시 시작함. `k`와 `dc`는 [명령 준비](../postgres/README.md#명령-준비).

- Temporal의 상태는 모두 `temporal-pg`에 있음. DB를 복구하고 서버를 띄우면 그 시점의 실행이 이어서 돎
- 디스패처가 어디까지 읽었는지(inbox 커서)는 `runtime-pg`에 있음. 두 클러스터는 WAL을 따로 보관하므로 복구 시각이 어긋남
- 같은 이벤트는 워크플로 ID가 같아 두 번 시작되지 않음. Temporal이 끝난 실행을 보관하는 30일 동안만 그러함

| 어긋남 | 디스패처를 다시 시작하면 |
|---|---|
| 커서가 뒤(`runtime-pg`가 더 옛 시점) | 이미 시작한 이벤트는 거부되고 나머지만 시작됨. 할 일 없음 |
| 커서가 앞(`temporal-pg`가 더 옛 시점) | 그 사이 이벤트의 실행이 없는데 다시 읽지 않음. [커서를 되돌림](#2-커서-되돌리기) |

## 1. 복구하고 서버 띄우기

| 상황 | 절차 |
|---|---|
| A에서 데이터센터를 잃음 | [데이터센터 전환](../postgres-dr.md#데이터센터를-잃었을-때). 5의 1에서 Temporal이 뜸 |
| C에서 서버를 잃음 | [새 서버에 복구](../postgres-compose-restore.md#새-서버에-최신-시점으로-복구) |
| C에서 `temporal-pg`의 디스크만 잃음 | 아래 |

```sh
dc rm -fsv temporal temporal-pg temporal-pg-backup   # 빈 볼륨으로 바꾼 뒤
PG_INIT=restore dc up -d --wait temporal-pg
dc logs temporal-pg | grep '복구 완료'               # 마지막 heartbeat가 복구 시각
dc up -d --wait temporal temporal-pg-backup
```

- 복구하는 동안 옛 Temporal 서버를 띄워 두지 않음. 서버가 메모리에 든 옛 상태로 복구한 DB에 씀
- `temporal-pg`의 복구 시각을 적어 둠. A의 데이터센터 전환에서는 `postgres-dr-check.sh`가 출력한 `temporal-pg`의 마지막 heartbeat
- 그 시점의 실행을 읽으려면 그때 쓰던 페이로드 키가 디스패처와 워커의 키 파일에 있어야 함([키 교체](https://github.com/ai-workkit/bot-runtime/blob/main/docs/design/tasks/rt-codec.md#키-교체)). 없으면 옛 키를 되돌려 넣음
- 서버가 떴는지는 네임스페이스로 확인: `temporal operator namespace describe -n bot-runtime`([부르는 법](alerts.md))

## 2. 커서 되돌리기

`temporal-pg`의 복구 시각이 `runtime-pg`보다 앞이면 실행. 모르겠으면 실행함. Temporal에 남은 실행은 거부되므로 넓게 되돌려도 두 번 시작되지 않음

1. 다시 돌 실행을 확인. 복구 시각 뒤에 끝난 실행은 Temporal의 기록이 없어 처음부터 다시 돎

   ```sql
   -- 이미 답을 올린 실행. 다시 돌아도 publication의 키가 같아 답은 또 올라가지 않음
   SELECT key, sent_at FROM publication WHERE key LIKE 'output:%' AND sent_at > '<복구 시각>';
   ```

   - 모델 비용은 다시 듦. 게시기를 거치지 않는 쓰기가 있는 봇이면 `dispatcher block`으로 막아 두고 따로 봄
   - 받은 지 1시간(`dispatch.MaxWait`)에 봇의 `timeout`을 더한 시간이 지난 이벤트는 실행돼도 모델을 부르지 않고 시간 초과로 끝남. 요청한 사람이 다시 불러야 함
   - 그동안 풀린 차단이 있으면 막혀서 버렸던 이벤트도 시작됨

2. 복구 시각의 1시간 앞으로 되돌림. 복구 시각에 밀려 있던 이벤트까지 넣으려는 값이고, 그보다 오래 밀린 이벤트는 위의 시간 초과에 걸림. 디스패처는 멈추지 않아도 됨

   ```sh
   since='2026-12-31 08:00:00+09'
   k exec -i "$(k get cluster runtime-pg -o jsonpath='{.status.currentPrimary}')" -c postgres -- \
     env PGOPTIONS='-c search_path=pg_catalog' psql -X -d runtime -v since="$since" -f - <docs/runbooks/temporal/rewind-cursor.sql   # A
   ```

   ```sh
   dc exec -T -u postgres runtime-pg env PGOPTIONS='-c search_path=pg_catalog' psql -X -d runtime -v since="$since" -f - <docs/runbooks/temporal/rewind-cursor.sql   # C
   ```

   | 문구 | 할 일 |
   |---|---|
   | `since 형식` | 시간대를 붙임 |
   | `since가 29일보다 오래됨` | 되돌리지 않음. 끝난 실행의 기록이 지워져 두 번 시작될 수 있음 |
   | `lock timeout` | 커서를 붙잡은 세션이 있음. 다시 실행 |

3. 디스패처 로그에서 결과를 봄. `started`가 다시 시작한 이벤트, `already_started`가 남아 있던 이벤트. 되돌린 순간 `ErrCursorBeyondRead` 오류가 한 번 나올 수 있고 다음 주기에 이어 읽음

- 커서 역행은 bot-runtime이 트리거로 막는 일이고([계약](https://github.com/ai-workkit/bot-runtime/blob/main/docs/design/tasks/rt-dedupe.md#소비자-커서)) 이 절차에서만 씀. 스크립트가 한 트랜잭션 안에서 껐다 켬
- `ontology` 소비자의 커서는 바꾸지 않음. Temporal로 이벤트를 받지 않음

## 3. 다시 받을 이벤트

`runtime-pg`의 복구 시각 뒤에 저장된 이벤트는 inbox에도 없음. GitHub와 Jira의 웹훅은 [그쪽에서 다시 보냄](../postgres-dr.md#5-연결-대상-변경). 중복 키가 같아 Temporal에 실행이 남아 있으면 거부됨. Slack은 다시 보내지 않으므로 요청한 사람이 다시 불러야 함

## 리허설 기록

`tests/temporal-restore.sh`가 PR마다 같은 순서를 돌림. 결과와 판정은 [ADR-0005](../../decisions/0005-temporal-자체-운영.md#부록-복구-리허설과-복제-재검토)
