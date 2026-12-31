# 비밀값의 이름과 주입

- 작업: `dp.secrets` (#8). 근거: ADR-0006, `docs/design/tasks/dp-umbrella.md`, `docs/design/tasks/dp-values.md`
- Secret 이름·키의 원본은 저장소 루트 `secrets.schema.yaml`. 두 환경에서 파드·컨테이너가 읽는 이름과 키가 같음

## 환경별 출처

| 대상 | 출처 | 만드는 방법 |
|---|---|---|
| 사내 쿠버네티스 | 사내 시크릿 저장소 | `local/secrets.sh external`로 뽑은 `ExternalSecret`을 적용 |
| 사내 Compose 서버 | 서버의 0600 파일 | `local/secrets.sh files`, 직접 둔 파일은 `local/secrets.sh check` |
| 개인 맥 Compose | `.env` | `local/secrets.sh files` |
| 개인 맥 kind | `.env` | `local/secrets.sh k8s --context <이름>` |

- 연동 리소스는 차트 밖에 둠(`dp-values.md`). 차트에는 비밀값 출처를 고르는 값 키가 없음

## `.env` 형식

- 저장소 루트의 `.env`(`--env`로 바꿈). 권한이 0600이 아니면 거부
- 한 줄에 `이름=값`. 값은 `=` 뒤의 글자 그대로이고 셸로 실행하지 않음. 따옴표로 시작하는 값, 앞뒤 공백, CR, 같은 이름 두 번은 거부
- `#`로 시작하는 줄과 빈 줄은 무시
- 서비스 역할 비밀번호(`*_DB_PASSWORD` 중 `BOT_*`, `ONTOLOGY_{ANALYST,API,DERIVE,SYNC,EXPORT,BACKUP}_*`)와 `OPENSEARCH_*_PASSWORD`는 `"`, `\`가 있으면 거부. PgBouncer의 `userlist.txt`, OpenSearch 헬스체크의 curl 설정, 계정을 만드는 JSON이 큰따옴표 안에 값을 그대로 넣음. 다른 값은 그대로 받음
- 개인 맥에서 `.env`가 없으면 `local/up.sh`와 `local/kind-up.sh`가 `local/random-env.sh`의 무작위 값으로 만듦. 이전 데이터 볼륨이나 클러스터가 남아 있으면 만들지 않고 멈춤
- 아래 이름이 하나라도 없거나 비면 이름을 모두 알리고 아무것도 만들지 않음

| 이름 | Secret / 키 | 비고 |
|---|---|---|
| `RUNTIME_DB_PASSWORD` | `runtime-pg-app` / `password` | 쿠버네티스에서는 CNPG가 만듦. 비밀값 파일에만 씀 |
| `ONTOLOGY_DB_PASSWORD` | `ontology-pg-app` / `password` | 위와 같음 |
| `TEMPORAL_DB_PASSWORD` | `temporal-pg-app` / `password` | 위와 같음 |
| `LANGFUSE_DB_PASSWORD` | `langfuse-pg-app` / `password` | 위와 같음 |
| `BOT_APPROVAL_DB_PASSWORD` | `bot-approval-db` / `password` | 서비스의 로그인 역할([역할](roles.md)). 쿠버네티스에서는 CNPG가 만듦 |
| `BOT_RUNTIME_DB_PASSWORD` | `bot-runtime-db` / `password` | 위와 같음 |
| `BOT_GATEWAY_DB_PASSWORD` | `bot-gateway-db` / `password` | 위와 같음 |
| `BOT_DISPATCHER_DB_PASSWORD` | `bot-dispatcher-db` / `password` | 위와 같음 |
| `BOT_WORKER_DB_PASSWORD` | `bot-worker-db` / `password` | 위와 같음 |
| `BOT_PUBLISHER_DB_PASSWORD` | `bot-publisher-db` / `password` | 위와 같음 |
| `BOT_BUDGET_API_DB_PASSWORD` | `bot-budget-api-db` / `password` | 위와 같음 |
| `BOT_EXTERNAL_WORKER_DB_PASSWORD` | `bot-external-worker-db` / `password` | 위와 같음 |
| `BOT_ONTOLOGY_COLLECTOR_DB_PASSWORD` | `bot-ontology-collector-db` / `password` | 위와 같음 |
| `ONTOLOGY_ANALYST_DB_PASSWORD` | `ontology-analyst-db` / `password` | 위와 같음 |
| `ONTOLOGY_API_DB_PASSWORD` | `ontology-api-db` / `password` | 위와 같음 |
| `ONTOLOGY_DERIVE_DB_PASSWORD` | `ontology-derive-db` / `password` | 위와 같음 |
| `ONTOLOGY_SYNC_DB_PASSWORD` | `ontology-sync-db` / `password` | 위와 같음 |
| `ONTOLOGY_EXPORT_DB_PASSWORD` | `ontology-export-db` / `password` | 위와 같음 |
| `ONTOLOGY_BACKUP_DB_PASSWORD` | `ontology-backup-db` / `password` | 위와 같음 |
| `POSTGRES_REPLICATION_PASSWORD` | `postgres-replication` / `password` | Compose 서버 2대의 대기 복제. 쿠버네티스에서는 쓰지 않음. 두 서버가 같은 값 |
| `POSTGRES_BACKUP_PASSPHRASE` | `postgres-backup-cipher` / `passphrase` | pgBackRest 저장소 암호. 위와 같음. 잃으면 백업을 읽을 수 없으므로 서버 밖에도 둠 |
| `POSTGRES_BACKUP_S3_ACCESS_KEY`, `POSTGRES_BACKUP_S3_SECRET_KEY` | `postgres-backup-s3` / `access-key`, `secret-key` | 원격 백업 저장소. 로컬 쿠버네티스에서는 내장 SeaweedFS의 백업 계정이 됨. 로컬 Compose는 원격 저장소를 쓰지 않지만 빈 값은 거부되므로 아무 값이나 적음 |
| `LANGFUSE_SALT` | `langfuse-app` / `salt` | |
| `LANGFUSE_ENCRYPTION_KEY` | `langfuse-app` / `encryption-key` | 16진수 64자리(`openssl rand -hex 32`) |
| `LANGFUSE_NEXTAUTH_SECRET` | `langfuse-app` / `nextauth-secret` | |
| `LANGFUSE_PROJECT_PUBLIC_KEY` | `langfuse-app` / `project-public-key` | `pk-lf-`로 시작하는 임의 값. Collector와 일일 작업이 씀 |
| `LANGFUSE_PROJECT_SECRET_KEY` | `langfuse-app` / `project-secret-key` | `sk-lf-`로 시작하는 임의 값 |
| `OBS_ALERT_WEBHOOK_URL` | `langfuse-app` / `alert-webhook-url` | [일일 작업](obs.md#일일-작업)의 실패와 [Postgres 경보](postgres.md#알림)를 받을 Slack 웹훅의 `https://` 주소. 보내지 않으려면 `none` |
| `LANGFUSE_REDIS_PASSWORD` | `langfuse-redis-auth` / `default` | |
| `LANGFUSE_CLICKHOUSE_PASSWORD` | `langfuse-clickhouse` / `password` | |
| `LANGFUSE_S3_ACCESS_KEY` | `langfuse-s3` / `accessKey` | Langfuse와 일일 작업이 씀 |
| `LANGFUSE_S3_SECRET_KEY` | `langfuse-s3` / `secretKey` | |
| `CLAIM_S3_DISPATCHER_ACCESS_KEY`, `CLAIM_S3_DISPATCHER_SECRET_KEY` | `claim-s3-dispatcher` / `access-key`, `secret-key` | 디스패처가 [큰 이벤트 본문](#객체-저장소의-계정)을 쓰고 지우는 계정. 새로 정하는 임의 값 |
| `CLAIM_S3_WORKER_ACCESS_KEY`, `CLAIM_S3_WORKER_SECRET_KEY` | `claim-s3-worker` / `access-key`, `secret-key` | 활동 워커가 큰 이벤트 본문을 읽는 계정. 위와 같음 |
| `ACTION_LOG_S3_EXPORT_ACCESS_KEY`, `ACTION_LOG_S3_EXPORT_SECRET_KEY` | `action-log-s3-export` / `access-key`, `secret-key` | [액션 기록의 덤프](#액션-기록의-저장소)를 쓰는 계정. 로컬 쿠버네티스에서는 내장 SeaweedFS의 계정이 됨. Compose는 아직 쓰지 않지만 빈 값은 거부되므로 아무 값이나 적음 |
| `ACTION_LOG_S3_VERIFY_ACCESS_KEY`, `ACTION_LOG_S3_VERIFY_SECRET_KEY` | `action-log-s3-verify` / `access-key`, `secret-key` | 덤프를 검사하는 계정. 위와 같음 |
| `ACTION_LOG_S3_BACKUP_ACCESS_KEY`, `ACTION_LOG_S3_BACKUP_SECRET_KEY` | `action-log-s3-backup` / `access-key`, `secret-key` | 액션 본문을 백업하는 계정. 위와 같음 |
| `OPENSEARCH_ADMIN_PASSWORD` | `opensearch-admin` / `password` | 대문자, 소문자, 숫자, 기호를 섞음. 서버가 띄울 때 검사하지 않음 |
| `OPENSEARCH_ONTOLOGY_INDEXER_PASSWORD` | `opensearch-ontology-indexer` / `password` | 온톨로지 색인기의 [계정](opensearch.md#계정). OpenSearch의 비밀번호 강도 검사를 통과해야 함 |
| `OPENSEARCH_ONTOLOGY_API_PASSWORD` | `opensearch-ontology-api` / `password` | 온톨로지 API의 계정. 위와 같음 |
| `LANGFUSE_OIDC_CLIENT_ID`, `LANGFUSE_OIDC_CLIENT_SECRET` | `langfuse-oidc` / `client-id`, `client-secret` | IdP에 등록한 Langfuse 클라이언트 |
| `TEMPORAL_WEB_OIDC_CLIENT_ID`, `TEMPORAL_WEB_OIDC_CLIENT_SECRET` | `temporal-web-oidc` / `client-id`, `client-secret` | #32가 읽을 예정 |
| `TEMPORAL_CODEC_KEYRING` | `temporal-codec-keyring` / `keyring.json` | Temporal 페이로드를 암호화하는 키 파일. [만들기와 교체](#페이로드-키). 잃으면 진행 중인 실행을 이어 가지 못하므로 서버 밖에도 둠 |

- `langfuse-s3`의 `seaweedfs_s3_config`는 두 `LANGFUSE_S3` 키로 조립함. Langfuse 계정의 구조는 Langfuse 차트가 만드는 것과 같고, 큰 본문의 계정 둘을 함께 넣음. `k8s` 명령은 `postgres-backup` 버킷만 쓰는 계정과 액션 기록의 계정 셋을 더함. 사내와 Compose의 SeaweedFS에는 원격 백업 저장소와 액션 기록 저장소의 키를 넣지 않음
- 값의 형식과 강도(길이, 16진수 여부)는 스크립트가 검사하지 않음. 틀리면 해당 구성요소가 시작할 때 실패함
- `<클러스터>-pg-heartbeat-db` 넷은 쿠버네티스에서 CNPG가 만들고 Compose에는 없음([역할](roles.md)). `secrets.schema.yaml`의 `generated`에 이름만 두고 `.env`에 넣지 않음
- `temporal-internode-tls`, `temporal-frontend-tls`, `temporal-worker-tls`, `temporal-web-tls`, `bot-dispatcher-tls`, `bot-worker-tls`, `<클러스터>-pg-server-tls` 넷, `pgbouncer-tls`는 cert-manager가 발급([TLS 인증서](tls.md)). `.env`에 넣지 않음

## 비밀값 파일

- 위치는 `out/secrets/<Secret>/<키>`(`--out`으로 바꿈). 파일 0600, 폴더 0700, 끝에 줄바꿈 없음. `out/`은 git 밖
- `check`는 직접 둔 파일도 위 비밀번호의 `"`, `\`를 거부. 내용을 읽지 못하면 실패하므로, 컨테이너 사용자로 소유자가 바뀐 리눅스 서버에서는 root로 실행
- `check`는 `--out` 폴더와 그 아래 Secret 폴더의 0700도 검사(상위 폴더의 setgid를 물려받은 2700은 허용). 직접 둔 폴더가 넓으면 `chmod 700`
- `--out`이 저장소 안이면 만들 파일이 모두 git이 무시하는 경로여야 함. 아니거나 이미 추적 중이면 `files`와 `check` 모두 거부. 심볼릭 링크는 풀어서 판단
- `files`는 모든 대상 경로와 폴더를 확인한 뒤에 파일을 옮김. 파일 자리에 폴더가 있거나 폴더 자리에 파일이 있으면 어떤 파일도 바꾸지 않음. 옮기는 도중의 입출력 오류까지 되돌리지는 않음
- Compose(#14)는 이 파일을 `secrets:`의 `file:`로 읽기 전용 주입
- 파일 출처의 Compose secret은 `uid`, `gid`, `mode`를 바꾸지 못함([Compose 명세](https://docs.docker.com/reference/compose-file/services/#secrets)). 리눅스 서버에서 컨테이너 사용자가 파일 소유자와 다르면 0600 파일을 읽지 못할 수 있음. `up`마다 도는 `secrets-owner` 서비스가 소유자를 구성요소별 사용자로 바꿈([표](tasks/dp-compose.md#비밀값-파일의-소유자를-컨테이너-사용자로))
- 값을 바꾸면 파일을 다시 만들고 `docker compose ... up -d --force-recreate <서비스>`. 리눅스 서버에서는 소유자가 바뀐 뒤라 `local/secrets.sh`를 root로 실행
- 저장소 안의 `--out`(기본값 포함)은 git으로 확인하므로, git이 답하지 못하면 `files`와 `check` 모두 거부하고 「git이 실패해」로 알림. 「git이 무시하지 않는 경로」는 무시 규칙에 없거나 이미 추적 중인 경우
- git은 저장소 소유자와 실행 사용자가 다르면 `dubious ownership`으로 멈춤. 저장소 소유자가 `sudo`로 실행하면 통과함(git이 `SUDO_UID`를 봄). root로 직접 로그인했거나 다른 사용자가 `sudo`로 실행하면 저장소를 한 번 등록해야 함
  ```sh
  sudo git config --system --add safe.directory <저장소 절대 경로>
  ```
  - 경로는 git 오류에 찍힌 것을 그대로 씀. `--system`은 `HOME`과 무관하게 읽히지만 그 서버의 모든 사용자에게 적용됨
  - 등록하면 그 저장소의 git 설정을 믿게 됨. 소유자를 믿을 수 있는 저장소만 등록하고 `'*'`는 쓰지 않음

## 쿠버네티스 Secret(로컬)

- `--context`를 반드시 지정. 네임스페이스 `bot-platform`이 먼저 있어야 함(첫 설치 1단계의 `--create-namespace`)
- 서버 측 적용(server-side apply). `last-applied-configuration` 주석에 값이 복사되지 않음

## 사내 시크릿 저장소

[External Secrets Operator](https://external-secrets.io/)의 `external-secrets.io/v1` 형식. 플랫폼이 다른 방식을 주면 `secrets.schema.yaml`의 이름·키를 그 방식으로 만듦.

```sh
local/secrets.sh external --store <이름> [--store-kind SecretStore] [--remote-prefix <접두어>]
```

- 저장소에는 Secret마다 항목 하나(`<접두어><Secret 이름>`, 접두어 기본값 `bot-platform/`)를 두고 그 속성 이름을 키와 같게 함
- `seaweedfs_s3_config`는 저장소에 두지 않고 `ExternalSecret`의 템플릿이 `langfuse-s3`, `claim-s3-dispatcher`, `claim-s3-worker`의 키로 조립. 그래서 셋이 모두 저장소에 있어야 `langfuse-s3`가 만들어짐
- 저장소 이름이 든 출력은 공개 저장소에 커밋하지 않음

## 객체 저장소의 계정

내장 SeaweedFS 한 대에 버킷과 계정을 나눔. 계정의 정책은 `secrets.schema.yaml`의 `seaweedfs`에 있음

| 계정(Secret과 같은 이름) | 버킷 | 할 수 있는 일 | 읽는 프로세스 |
|---|---|---|---|
| `claim-s3-dispatcher` | `bot-runtime-claim` | 목록, `claim/`의 쓰기와 지우기. 읽지 못함 | 디스패처 |
| `claim-s3-worker` | `bot-runtime-claim` | `claim/`의 읽기 | 활동 워커(`core`, `domain-*`, `agent`) |

- 권한의 원본은 [bot-runtime의 표](https://github.com/ai-workkit/bot-runtime/blob/main/docs/design/tasks/rt-claim.md#설정). 서비스 차트는 키를 파일로 붙여 경로를 `CLAIM_S3_ACCESS_KEY_FILE`, `CLAIM_S3_SECRET_KEY_FILE`로 넘기고, `CLAIM_S3_ENDPOINT`는 `http://bot-platform-s3-all-in-one:8333`, `CLAIM_S3_BUCKET`은 `bot-runtime-claim`. 활동 워커를 먼저 켬
- 워크플로 워커와 `record` 워커에는 붙이지 않음. 워크플로 워커는 이 키가 있으면 시작하지 않음
- 네트워크 정책은 디스패처와 활동 워커에서 SeaweedFS의 S3 포트(8333)로 가는 길만 엶. 활동 워커는 `bot-platform/egress: worker`와 bot-runtime 차트가 붙이는 `bot-runtime/mode: activity`로 고름. 관리 포트와 다른 봇 파드는 막힘.
- 켜기 전에 디스패처의 `DescribeWorkflowExecution`을 허용하는 [Temporal 서버 이미지](temporal.md#서버-이미지)(#200부터)를 먼저 배포함. 켜는 절차는 [bot-runtime의 차트 문서](https://github.com/ai-workkit/bot-runtime/blob/main/docs/design/tasks/rt-image.md#큰-이벤트-본문의-저장소)
- 버킷에 기한과 버전 관리를 두지 않음. 디스패처가 Temporal의 히스토리를 보고 지우며, 기한을 두면 승인을 기다리는 실행의 본문이 먼저 사라지고 버전 관리를 켜면 지운 본문이 남음
- 정책(`policyNames`)으로 적은 이유: SeaweedFS의 `actions` 형식으로 `List:<버킷>`을 주면 디스패처가 시작할 때 부르는 `HeadBucket`이 403(4.23에서 확인). `Read`를 더하면 통과하지만 본문을 읽을 수 있게 됨
- Langfuse의 계정은 `Admin`이라 이 버킷에도 닿음. 객체는 bot-runtime의 페이로드 키로 암호화돼 있어 내용은 읽지 못하지만 지울 수는 있음
- 이미 설치한 환경은 `.env`나 사내 시크릿 저장소에 네 값을 먼저 더함. SeaweedFS는 시작할 때 계정을 읽으므로 값을 만든 뒤 다시 시작함(Compose는 `up -d --force-recreate seaweedfs`, 쿠버네티스는 `kubectl rollout restart deployment/bot-platform-s3-all-in-one`). 그동안 Langfuse가 trace를 받지 못하고 Collector가 다시 보냄

## 액션 기록의 저장소

ontology의 액션 기록을 날마다 내보내는 작업 셋의 버킷과 계정. 권한의 원본은 [ontology의 표](https://github.com/ai-workkit/ontology/blob/main/docs/design/worm-export.md#권한)

| 계정(Secret과 같은 이름) | 버킷 | 할 수 있는 일 | DB 역할 |
|---|---|---|---|
| `action-log-s3-export` | `action-log-worm`(Object Lock) | `action-log/`의 버전 목록, 읽기, 쓰기, 보관 기간 걸기와 읽기. 지우지 못함 | `ontology_export` |
| `action-log-s3-verify` | `action-log-worm` | 위에서 쓰기와 보관 기간 걸기를 뺀 것 | 없음 |
| `action-log-s3-backup` | `action-log-body` | 버전 관리 상태, 목록, `action-body/`의 쓰기와 지우기. 읽지 못함 | `ontology_backup` |

- 사내의 저장소는 정하지 않음. Object Lock의 compliance 모드를 지원하고 이 배포 밖에 있어야 함. SeaweedFS의 잠금은 S3 API에서만 지켜져 filer나 디스크에 닿는 사람은 지울 수 있음. 정하면 그 저장소에 같은 권한의 계정 셋을 만들고 키를 위 Secret에 둠
- 계정을 내장 SeaweedFS에 만드는 곳은 로컬 쿠버네티스뿐. 버킷은 값 파일을 맞추려고 사내 차트에도 비어 있는 채로 생기지만 닿는 계정은 Langfuse의 `Admin`뿐이라 작업이 쓰지 못함. Compose에는 버킷도 만들지 않음
- 서비스 차트는 키를 `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`로 넘기고 버킷은 `ACTION_LOG_WORM_BUCKET`, `ACTION_LOG_BODY_BUCKET`, 주소는 `AWS_ENDPOINT_URL_S3`. 작업마다 자기 계정 하나만 붙임
- 원본과 다른 곳 하나: `action-log/`에 `ListBucket`을 더 줌. SeaweedFS 4.23은 접두어를 붙인 버전 목록을 `ListBucketVersions`가 아니라 접두어 자원의 `ListBucket`으로 검사해, 없으면 `export`와 `verify-export`가 403으로 실패함. 버전 목록으로 이미 보이는 이름만 보임
- 복원(`restore -bodies`)에 필요한 본문 읽기는 어느 계정에도 주지 않음. 사람이 복원할 때 따로 만듦
- 본문 백업에는 사람이 지워 달라고 한 글이 들 수 있어 `action-log-body`에 버전 관리를 켜지 않음. 켜면 `backup`이 실패함

## 값이 새지 않게 하는 장치

- 스크립트는 `set +x`로 시작하고 값을 명령 인자로 넘기지 않음. 오류에는 파일 경로, 줄 번호, 변수 이름만 씀
- `.env`는 `.gitignore`, 비밀값 파일은 `out/` 아래
- `tests/secrets.sh`가 성공·실패 경로의 출력을 모아 가짜 값과 그 base64가 없는지 확인

## 페이로드 키

Secret `temporal-codec-keyring`의 `keyring.json`은 [bot-runtime의 키 파일](https://github.com/ai-workkit/bot-runtime/blob/main/docs/design/tasks/rt-codec.md#키-파일-하나에-쓰는-키와-읽는-키를-함께-둠) 그대로임. 한 줄 JSON이라 `.env`에 적음

```sh
openssl rand -base64 32 | jq -Rrc --arg id "$(date +%Y-%m)" '"TEMPORAL_CODEC_KEYRING=" + ({write: $id, keys: {($id): .}} | tojson)' >>.env
```

- 파일로만 붙이고 경로를 `TEMPORAL_CODEC_KEYRING_FILE`로 넘김. 값을 환경 변수로 넣지 않음
- 받는 프로세스: `bot-runtime` 네임스페이스에 붙는 디스패처, 워커, 게시기와 `codec-server`, 사람이 실행하는 `reconcile-expect`. 관문과 `ontology` 네임스페이스의 워커, Web UI에는 주지 않음
- 이 이름이 생기기 전에 만든 `.env`에는 없으므로 위 명령으로 더함. 없으면 `files`와 `k8s`가 이름을 알리고 멈춤

교체. 단계와 넘어가는 조건은 [bot-runtime의 표](https://github.com/ai-workkit/bot-runtime/blob/main/docs/design/tasks/rt-codec.md#키-교체)가 원본이고 여기서는 배포에서 할 일만 적음

1. 새 키를 `keys`에 더하고 `write`는 옛 키로 둔 값을 넣음. 쿠버네티스는 사내 시크릿 저장소의 속성, Compose는 `.env`를 고쳐 `local/secrets.sh files`
2. 키를 받는 프로세스를 모두 다시 시작함. 키 파일은 시작할 때 한 번만 읽음. `codec-server`는 시작 로그에 키 id를 적고, 나머지는 시작 시각으로 확인
3. `write`를 새 키로 바꿔 1과 2를 다시 함. 모두 다시 시작한 시각을 적음
4. 30일이 지나고 bot-runtime의 확인을 마치면 `keys`에서 옛 키를 빼고 다시 시작함
5. 옛 키는 사내 시크릿 저장소에 35일 더 둠. `POSTGRES_BACKUP_RETENTION_DAYS`(사내 35)를 늘리면 이 기간도 늘림. 옛 백업으로 복구한 Temporal은 옛 키가 있어야 읽힘

- 1에서 바로 `write`를 바꾸면 아직 다시 시작하지 않은 프로세스가 새 값을 읽지 못함

## 다른 이슈가 정할 비밀값

| 비밀값 | 이슈 |
|---|---|
| 인증이 필요한 아웃바운드 프록시 | #10 |

더하는 PR은 `secrets.schema.yaml`과 위 표를 함께 고침.

## 아직 차트가 읽지 않는 Secret

`tests/secrets.sh`는 `secrets.schema.yaml`의 키를 차트 템플릿이 읽지 않으면 실패함. 읽는 템플릿이 아직 없는 Secret은 `pending`으로 표시함.

- `k8s: cnpg`인 `pending` 항목은 그때까지 Compose가 읽어야 함. 차트가 읽기 시작하면 표시를 지워야 통과함
- `claim-s3-dispatcher`, `claim-s3-worker`는 디스패처와 활동 워커의 차트를 더하는 PR(ai-workkit/bot-runtime#179)
- `action-log-s3-export`, `action-log-s3-verify`, `action-log-s3-backup`은 ontology의 내보내기 워커 셋을 더하는 PR
- `runtime-pg-app`, `ontology-pg-app`, 서비스 역할의 `<역할>-db`는 서비스 차트를 더하는 PR([우산 차트](tasks/dp-umbrella.md#서비스-차트-추가))이 읽게 됨
- `temporal-web-oidc`는 #32
- `temporal-codec-keyring`은 디스패처, 워커, 게시기, `codec-server`의 차트를 더하는 PR(#35, ai-workkit/bot-runtime#179)
- `k8s: none`(`postgres-replication`, `postgres-backup-cipher`)은 쿠버네티스에서 쓰지 않아 표시 없이 Compose 참조만 확인함

## 확인 못 한 것

- 클러스터 적용. `k8s`의 서버 측 적용과 External Secrets Operator가 만드는 Secret은 돌려 보지 못함. `ExternalSecret`은 CRD 3.0.0의 스키마와 대조, 템플릿은 Helm으로 렌더링해 확인
- 사내 시크릿 저장소의 종류와 연동 방식(#1에서 확인). 저장소에 따라 `remoteRef`의 `property`를 지원하지 않을 수 있음
