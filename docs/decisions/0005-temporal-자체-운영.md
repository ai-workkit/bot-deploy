# ADR-0005 Temporal 사내 자체 운영

- 상태: 채택(2026-12-22 결정)
- 날짜: 2026-12-22
- 범위: 봇 플랫폼의 Temporal 서버(bot-runtime, ontology 네임스페이스)

## 맥락

- 디스패처가 봇 실행을 Temporal 워크플로로 시작하고, 워커가 봇 그룹별 task queue에서 받는다(ADR-0002)
- 회사는 클라우드 관리형 대신 사내에서 직접 구축·운영한다. Temporal도 사내에서 운영한다
- 배포 대상은 셋이다(ADR-0006): 사내 쿠버네티스, 쿠버네티스 없는 사내 서버(Docker Compose), 개인 맥 로컬

## 결정

### 배포

- 사내 쿠버네티스: 공식 Helm 차트(`temporalio/helm-charts`). 차트는 DB를 설치하지 않으므로 persistence는 ADR-0004의 Postgres를 쓴다
- 쿠버네티스 없는 서버와 로컬: 같은 서버 이미지(`temporalio/server`, Authorizer를 넣은 자체 빌드)와 스키마 도구(`admin-tools`)를 Compose로. 개발용 `auto-setup` 이미지는 쓰지 않는다
- 서버 버전은 `versions.yaml` 한 곳에서 고정해 세 대상이 같은 버전을 쓴다

### persistence

- 기록 저장소와 visibility 저장소를 다른 DB로 둔다(`temporal`, `temporal_visibility`). 다른 서비스와 같은 Postgres 클러스터를 쓰지 않는다(`temporal-pg`)
- 예상 부하: 봇 300개 × 하루 200회 × 실행당 30액션 = 하루 180만 액션(평균 초당 약 21, 피크 10배 가정). 이 가정은 실제 부하 모델로 다시 계산한다
- Postgres로 시작한다. Cassandra로 갈 문턱은 이 플랫폼이 정한 값이다: 예상 피크의 3배 부하 테스트에서 persistence 지연 p99가 100ms를 넘거나 DB CPU가 70%를 넘고, 수직 확장으로 내려가지 않을 때
  - 근거: Temporal 문서는 DB 크기를 부하 테스트로 정하라고 하고 공식을 주지 않는다. 공개 사례(Quo)는 단일 쓰기 노드 Postgres가 쓰기 폭주에서 막혀 Cassandra로 옮겼다
  - Cassandra는 visibility 저장소로 쓸 수 없으므로 옮기면 visibility는 Postgres나 Elasticsearch로 남긴다

### history shard 수

- 클러스터를 만들 때 정하고 바꿀 수 없다. 서버 이미지 기본값 4는 개발용이다. 공식 소규모 배포 가이드는 512를 쓰라고 적고, 운영 체크리스트는 부하 테스트로 용량을 정하라고 한다
- 512를 기본으로 두고 1024와 같은 부하 테스트를 돌려 봇 수가 3배가 돼도 맞는 값을 고르고 근거를 이 ADR 부록에 적는다. 세 대상이 같은 값을 쓴다(값 차이 허용 목록에 넣지 않음). 바꾸려면 새 클러스터로 이전해야 한다

### 고가용성

- 쿠버네티스: frontend·history·matching·worker를 각각 3 레플리카 이상, PodDisruptionBudget, 노드 분산
- Compose: 네 서비스를 한 프로세스로 띄우는 공식 소규모 배포 구성. 문서도 서버 고가용성과 무중단 업그레이드가 없다고 적는다. 서버 장애 동안 실행은 멈추고 이벤트는 inbox에 남는다. 복구 시간은 Postgres 복구 시간이 정한다(ADR-0004 표)
- 멀티 클러스터 복제는 처음에 두지 않는다. 운영 체크리스트는 미션 크리티컬 서비스에 복제가 필요하다고 적는다. 이 플랫폼은 Temporal이 멈춰도 inbox가 이벤트를 30일 보존하고 워크플로 ID 중복 거부로 이중 실행을 막으므로, 데이터센터 장애 때 실행이 늦어지는 것으로 받아들인다. 실행 지연 허용이 4시간보다 짧은 봇이 생기면 복제를 다시 검토한다

### 보안

- mTLS: internode(history·matching 등)와 frontend(워커·디스패처·Codec Server) 모두. 인증서는 cert-manager(쿠버네티스)나 같은 사내 CA 파일(Compose)
- Authorizer와 ClaimMapper: 기본 noopAuthorizer는 모든 API 요청을 허용한다. 인증서 주체를 역할(디스패처 시작, 워커 폴링, 운영자 조회·종료, Codec Server)로 바꾸는 ClaimMapper와 역할별 API를 허용하는 Authorizer를 넣은 서버를 빌드한다
- Payload Codec: 워커가 AES-256-GCM으로 암호화하고 Temporal 저장소에는 암호문만 둔다. 사람이 볼 때는 사내 Codec Server(사내 SSO 인증)로만 복호화한다
- 큰 값은 claim-check(사내 S3 호환 저장소 + 참조), 긴 실행은 Continue-As-New. 페이로드 요청 하나 2MB, 히스토리 51,200 이벤트·50MB가 한도이고 자체 운영은 페이로드 512KB, 히스토리 10,240 이벤트·10MB에서 경고한다
- Web UI는 사내 SSO 뒤에만

### 외부 호출

- 워커의 모델 API, Slack, GitHub 호출은 사내망에서 나간다. 아웃바운드 프록시와 구성요소별 허용 목록을 둔다(ADR-0006)
- Slack Socket Mode는 관문이 바깥으로 여는 WebSocket만 쓰므로 사내망에 인바운드 공개가 필요 없다. GitHub·Jira 웹훅만 경계 인그레스로 들어온다

### 운영

- 업그레이드: 마이너를 하나씩 올리고, 올리기 전에 현재 마이너의 최신 패치로 맞춘다. 스키마 업데이트 → 서비스 롤링
- 백업·복구: Temporal 상태는 `temporal-pg` 백업에 들어 있다(ADR-0004). 복구 리허설에서 Temporal DB를 함께 복구하고, inbox 커서와 복구 시각이 어긋날 때 디스패처 재시작이 이중 실행 없이 따라잡는지 확인한다
- 지표·경보: frontend 오류율, persistence 지연, shard 잠금 대기, task queue 백로그(큐별), 워크플로 실패율
- 네임스페이스: `bot-runtime`, `ontology`. 닫힌 실행 보관 30일(워크플로 ID 중복 거부 범위)

## 대안

| 대안 | 판단 |
|---|---|
| 자체 운영(채택) | 사내 운영 방침. 체크리스트 항목(shard, persistence, mTLS, Authorizer, 업그레이드)을 이슈로 진행 |
| Temporal Cloud 복제 네임스페이스 | 비교 대안. SLA 99.99%, RPO 1분 미만, RTO 20분, 서울 리전(AWS ap-northeast-2) 있음. 요금은 액션 100만 개당 50달러부터, 위 가정이면 월 약 5,400만 액션. 사내 운영 방침과 데이터 반출 검토가 필요해 고르지 않음 |
| Cassandra로 시작 | 운영 대상이 하나 늘고 visibility는 따로 둬야 함. 예상 부하에서 필요가 확인되지 않음 |

## 결과

- 좋아지는 것: 데이터가 사내에 남는다. 세 배포 대상이 같은 서버 이미지와 같은 shard 수를 쓴다
- 치르는 것: 2주 간격으로 나오는 릴리스를 마이너 하나씩 따라가고, Authorizer 서버 빌드를 유지한다. 데이터센터 장애 때 실행이 Postgres 복구 시간만큼 늦어진다
- 지켜야 할 것: shard 수를 바꾸는 PR은 새 클러스터 이전 계획 없이 병합하지 않는다. Authorizer 없는 서버를 사내에 띄우지 않는다

## 부록: history shard 수

- 값: 512. 세 대상이 같음. 사내 서버의 부하 테스트 전이라 확정은 아님(ai-workkit/bot-deploy#31)
- 부하: 초당 625 액션 이상. 봇이 300개에서 900개로 늘었을 때의 예상 피크와 같음
- 고르는 기준: persistence 문턱 아래이고 shard 잠금 대기와 DB 쓰기 차례 대기의 p95가 5ms 이하인 값 중 작은 쪽

2026-12-25 CI 러너(4코어)의 결과. 목표 부하를 처리하지 못해 판정은 보류

| | 512 | 1024 | 기준 |
|---|---|---|---|
| shard 잠금 대기 p95 | 1ms 미만 | 1ms 미만 | 5ms 이하 |
| shard DB 쓰기 차례 대기 p95 | 41.2ms | 1ms 미만 | 5ms 이하 |
| 처리한 부하 | 초당 115 액션 | 초당 110 액션 | 초당 625 액션 이상 |
| 적은 부하(초당 30 액션)의 persistence 호출 | 초당 313 | 초당 398 | |

- 512를 그대로 두는 이유: 공식 소규모 배포 가이드의 값이고, 부하가 적을 때 1024보다 DB 호출이 적음. 1024가 처리량을 늘린다는 결과는 없음
- 바뀔 수 있는 이유: DB 쓰기가 느린 상태에서 512의 쓰기 차례 대기가 기준을 넘음. 사내 서버에서도 넘으면 1024로 바꿈
- 값을 바꾸는 데 이전이 필요 없는 때는 첫 클러스터를 만들기 전뿐임. 사내 클러스터를 만들기 전에 사내 서버에서 재고 확정함
- 방법과 전체 표: [Temporal history shard 수 부하 테스트](../measurements/temporal-shards.md)

## 부록: 복구 리허설과 복제 재검토

이슈 ai-workkit/bot-deploy#42. 절차는 [Temporal DB 복구 뒤 디스패처 맞추기](../runbooks/temporal/restore.md), 재현은 `tests/temporal-restore.sh`

### 리허설

2026-12-31, Docker Compose 한 대(Apple M3 Pro, Docker VM 5.8GiB), 새로 만든 작은 DB, 원격 저장소는 같은 기기의 SeaweedFS

| 상황 | 디스패처를 다시 시작했을 때 | 커서를 되돌린 뒤 | 중복 시작 |
|---|---|---|---|
| Temporal이 커서보다 옛 시점. 이벤트 다섯 가운데 실행 둘을 잃음 | 새 이벤트만 시작. 잃은 둘은 돌아오지 않음 | 잃은 둘만 시작. 남은 넷은 끝난 것까지 거부 | 0 |
| 커서가 Temporal보다 옛 시점. 이벤트 하나는 읽기 전으로, 하나는 받기 전으로 돌아감 | 다시 읽은 것과 다시 받은 것 모두 거부 | 필요 없음 | 0 |

- 복구를 시작해 접속을 받기까지 `temporal-pg` 20초, `runtime-pg` 15초. 데이터가 작아 운영의 시간이 아님

- 원격 저장소와 끊긴 동안 서버를 잃은 것으로 어긋남을 만들고 원격 저장소의 최신 시점으로 복구함. 디스패처는 bot-runtime의 실제 실행 파일
- 재시작만으로 따라잡는다는 위 「운영」의 기대는 커서가 뒤일 때만 맞음. Temporal이 커서보다 옛 시점이면 디스패처가 그 사이 이벤트를 다시 읽지 않아 실행이 빠짐. 커서를 되돌리는 절차를 더함
- 다시 시작한 실행은 처음부터 돎. 답은 `publication`의 키가 같아 또 올라가지 않고 모델 비용은 다시 듦
- 재지 않은 것: 운영 크기의 복구 시간, 사내 저장소의 회선, 쿠버네티스에서의 같은 순서. 쿠버네티스의 데이터센터 전환은 `runtime-pg`로만 [리허설](../runbooks/postgres-dr.md#리허설-기록)함

### 복제 재검토

판정(2026-12-31): 멀티 클러스터 복제를 두지 않음. 조건인 「실행 지연 허용이 4시간보다 짧은 봇」이 없음

- 근거: bot-runtime main의 봇 정의 넷 가운데 켜진 것은 `ui-qa` 하나. GitHub Actions에서 돌아 Temporal을 쓰지 않음. 나머지 셋(`deploy-verify`, `ops-board`, `work-bot`)은 꺼져 있음
- 봇 정의에는 허용 지연을 적는 자리가 없음. 봇을 켜는 사람이 이 조건을 확인해야 함
- 다시 볼 때: 꺼진 셋 가운데 하나를 켤 때, 4시간 안에 답해야 하는 봇을 더할 때, 사내 데이터센터 전환 리허설이 4시간을 넘길 때
- 함께 볼 것: 이벤트로 시작한 실행은 받은 지 1시간(`dispatch.MaxWait`)에 봇의 `timeout`을 더한 시각이 지나면 모델을 부르지 않고 시간 초과로 끝남. 그보다 긴 장애에서 이벤트는 inbox에 남아도 요청이 늦게 처리되는 것이 아니라 다시 요청해야 함

## 출처

- 운영 체크리스트(shard, 부하 테스트, 마이너 하나씩, 복제): https://docs.temporal.io/self-hosted-guide/production-checklist
- 소규모 배포(Compose, shard 512, 한계): https://docs.temporal.io/self-hosted-guide/small-deployment
- 보안(noopAuthorizer, ClaimMapper, mTLS): https://docs.temporal.io/self-hosted-guide/security
- 공식 Helm 차트(DB 미설치, Cassandra는 visibility 불가): https://github.com/temporalio/helm-charts
- 데이터 암호화와 Codec Server: https://docs.temporal.io/production-deployment/data-encryption
- 한도: https://docs.temporal.io/cloud/limits, https://docs.temporal.io/self-hosted-guide/defaults
- Cloud 비교: https://temporal.io/sla, https://docs.temporal.io/cloud/high-availability, https://docs.temporal.io/cloud/regions, https://temporal.io/pricing
- Quo 사례: https://www.quo.com/blog/postgres-to-cassandra/
