# Postgres 서비스별 역할과 비상 접속

서비스는 자기 로그인 역할로만 접속하고 표와 열 단위로 받은 권한만 씀. 모든 클라이언트는 `sslmode=verify-full`. 이슈 #24. 보안 결정의 원본은 [Postgres 구성](postgres.md#보안).

## 역할

| 클러스터 | 역할 | 쓰는 곳 | 권한 |
|---|---|---|---|
| `runtime` | `bot_approval` | bot-approval 서비스 | `approval_proposals`, `approval_approvers`의 `SELECT`, `INSERT`. `approval_proposals`는 `rejected_by`, `rejected_role`, `rejected_reason`, `rejected_at`, `claimed_at`, `finished_at`, `run_err`, `delivery_failed_at`, `decisions_done`, `decision_refusal`만 `UPDATE` |
| `runtime` | `bot_gateway` | 관문(`cmd/gateway`) | 접속과 스키마 `USAGE`까지. 표와 함수의 권한은 bot-runtime의 마이그레이션이 줌(ai-workkit/bot-runtime#154). 아래 여섯도 같음 |
| `runtime` | `bot_dispatcher` | 디스패처(`cmd/dispatcher`) | |
| `runtime` | `bot_worker` | 워커(`cmd/worker`) | |
| `runtime` | `bot_publisher` | 게시기(`cmd/publisher`) | |
| `runtime` | `bot_budget_api` | 예산 API(`cmd/budget-api`, ai-workkit/bot-runtime#41). 역할만 있고 서비스는 배포하지 않음 | |
| `runtime` | `bot_external_worker` | 웹 페이지를 여는 전용 워커(화면 QA, ai-workkit/bot-runtime#40). 역할만 있고 서비스는 배포하지 않음 | 접속과 스키마 `USAGE`까지. bot-runtime이 줄 것은 `slot_renew`의 `EXECUTE` 하나이고 표 권한은 없음 |
| `runtime` | `bot_ontology_collector` | inbox를 읽는 온톨로지 수집기(`collector`, ontology 저장소). 역할만 있고 서비스는 배포하지 않음 | 접속과 스키마 `USAGE`까지. bot-runtime이 줄 것은 `inbox`와 `inbox_cursor`의 `SELECT`, `inbox_cursor`의 `UPDATE (last_id)`([원본](https://github.com/ai-workkit/ontology/blob/main/docs/design/collector.md#설정)) |
| `runtime` | `bot_runtime` | 옛 공용 역할. 새 서비스는 쓰지 않음([옮기기](#bot_runtime에서-옮기기)) | 접속과 스키마 `USAGE`까지 |
| `ontology` | `ontology_api` | 온톨로지 API | 표 권한은 ontology 저장소의 마이그레이션이 가짐. 아래 다섯도 같음 |
| `ontology` | `ontology_derive` | 파생 작업 | |
| `ontology` | `ontology_analyst` | 사람의 조회 | |
| `ontology` | `ontology_export` | 액션 기록의 일일 내보내기(`action-log worker export`). 역할만 있고 서비스는 배포하지 않음 | 받을 것은 연쇄 표 둘의 읽기([원본](https://github.com/ai-workkit/ontology/blob/main/docs/design/worm-export.md#권한)). 본문은 읽지 못함 |
| `ontology` | `ontology_backup` | 액션 본문의 백업(`action-log worker backup`). 위와 같음 | 받을 것은 액션 기록과 본문 표의 읽기, `action_body`의 실행 |
| `ontology` | `ontology_sync` | 수집기 | 자기 권한 없음. `SET LOCAL ROLE ontology_sync_<출처>`로 출처 하나를 골라 씀 |
| `ontology` | `ontology_sync_<출처>` 13개 | 로그인하지 않음 | 출처가 소유한 열의 쓰기 |
| `ontology` | `action_audit` | 로그인하지 않음 | 액션 기록 표의 쓰기를 pgAudit이 남기는 기준([감사 로그](postgres.md#감사-로그)). 구성원이 없음 |
| 둘 다 | `runtime`, `ontology` | 마이그레이션 | DB 소유자. 서비스는 이 역할로 접속하지 않음 |
| A의 넷 모두 | `heartbeat` | `<클러스터>-pg-heartbeat` 파드 | `postgres` DB 접속과 `ops.heartbeat`의 `at` 열 `UPDATE`만([백업](postgres.md#cloudnativepg-백업)). C는 백업 컨테이너가 유닉스 소켓으로 써서 이 역할이 없음 |
| Compose의 넷 모두 | `postgres_exporter` | 지표 수집 | `pg_monitor`(지표 읽기)와 `pg_use_reserved_connections`(앱이 연결을 다 써도 [예약 몫](postgres.md#연결이-가득-찬-동안의-수집)으로 접속). 둘 다 `SET ROLE`과 다시 주기는 못 함. 비밀번호가 없고 유닉스 소켓으로만 접속. 백업 컨테이너가 만듦([수집](postgres.md#수집)) |

- 로그인 역할은 모두 `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS`
- ontology 저장소의 설계에 있는 `ontology_migrator`는 만들지 않음. DB 소유자 `ontology`가 그 일을 함([마이그레이션 계약](tasks/dp-migrate.md#마이그레이션-역할은-db-소유자))
- `ontology_sync`에 로그인 하나만 둔 이유: 서비스마다 로그인 역할 하나라는 결정을 따름. 출처 13개에 로그인을 따로 주면 비밀번호가 12개 늘고 수집기는 접속 풀을 출처마다 가져야 함
- 트랜잭션 풀링이라 `SET ROLE`은 다음 트랜잭션에 남지 않는다고 볼 수 없음. 트랜잭션 안에서 `SET LOCAL ROLE`을 씀

## bot-runtime의 역할

| 프로세스 | 역할 | 비밀값 | 접속 수 상한 | 네트워크 구성요소 |
|---|---|---|---|---|
| 관문 | `bot_gateway` | `bot-gateway-db` | 4 | `gateway` |
| 디스패처 | `bot_dispatcher` | `bot-dispatcher-db` | 4 | `dispatcher` |
| 워커 | `bot_worker` | `bot-worker-db` | 4 | `worker` |
| 게시기 | `bot_publisher` | `bot-publisher-db` | 4 | `outbox` |
| 예산 API | `bot_budget_api` | `bot-budget-api-db` | 4 | 없음. 서비스를 더하는 PR이 정함 |
| 전용 워커(화면 QA) | `bot_external_worker` | `bot-external-worker-db` | 4 | 위와 같음 |
| 온톨로지 수집기(ontology 저장소) | `bot_ontology_collector` | `bot-ontology-collector-db` | 4 | 위와 같음 |

- 접속 수 상한은 Postgres의 `CONNECTION LIMIT`. 서버 연결을 세며 일곱의 합 28은 runtime 쓰기 풀의 상한 28과 `max_connections` 100 안. 역할을 더 만들려면 풀의 상한도 올려야 함. 4는 추정한 시작값
- 전용 워커에 `bot_worker`를 주지 않는 이유: 웹 페이지를 여는 프로세스라 표를 읽거나 쓸 권한이 없어야 함. 자리(`slot`)를 얻고 반납하는 일은 `bot_worker`가 함
- 온톨로지 수집기에 `bot_dispatcher`를 주지 않는 이유: 디스패처의 차단 목록, 수신 수, 큰 본문의 표까지 읽고 쓰게 됨. 수집기의 배포 매니페스트도 아직 없음
- 수집기의 이름이 `ontology_`로 시작하지 않는 이유: `ontology_` 역할은 `ontology-pg`에 있음. 풀은 두 클러스터의 역할을 이름 하나로 가려 이름이 겹치면 안 됨
- 서비스는 풀로만 접속함. 풀에서 역할 하나가 쓰는 서버 연결은 파드를 모두 합쳐 4개까지라 넘는 요청은 오류 없이 기다림([풀 크기](postgres.md#풀-크기))
- DB로 가는 네트워크 정책은 표의 네 구성요소에서 `runtime-pooler-rw`로 가는 길만 엶. 어느 역할로 접속하는지는 비밀번호가 가름
- 관문, 디스패처, 워커, 게시기, 예산 API의 차트는 bot-runtime 저장소의 `charts/bot-runtime`에 있고 이 저장소의 배포 대상에는 아직 더하지 않음. 전용 워커와 온톨로지 수집기는 차트가 없음. 서비스를 더하는 PR이 위의 역할, 비밀값, 파드 라벨을 씀. 디스패처의 라벨은 `app.kubernetes.io/name: dispatcher`와 `app.kubernetes.io/instance: <릴리스>`, 관문과 워커, 게시기는 [egress의 라벨](egress.md#봇-서비스를-더하는-pr이-할-일)

그 밖의 bot-runtime 명령

| 명령 | 역할 |
|---|---|
| 워크플로 워커(`WORKER_MODE=workflow`) | `bot_worker` |
| `dispatcher preview`, `reconcile-expect -check` | `bot_dispatcher`. 읽기만 함 |
| `dispatcher block`, `unblock`, `cancel`, `blocks` | 사람이 실행하며 `bot_block`을 고침. 위 역할에 이 권한을 주지 않음. `bot_operator` 역할을 만들기 전에는 [비상 접속](#비상-접속) |
| `botdef`, `boteval`, `codec-server` | DB에 접속하지 않음 |

`bot_operator`는 아직 없는 역할이라 마이그레이션의 `GRANT`에 적으면 실패함. 역할을 먼저 만듦

## bot_runtime에서 옮기기

새 역할을 더하기만 하므로 옛 역할의 접속과 비밀번호는 바뀌지 않음.

1. 비밀값 파일을 쓰는 대상(C)은 새 이름 넷(`BOT_GATEWAY_DB_PASSWORD`, `BOT_DISPATCHER_DB_PASSWORD`, `BOT_WORKER_DB_PASSWORD`, `BOT_PUBLISHER_DB_PASSWORD`)을 더해 [비밀값](secrets.md)을 다시 만듦. B는 [B에서 실행하는 예](#역할을-만드는-곳)를 새 변수까지 넣어 실행
2. 역할이 든 차트나 Compose를 먼저 배포함. 권한 SQL이 새 역할을 가리키므로 `migrate` 이미지를 먼저 올리면 마이그레이션이 실패함
3. 권한 SQL이 든 `migrate` 이미지로 올림
4. bot-runtime의 마이그레이션이 새 역할에 표 권한을 줌
5. 프로세스를 하나씩 자기 역할과 비밀값으로 바꿔 배포함. 바꾸지 않은 프로세스는 `bot_runtime`으로 계속 접속함

- A는 `DatabaseRole`을 더하고 풀 설정을 다시 읽을 뿐이라 Postgres를 다시 띄우지 않음
- C는 `pg_hba.conf`와 사용자 목록을 컨테이너가 시작할 때 만들어 `runtime-pg`와 `pgbouncer`가 다시 생성됨. 그동안 접속이 끊김. 설치된 환경에는 아직 bot-runtime 서비스가 없어 끊기는 것은 bot-approval과 ontology의 접속

`bot_runtime`은 아래를 모두 확인한 뒤의 PR에서 지움

- 네 프로세스가 새 역할로 배포됨
- `SELECT count(*) FROM pg_stat_activity WHERE usename = 'bot_runtime'`이 하루 동안 0
- 되돌릴 배포 버전이 `bot_runtime`을 쓰지 않음

지우는 PR은 `values.yaml`, `sql/roles/`, Compose, `secrets.schema.yaml`, 테스트에서 이름을 뺌. 배포한 뒤 DB의 역할은 `REASSIGN OWNED`, `DROP OWNED`, `DROP ROLE`로 지우고 Secret `bot-runtime-db`를 지움

## 이미 설치한 환경에 역할 더하기

`bot_budget_api`처럼 뒤에 더한 역할도 순서는 같음. `ontology_export`와 `ontology_backup`은 `ontology-pg`와 ontology의 마이그레이션으로 읽음. 다른 역할의 접속, 비밀번호, 권한은 바뀌지 않음

1. C는 새 비밀값 이름(`BOT_BUDGET_API_DB_PASSWORD`, `BOT_EXTERNAL_WORKER_DB_PASSWORD`, `BOT_ONTOLOGY_COLLECTOR_DB_PASSWORD`)을 `.env`에 더해 [비밀값](secrets.md)을 다시 만듦. 없으면 `local/secrets.sh`가 이름을 알리고 멈춤. A는 CNPG가 Secret `bot-budget-api-db`, `bot-external-worker-db`, `bot-ontology-collector-db`를 만듦. B는 운영 팀이 [같은 SQL](#역할을-만드는-곳)을 새 변수까지 넣어 다시 실행
2. 역할이 든 차트나 Compose를 배포. C는 `runtime-pg`와 `pgbouncer`가 다시 생성돼 그동안 접속이 끊김
3. 접속과 스키마 권한이 든 `migrate` 이미지로 올림. 역할보다 먼저 올리면 마이그레이션이 실패함
4. 표 권한을 주는 bot-runtime 마이그레이션이 든 이미지를 배포

## 역할을 만드는 곳

| 대상 | 만드는 것 | 비밀번호 |
|---|---|---|
| A 쿠버네티스 | `templates/postgres/roles.yaml`의 `DatabaseRole` | CNPG가 만들어 Secret `<역할>-db`에 둠(밑줄은 붙임표로) |
| A의 `heartbeat` | `postInitSQL`이 로그인 없이 만들고 권한을 줌. `templates/pg-backup/heartbeat.yaml`의 `DatabaseRole`이 로그인과 비밀번호를 더함 | CNPG가 만들어 Secret `<클러스터>-pg-heartbeat-db`에 둠 |
| C Compose | 일회성 서비스 `runtime-pg-roles`, `ontology-pg-roles`가 `sql/roles/create/<클러스터>.sql`을 실행 | `.env`의 `<역할>_DB_PASSWORD` |
| B 공용 PG | 운영 팀이 같은 SQL을 실행 | 환경 변수 `PASSWORD_<역할>` |

- C는 배포할 때마다 실행하므로 비밀번호를 바꾸고 배포하면 반영됨. PgBouncer는 시작할 때 사용자 목록을 만들므로 `up -d --force-recreate pgbouncer`가 더 필요
- C의 대기 서버에서는 건너뜀. 역할은 주 서버에서 복제됨
- `password.mode: generate`를 고른 이유: `managed.roles`는 `username`이 든 Secret을 먼저 만들어야 해서 비밀값 스크립트가 늘어남. 교체는 Secret을 지우면 CNPG가 새로 만드는 방식일 것으로 보이나 [미확인]
- 목록에서 뺀 역할은 저절로 지워지지 않음. `REASSIGN OWNED`, `DROP OWNED`, `DROP ROLE`을 손으로 실행

B에서 실행하는 예

```sh
PASSWORD_runtime=... PASSWORD_bot_approval=... PASSWORD_bot_runtime=... \
  PASSWORD_bot_gateway=... PASSWORD_bot_dispatcher=... PASSWORD_bot_worker=... PASSWORD_bot_publisher=... \
  PASSWORD_bot_budget_api=... PASSWORD_bot_external_worker=... PASSWORD_bot_ontology_collector=... \
  psql -X -d postgres -f sql/roles/create/runtime.sql
```

## 권한을 주는 곳

`bot-migrate up`이 마이그레이션 파일을 적용한 뒤 `sql/roles/<DB>.sql`과 `sql/roles/services/<서비스>.sql`을 한 트랜잭션에서 실행함. 둘 다 도구에 들어 있음.

- 세 대상 모두 「표 생성 → 권한 → 서비스 시작」 순서가 됨. 적용할 파일이 없는 배포에서도 실행해 손으로 바꾼 권한을 되돌림
- DB 소유자로 실행하므로 superuser가 필요 없음
- 먼저 `REVOKE ALL`을 하고 다시 줌. 앞 배포나 마이그레이션 파일이 넓게 준 권한이 남지 않음
- `PUBLIC`의 DB 접속, 임시 표, `public` 스키마 권한을 거둠. 역할을 새로 만들어도 권한을 주기 전에는 접속하지 못함
- 액션 기록 표(`obj_proposal`, `obj_approval`, `obj_execution`, `obj_outcome`, `proposal_event`), 연쇄 표(`action_ref`, `action_log`, `action_log_head`), 이력 표(`obj_proposal_history`, `obj_approval_history`, `obj_execution_history`, `obj_outcome_history`)는 `PUBLIC`과 `ontology_*` 역할에서 `UPDATE`, `DELETE`, `TRUNCATE`를 거두고 `action_audit`에 쓰기 권한을 줌. ontology 저장소가 실수로 줘도 배포할 때 사라짐. 그때 있는 월 파티션에도 적용
- 이력 표를 넣은 이유: 상태가 바뀌기 전의 액션 기록이 남는 곳이라 고치거나 지우면 누가 무엇을 승인했는지 뒤에서 바꿀 수 있음. 이력을 쓰는 트리거와 `erase_action()`, 보관 기간 정리는 소유자 권한으로 돌아 회수해도 동작함. 넣지 않으면 서비스 역할에 수정 권한이 생겨도 거두거나 남기는 곳이 없음
- 배포 뒤에 `add_month_partitions()`가 만든 파티션은 다음 배포 때 적용. 새 파티션에는 따로 준 권한이 없어 서비스 역할이 파티션 이름으로 고치지 못함
- `obj_proposal.status`, 연쇄 표, 이력 표를 쓰는 트리거는 `SECURITY DEFINER`이고 `erase_action()`은 DB 소유자만 실행하므로 회수한 뒤에도 동작함
- 마이그레이션을 마친 DB(`bot_migrate.history`에 기록이 있음)에 위 표가 하나라도 없으면 빠진 이름을 적고 `bot-migrate up`이 종료 코드 1. 권한 SQL 전체가 롤백돼 앞 배포의 권한이 남음. 적용한 마이그레이션 파일은 되돌리지 않음
- 마이그레이션 전의 첫 설치에서 이 SQL만 실행한 DB에는 기록이 없어 있는 표만 처리함
- 그쪽에서 액션 기록 표의 이름을 바꾸면 배포가 실패함. `sql/roles/ontology.sql`과 `tests/fixtures/roles/ontology/`를 같이 고침. 표를 더하는 것은 이 검사가 알지 못하므로 더할 때도 두 곳을 고침
- 권한 SQL에 적은 역할이 DB에 없으면 마이그레이션이 실패함. 역할을 더할 때는 역할이 든 차트를 먼저 배포하고, 권한 SQL이 든 `migrate` 이미지로 올리는 PR을 그다음에 배포

역할을 더하는 PR이 고치는 곳

| 파일 | 내용 |
|---|---|
| `charts/bot-platform/values.yaml` | `postgres.roles.<클러스터>` |
| `sql/roles/create/<클러스터>.sql`, `sql/roles/<클러스터>.sql` | 역할, 접속 권한 |
| `sql/roles/services/<서비스>.sql` | 표와 열 권한. 표가 이 저장소의 소관일 때 |
| `compose/postgres.yaml`, `compose/pgbouncer.yaml` | `PG_SERVICE_ROLES`, `<클러스터>-pg-roles`와 `pgbouncer`의 비밀값 |
| `secrets.schema.yaml`, [비밀값](secrets.md) | `<역할>-db` |

하나라도 빠지면 `tests/roles.sh`의 `roles_match_everywhere`가 실패함.

### bot-approval 이미지와 함께 올리기

권한 SQL은 bot-approval의 `0006_approval_decisions.sql`과 `0008_approval_reject_reason.sql`이 더한 열을 가리킴. `migrate` 이미지와 bot-approval 이미지를 같은 배포에서 올림. 하나만 올리면 아래처럼 됨

| 배포한 것 | 결과 |
|---|---|
| 새 `migrate`, 0008까지 있는 bot-approval | 0008까지 적용 → 권한 → 서비스 시작 |
| 새 `migrate`, 0008이 없는 bot-approval | `역할 권한: ERROR: column "rejected_reason" of relation "approval_proposals" does not exist (SQLSTATE 42703)`, 종료 코드 1. 권한 SQL 전체가 롤백돼 앞 배포의 권한이 남고 새 서비스는 시작하지 않음. 0006도 없으면 열 이름이 `rejected_role` |
| 0008 권한이 없는 `migrate`, 0008이 있는 bot-approval | 거절 이유가 꺼져 있으면 그대로 동작. 켜져 있으면 `approval_proposals의 rejected_reason을 고칠 권한이 필요함`으로 시작하지 않음 |
| 0006 권한도 없는 `migrate`, 0006이 있는 bot-approval | 마이그레이션은 성공하고 서비스도 시작하지만 거절과 전달 실패, 결정 기록의 `UPDATE`가 `permission denied`로 실패함. 승인과 서명은 됨. 새 `migrate`로 다시 배포하면 됨 |
| 새 `migrate`로 배포한 뒤 bot-approval만 0008이나 0006 전으로 되돌림 | 열이 DB에 남아 있어 권한 SQL이 성공함 |

- 마이그레이션을 적용한 뒤 권한 SQL이 도는 순서는 `bot-migrate up`이 지킴. 서비스가 그 뒤에 시작하는 순서는 A의 Helm hook과 Argo CD의 `PreSync`, C의 `service_completed_successfully`가 지킴([마이그레이션 계약](tasks/dp-migrate.md))
- 차트와 Compose에는 아직 bot-approval 서비스가 없음. 더하는 PR이 0008이 든 이미지와 이 권한 SQL이 든 `migrate` 이미지를 함께 고정함

### 거절 이유 켜기

승인 카드에서 이유를 골라 거절하는 기능. 기본은 꺼짐. bot-approval 차트의 `rejectReasons`와 Compose의 `APPROVAL_REJECT_REASONS`를 같은 PR에서 `true`로 바꿈. 이 저장소에는 아직 두 설정이 없고, bot-approval을 더하는 PR은 꺼 둠

| 순서 | 배포하는 것 | 먼저 하지 않으면 |
|---|---|---|
| 1 | `rejected`의 `refusal`을 받는 온톨로지 | 거절은 남지만 이유가 온톨로지에 없음 |
| 2 | 0008이 든 bot-approval과 이 권한 SQL이 든 `migrate` | 켠 bot-approval이 시작하지 않음 |
| 3 | 카드 템플릿 2를 받는 bot-guard | 승인한 제안의 실행을 `invalid_field`로 거부 |
| 4 | 카드 템플릿 2를 받는 bot-runtime | 카드가 올라가지 않음 |
| 5 | 설정을 `true`로 | |

- bot-approval이 시작할 때 확인하는 것은 2번뿐임. 1, 3, 4번은 켜기 전에 사람이 배포된 버전을 확인
- 되돌릴 때는 설정부터 끔. 이미 올린 카드는 템플릿 2로 남으므로 그 카드가 끝나거나 만료된 뒤에 bot-guard와 bot-runtime을 되돌림

## TLS

| 접속 | 서버가 요구 | 클라이언트가 확인 |
|---|---|---|
| 마이그레이션 → Postgres | `hostssl` | `bot-migrate`는 `PGSSLMODE`가 `verify-full`이 아니면 접속하기 전에 종료 코드 2 |
| 서비스 → PgBouncer | `client_tls_sslmode = require` | 인증서 `pgbouncer-tls`, 이름은 A가 풀 이름, C가 `pgbouncer` |
| PgBouncer → Postgres | `hostssl` | `server_tls_sslmode = verify-full` |
| heartbeat → Postgres | `hostssl` | `PGSSLMODE=verify-full`. 파드에 `<클러스터>-pg-server-tls`의 `ca.crt`만 붙임 |
| 비상 접속 → Postgres | `hostssl` | 접속하는 사람이 `verify-full`을 씀 |

- `tests/compose.sh`가 `PGSSLMODE`나 접속 문자열의 `sslmode`가 `verify-full`이 아닌 Compose 서비스를 거부함
- `tests/schema.sh`가 렌더링한 차트에 같은 검사를 함. `PGHOST`가 있는 컨테이너에 `PGSSLMODE`나 `PGSSLROOTCERT`가 없어도 실패. `DATABASE_HOST`로 받는 Langfuse의 접속은 이 검사가 보지 못함([보안](postgres.md#cloudnativepg의-인증서와-접속-규칙))
- A의 마이그레이션 Job은 `migrate.databases.<DB>.caSecretName`의 `ca.crt`만 붙임. 서버 인증서의 Secret `<클러스터>-pg-server-tls`를 가리킴
- A의 네 클러스터와 C의 네 서버 모두 `hostssl`만 받음([접속 규칙](postgres.md#cloudnativepg의-인증서와-접속-규칙))

## 비상 접속

사람이 DB를 직접 고쳐야 할 때만 씀. 요청자와 승인자가 다른 사람이어야 하고 최대 240분.

```sh
sql/roles/emergency.sh issue --database runtime --minutes 30 --by <요청자> --approved-by <승인자> \
  --out ./emergency-password -- kubectl -n bot-platform exec -i runtime-pg-1 -c postgres -- psql
```

- `--` 뒤는 superuser로 주 서버에 접속하는 `psql` 명령. Compose는 `docker exec -i -u postgres <runtime-pg 컨테이너> psql`
- 역할 `emergency_<임의 8자리>`를 만들고 비밀번호를 권한 0600 파일에 씀. 화면과 서버 로그에는 비밀번호가 남지 않음
- 역할은 DB 소유자의 권한을 가짐. superuser가 아니라 기록 설정을 끄거나 자기 역할의 `VALID UNTIL`을 바꾸지 못함. 소유자이므로 액션 기록 표도 고칠 수 있음
- 소유자 권한은 `WITH SET FALSE`로 줌. `SET ROLE`로 소유자가 되면 소유자의 비밀번호를 바꿔 두고 회수한 뒤에도 접속할 수 있음. 직접 바꾸는 `ALTER ROLE runtime PASSWORD`도 거부됨
- 명령은 기한까지 기다렸다가 로그인을 막고, 남은 세션을 끊고, 만든 객체를 DB 소유자에게 넘긴 뒤 역할을 지움. Ctrl-C로 일찍 끝내도 같음
- 기록: 서버 로그에 발급(요청자, 승인자, 기간), 그 역할의 모든 SQL 문장(`log_statement = all`), 회수가 남음. 로그 보관은 [Postgres 구성](postgres.md#보안)의 감사 항목
- 두 사람 확인은 이름이 다른지만 봄. 승인 자체는 이슈나 메신저에 남기고, superuser 접속 권한을 가진 사람이 확인한 뒤 실행함

소유자 권한으로 만든 코드까지는 막지 못함. Postgres는 인덱스를 만들거나 `ANALYZE`할 때 표현식의 함수를 표 소유자로 실행하므로, 그런 함수로 소유자의 비밀번호를 바꿀 수 있음(Postgres 18.7에서 확인). 회수한 뒤 할 일

- 서버 로그에서 그 역할의 `CREATE`, `ALTER` 문장을 확인하고 승인한 일에 없는 함수, 트리거, 인덱스를 지움
- 그런 문장이 있었으면 객체를 지운 다음 소유자의 비밀번호를 새 값으로 바꿈. 순서를 바꾸면 자동 `ANALYZE`가 비밀번호를 다시 바꿀 수 있음

명령을 실행한 단말이 강제 종료(`SIGKILL`, 전원)되면 회수가 실행되지 않음. `VALID UNTIL` 뒤에는 새 접속이 거부되지만 붙어 있던 세션은 남음. 아래로 회수

```sh
sql/roles/emergency.sh revoke --database runtime emergency_<임의 8자리> -- <psql 명령>
```

## superuser로 앱 DB에 붙을 때

앱 역할은 DB 소유자라 `public`에 함수를 만들고 DB의 `search_path`를 바꿀 수 있음. 인자 형식이 정확히 맞는 `public.format`은 `pg_catalog.format`보다 먼저 불리므로, superuser가 `search_path`를 정하지 않고 `format`을 부르면 앱 역할이 superuser가 됨(Postgres 18.7에서 확인).

- superuser로 여는 `psql`에는 `PGOPTIONS='-c search_path=pg_catalog'`를 줌. 접속 옵션은 DB와 역할의 설정보다 우선함
- 부르는 쪽이 `psql` 명령을 넘기는 스크립트는 첫 문장에서 `SET search_path = pg_catalog`를 실행함. 그 앞에 함수를 부르는 문장을 두지 않음
- 앱의 표, 시퀀스, 뷰에는 스키마를 적음. 이 설정에서는 `public`을 찾지 않음. `\dt`도 `\dt public.*`로 적음

| 앱 DB에 superuser로 붙는 곳 | 방법 |
|---|---|
| `docs/runbooks/postgres-upgrade.sh`, `docs/runbooks/compose-upgrade.sh` | 접속 옵션 |
| `sql/roles/emergency.sh` | 첫 문장 |
| 논리 복제([업그레이드](../runbooks/postgres-upgrade.md#메이저-논리-복제)), 표 크기([디스크 가득 참](../runbooks/postgres/disk-full.md), [첫 달 비교](../measurements/postgres-capacity.md#첫-달-비교))의 명령 | 접속 옵션 |
| 런북의 `pg_dump`, `vacuumdb` | 도구가 접속하자마자 `search_path`를 비우므로 옵션을 더하지 않음 |

`tests/roles.sh`의 `superuser_commands_pin_search_path`가 `docs/`, `charts/`, `compose/`, `tools/`, `sql/`에서 고정하지 않은 명령을 찾음. 찾는 형태는 `tests/fixtures/roles/superuser-psql.txt`에 있음. 찾지 못하는 것

- 변수에 넣은 접속 문자열로 정한 superuser. `psql "$conn"`
- YAML의 배열로 적은 명령, 표준 입력의 `\connect`, `psql`이 아닌 도구
- 한 줄에 `psql`이 여럿일 때 하나만 고정한 것

적용하지 않는 곳

- `postgres` DB에만 붙는 명령. 앱 역할이 소유하지 않고, Postgres 15부터 소유자가 아니면 `public`에 객체를 만들지 못함
- 앱이 붙기 전에 DB를 만드는 `compose/postgres/entrypoint.sh`
- `tests/`, `ci/`, `loadtest/`, `tools/pg-capacity/sample/`이 시험용으로 만들고 지우는 DB
- 파드에서 도는 작업. heartbeat는 전용 역할, 복구 확인은 앱 역할로 접속함

## 확인

`tests/roles.sh`. 렌더링 검사 뒤에 Compose의 `runtime-pg`, `ontology-pg`, `pgbouncer`를 띄우고 역할마다 접속함.

| 안전장치 | 테스트 |
|---|---|
| 네 프로세스의 역할, 비밀값, 풀로 가는 길 | `runtime_processes_have_their_own_roles`, `tests/egress-components.sh`의 kind 접속 |
| 한 역할의 비밀번호로 다른 역할에 접속하지 못함 | `runtime_roles_reject_each_others_password`, `tests/egress-components.sh` |
| 접속 수 상한 | `runtime_role_connections_fit`, `runtime_roles_are_capped` |
| 서비스 역할 사이 쓰기 거부 | `other_service_cannot_write`, `bot_approval_cannot_delete_or_ddl`, `sync_writes_only_its_columns` |
| 다른 DB 접속 거부, 두 DB의 `PUBLIC` 권한 회수 | `other_database_is_closed` |
| 액션 기록, 이력, 이력 파티션의 수정 거부 | `action_journal_is_append_only` |
| 권한 SQL이 가리키는 열이 없으면 마이그레이션이 실패하고 앞 권한이 남음 | `missing_decision_column_fails_migrate`, `missing_reject_reason_column_fails_migrate` |
| 목록의 표가 없으면 마이그레이션 실패, 첫 설치와 다시 실행은 통과 | `missing_action_table_fails_migrate`, `grants_run_before_first_migration`, `migrations_apply_grants` |
| 권한을 거둔 뒤에도 트리거와 `erase_action()`이 동작 | `action_journal_functions_still_work` |
| 액션 기록 쓰기의 감사 기록 | `action_journal_writes_are_audited` |
| `verify-full`이 아닌 접속 거부 | `migrate_rejects_unverified_server`, `plaintext_is_refused`, `client_refuses_unverified_server`, `pgbouncer_requires_tls_and_service_role`, `tests/compose.sh`의 `rejects_unverified_postgres_tls`, `tests/schema.sh`의 `postgres_clients_verify_server`와 `unverified_postgres_client_is_rejected` |
| heartbeat 역할의 권한 | `tests/cnpg-pitr.sh`의 `heartbeat_writes_every_cluster`, `heartbeat_role_only_updates_the_time` |
| 비상 접속의 기한, 기록, 두 사람 | `emergency_expires_and_is_recorded`, `emergency_is_revoked_on_interrupt`, `emergency_rejects_bad_requests` |
| 비밀번호가 로그에 남지 않음 | `passwords_stay_out_of_logs` |
| superuser가 앱 역할의 함수를 부르지 않음 | `emergency_never_calls_app_functions`, `superuser_commands_pin_search_path`, `superuser_psql_forms_are_found`, `tests/cnpg-upgrade.sh`의 `record_never_calls_app_functions`와 `upgrade_never_calls_app_functions`, `tests/compose-upgrade.sh`의 `superuser_never_calls_planted_functions` |

A에서 역할이 만들어지고 생성된 비밀번호로 접속되는지는 `tests/egress-components.sh`가 kind에서 확인함.

## 확인 못 한 것

- B의 공용 PG에서 운영 팀이 이 SQL을 실행할 수 있는지. [요구 조건](postgres-shared-request.md)의 회신이 없음
- CNPG가 만든 비밀번호의 교체
- 이 문서의 비상 접속 명령을 CNPG 파드에 실행하는 것. 시험은 Compose의 Postgres에서 함
