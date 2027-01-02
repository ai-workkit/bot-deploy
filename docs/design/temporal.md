# Temporal 구성

쿠버네티스는 네 서비스를 나눠 띄우고 Compose는 한 프로세스에 모두 띄움. 서버 이미지, shard 수, 네임스페이스, 저장소는 같음. 이슈 #32. 직접 운영하기로 한 이유와 버전 정책은 [ADR-0005](../decisions/0005-temporal-자체-운영.md).

| | 사내 쿠버네티스 | 로컬 쿠버네티스 | Compose(사내·로컬) |
|---|---|---|---|
| frontend, history, matching, worker | 파드 각 3개 | 파드 각 1개 | 컨테이너 1개에 넷 모두 |
| Web UI | 파드 2개 | 파드 1개 | 컨테이너 1개 |
| 스키마 | Job | Job | 일회성 서비스 `temporal-schema` |
| 네임스페이스 | Job | Job | 일회성 서비스 `temporal-namespaces` |
| `temporal-pg` | 3인스턴스, `max_connections` 300 | 1인스턴스, 300 | 1인스턴스, 100 |

- 서버 이미지는 공식 이미지에 [주체별 권한 검사](#권한)를 넣은 `ghcr.io/ai-workkit/temporal-server`, 스키마와 CLI는 `temporalio/admin-tools`. 다른 서버 이미지는 `templates/temporal/validate.yaml`이 렌더링에서 거부함. 시작할 때 스키마를 함께 만드는 개발용 `auto-setup` 이미지도 어느 자리에서나 거부함
- `numHistoryShards`는 512. 만든 뒤 바꿀 수 없어 `values.schema.json`이 다른 값을 거부함. 서버는 설정과 DB에 기록된 값이 다르면 DB의 값을 씀

## 노드 하나를 비울 때

- 다섯 구성요소(네 서비스와 web)마다 PodDisruptionBudget `maxUnavailable: 1`. 노드를 비우거나 노드 그룹을 교체할 때 서비스마다 한 파드씩만 나감
  - `minAvailable`은 쓰지 않음. 로컬은 파드가 하나라 `minAvailable: 1`이면 노드를 비울 수 없음
  - 노드가 갑자기 죽는 것은 PDB가 막지 못함. 그때는 아래 분산이 피해를 서비스당 한 파드로 줄임
- 노드 분산은 `kubernetes.io/hostname` 기준 `maxSkew: 1`, `DoNotSchedule`. 노드가 셋이면 서비스마다 한 노드에 하나씩 뜸
- `nodeTaintsPolicy: Honor`로 파드가 갈 수 없는 노드를 계산에서 뺌. 비운 노드에 자동으로 붙는 `unschedulable` 테인트도 여기에 들어감. 기본값 `Ignore`면 그 노드를 파드 0개로 세어, 내보낸 파드가 남은 노드에 뜨지 못함
  - 대가: 노드를 되돌린 뒤에도 파드 둘이 한 노드에 남음. 점검이 끝나면 `kubectl -n bot-platform rollout restart deployment -l app.kubernetes.io/name=temporal`로 다시 나눔

### 노드 비우기 측정

`tests/temporal.sh kind`가 PR마다 CI에서 잼. 워커 노드 하나를 `kubectl drain`으로 비우는 동안 쉬지 않는 워크플로 넷과 1초마다 새로 시작하는 짧은 워크플로를 돌리고 흐름마다 완료 사이의 가장 긴 공백을 잼. 공백이나 새 워크플로의 지연이 60초를 넘거나 끝나지 않은 실행이 하나라도 있으면 테스트가 실패함.

2026-12-25의 [실행](https://github.com/ai-workkit/bot-deploy/actions/runs/51713108612). 쉬지 않는 워크플로 칸은 넷 가운데 가장 긴 값.

| 비운 노드 | 비우는 데 | 쉬지 않는 워크플로의 공백 | 새 워크플로의 완료 사이 공백 | 새 워크플로의 가장 긴 지연 | 다시 보낸 시작 요청 |
|---|---|---|---|---|---|
| `temporal-pg` 대기 서버가 있는 노드 | 4.0초 | 11.5초 | 4.0초 | 3.1초 | 0번 |
| `temporal-pg` 주 서버가 있는 노드 | 23.8초 | 18.6초 | 17.9초 | 17.0초 | 3번 |

- 시작한 새 워크플로 167건이 모두 끝남. 앞선 실행 둘([1](https://github.com/ai-workkit/bot-deploy/actions/runs/51708365540), [2](https://github.com/ai-workkit/bot-deploy/actions/runs/51710522570))의 가장 긴 공백은 대기 노드 13.3초와 5.7초, 주 노드 24.4초
- 주 서버가 있는 노드를 비우면 CNPG가 주 서버를 옮기는 동안 Temporal도 쓰지 못함. 진행하던 워크플로는 저절로 이어지지만 새 시작 요청은 SDK의 제한 시간 10초를 넘겨 `context deadline exceeded`로 실패할 수 있음. 위 두 번째 실행에서 7건이 실패함
  - 부르는 쪽은 정한 워크플로 ID와 `REJECT_DUPLICATE`로 다시 보내야 함. 앞 요청이 이미 시작했으면 같은 실행을 돌려받음. 시험 클라이언트가 이 방식임
- 조건: GitHub Actions 러너의 kind, 쿠버네티스 1.37.0, 워커 3대, 사내 레플리카 수에 자원과 디스크만 줄임. 실제 부하와 사내 스토리지에서는 달라짐
- 서비스마다 파드 둘을 잇달아 축출하면 두 번째는 PDB가 거부하는 것도 같은 테스트가 확인

### CI의 간헐 실패

2026-12-25부터 12-29까지 kind 시나리오가 실패한 CI 로그를 읽어 나눔. 12-31과 2027-01-01의 실행 넷을 더함. 2027-01-01 08:27부터 01-02 15:52까지(UTC)는 `temporal` job이 14번 이어서 통과함. 시나리오를 만들던 브랜치의 실행은 뺌.

| 실패 | 실행 | 로그로 확인한 것 | 원인 |
|---|---|---|---|
| 기동 직후의 명령이 바로 거부됨 | [52008412269](https://github.com/ai-workkit/bot-deploy/actions/runs/52008412269) | `Frontend is not healthy yet`. 0.25초 뒤에 그 파드가 `Frontend is now healthy`를 남김 | 확인함. 아래 「준비 검사」 |
| 기동 직후의 명령이 5초 안에 답을 받지 못함 | [51730398718](https://github.com/ai-workkit/bot-deploy/actions/runs/51730398718) [51752024545](https://github.com/ai-workkit/bot-deploy/actions/runs/51752024545) [51942356945](https://github.com/ai-workkit/bot-deploy/actions/runs/51942356945) [51995445801](https://github.com/ai-workkit/bot-deploy/actions/runs/51995445801) [52009396900](https://github.com/ai-workkit/bot-deploy/actions/runs/52009396900) [52072476369](https://github.com/ai-workkit/bot-deploy/actions/runs/52072476369) [52234888149](https://github.com/ai-workkit/bot-deploy/actions/runs/52234888149) [52502767968](https://github.com/ai-workkit/bot-deploy/actions/runs/52502767968) [52902269411](https://github.com/ai-workkit/bot-deploy/actions/runs/52902269411) | TCP와 TLS는 됨. 준비 시각이 남은 파드는 모두 실패보다 7~28초 앞섬(명령은 실패 5초 전에 시작함) | 준비 상태와 무관함. 명령이 러너의 바깥 DNS를 기다림. 같은 문구와 시간을 재현함. 아래 「이름 풀이」 |
| 대기 노드를 비울 때 워크플로 넷 가운데 하나만 길게 멈춤 | [51789055115](https://github.com/ai-workkit/bot-deploy/actions/runs/51789055115) 65.2초, [51941758164](https://github.com/ai-workkit/bot-deploy/actions/runs/51941758164) 59.0초(통과) | 나머지 셋은 3.4초 이하 | 모름. matching의 long poll 기본값 1분과 길이가 비슷하나 확인하지 못함 |
| 주 노드를 되돌린 뒤 Postgres가 420초 안에 준비되지 않음 | [51941758164](https://github.com/ai-workkit/bot-deploy/actions/runs/51941758164) | 옛 주 서버 `temporal-pg-1`이 돌아와 떠 있으나 7분 동안 준비되지 않음. Postgres 로그는 남지 않음 | 모름. 아래 줄과 모양이 같으나 기록이 없음 |
| 위와 같음 | [53112553984](https://github.com/ai-workkit/bot-deploy/actions/runs/53112553984) | `temporal-pg-1`이 대기로 돌아온 뒤 `ReplicaDiverged`로 격리됨 | 확인함. [장애 조치 뒤 격리되는 대기](postgres.md#장애-조치-뒤-격리되는-대기)(#163)와 같은 일 |
| 주 노드를 비우는 동안 새 워크플로 둘의 완료를 받지 못함 | [53037849275](https://github.com/ai-workkit/bot-deploy/actions/runs/53037849275) | `dial tcp …:5432: i/o timeout` 2건. 결과를 기다리던 호출의 실패임 | 확인함. 같은 문구를 재현함. 아래 「결과 기다리기」 |
| 주 노드를 비우는 동안 새 워크플로 하나의 완료를 받지 못함 | [52161265001](https://github.com/ai-workkit/bot-deploy/actions/runs/52161265001) [53089641981](https://github.com/ai-workkit/bot-deploy/actions/runs/53089641981) | `context deadline exceeded` 1건씩. 시작 요청의 실패는 다시 보내므로 결과를 기다리던 호출의 실패임 | SDK가 포기한 까닭은 같음(아래 「결과 기다리기」). 어느 구간이 기한을 넘겼는지는 모름 |
| 주 노드를 비우는 동안 새 워크플로의 시작만 57초 막힘 | [52943935852](https://github.com/ai-workkit/bot-deploy/actions/runs/52943935852)의 첫 시도 | 쉬지 않는 넷은 15.6~16.8초만 멈춤. 새로 뜬 frontend 파드 하나가 `Ready`인데 1분 반이 지나도 요청을 받지 않음 | 확인함. 아래 「시작하다 멈춘 frontend」 |

준비 검사

- 차트의 frontend 준비 검사는 포트가 열렸는지만 봄. 서버는 포트를 연 뒤 다른 서버 파드를 찾을 때까지 워크플로와 관리 요청을 `Unavailable`로 거부함(1.33.0의 `service/frontend/workflow_handler.go`, `common/rpc/interceptor/health.go`)
- 테스트는 frontend 파드마다 `Frontend is now healthy`가 남은 뒤에 첫 명령을 보냄. 60초 안에 남지 않으면 실패. 명령이 실패하면 다시 보내지 않고 그대로 실패함
- 운영에서도 파드가 뜰 때 같은 구간이 있음. 부르는 쪽이 이때 겪는 실패는 재지 않음

이름 풀이

- Temporal CLI와 Go SDK는 gRPC의 DNS resolver를 씀. 주소를 찾으면서 SRV `_grpclb._tcp.<이름>`과 TXT `_grpc_config.<이름>`도 차례로 찾고, 셋이 끝나야 첫 요청을 보냄(grpc-go 1.83.2 `internal/resolver/dns/dns_resolver.go`)
- 이름이 `bot-platform-temporal-frontend`면 검색 도메인을 다 돈 뒤 그 이름 그대로를 CoreDNS가 바깥 DNS로 넘김. SRV와 TXT가 없는 이름이라 새로 띄운 명령마다 바깥의 답을 기다림. CoreDNS가 「없음」을 30초 기억하므로 기동 직후의 몇 명령에서 드러나기 쉬움
- 명령의 첫 요청은 5초로 끝남. 바깥의 답이 그보다 늦으면 `context deadline exceeded`만 남음. 연결을 맺지 못한 실패에는 `while waiting for connections to become ready`가 붙어 구분됨. CLI가 뒤이어 보이는 TCP와 TLS 확인은 새 연결의 결과임
- 재현(2026-12-31, kind 노드 하나, admin-tools 1.33.0, 응답하는 개발 서버). CoreDNS의 바깥 DNS를 답이 없는 주소로 바꿈

| 주소 | 결과 |
|---|---|
| `bot-platform-temporal-frontend:7233` | 5초 뒤 실패. CI와 같은 문구 |
| 같은 주소, `GRPC_ENABLE_TXT_SERVICE_CONFIG=false` | 4.4초 만에 성공. SRV는 그대로 찾음 |
| `bot-platform-temporal-frontend.<네임스페이스>.svc.cluster.local.:7233` | 0.6초 만에 성공 |

- 테스트의 클라이언트는 끝에 점이 있는 전체 이름을 씀. 서버의 네임스페이스 Job은 차트가 짧은 이름을 넣고, 실패하면 다시 시도해 끝남
- Compose의 `app` 네트워크는 `internal`이라 Docker의 DNS가 바깥에 묻지 않고 바로 답함
- CI 로그에는 DNS 기록이 없어 그때의 지연을 직접 보지는 못함. 진단에 CoreDNS 로그를 더함
- 쿠버네티스에서 도는 봇 워커도 짧은 이름을 쓰면 시작할 때 같은 구간이 있음

시작하다 멈춘 frontend

- 순서(UTC). 10:26:44.077 새 frontend가 포트를 엶 → 10:26:45 주 서버를 옮기느라 `temporal-pg-1`이 내려가며 DB 접속이 실패함(`the database system is shutting down`) → 그 뒤 로그가 없음. 10:26:53에 준비 검사를 통과했고, 10:28:18의 진단에서 이 파드만 8초 안에 답하지 않음
- 서버는 포트를 먼저 열고 DB 접속을 마친 뒤에 요청을 받기 시작함. 접속에 기한이 없어 사라진 주 서버로 가던 접속이 시작을 붙잡음(1.33.0의 `sqlplugin/db_handle.go`, `temporal/server_impl.go`). 준비 검사는 포트만 봐 이 파드로도 요청이 감
- 클라이언트는 연결 하나를 계속 씀. 시작을 보내는 연결이 이 파드에, 워커의 연결이 다른 파드에 붙어 시작만 막힌 것으로 봄. 다시 보낸 시작 요청 110번은 요청마다 SDK의 기한 10초를 다 쓰고 1초 쉰 횟수와 맞음. 어느 파드에 붙었는지는 기록에 없음
- 재현: Compose의 Postgres 앞에 중계를 두고 시작하는 도중 접속을 끊은 뒤 새 접속에 답하지 않음. 고치기 전에는 포트가 열린 채 141초가 지나도 요청을 받지 않고, 고친 뒤에는 5초 뒤 종료 코드 1로 끝나 다시 시작할 수 있음
- 고침: 두 저장소의 접속에 `connect_timeout` 5초([DB 연결](#db-연결))
- 남은 것: 준비 검사는 그대로라 멈춘 5초 안에 검사를 통과하면 그동안 요청이 갈 수 있음. 서버 이미지에 mTLS로 상태를 묻는 도구가 없어 바꾸지 않음

결과 기다리기

- 워크플로가 실패한 것이 아니라 결과를 묻는 요청이 실패함. 서버 1.33.0은 DB에 새로 접속하다 기한을 넘긴 오류(`i/o timeout`)를 연결 끊김(`Unavailable`)으로 바꾸지 않아(`sqlplugin/db_handle.go`의 `ConvertError`) gRPC의 `DeadlineExceeded`로 나감(api 1.64의 `serviceerror/convert.go`)
- Go SDK 1.53.0은 `Unavailable`과 `Unknown`은 스스로 다시 부르지만 `DeadlineExceeded`는 부르는 쪽의 기한과 구분하지 못해 다시 부르지 않음(`internal/common/retry/interceptor.go`)
- 재현: `tests/fixtures/temporal/flow/main_test.go`. 실제 SDK에 가짜 서버가 두 오류를 보내면 한 번만 부르고 CI와 같은 문구로 실패함
- 운영의 영향: 떠 있는 서비스 가운데 결과를 기다리는 것은 없음. bot-runtime의 디스패처와 ontology의 수집기는 시작만 하고, 디스패처는 시작이 실패하면 커서를 두고 같은 ID로 다시 보냄. 사람이 치는 ontology의 `resync` 명령은 결과를 기다리며 다시 부르지 않아, 장애 조치와 겹치면 실행은 이어지는데 명령만 오류로 끝날 수 있음(코드로 본 것이고 재현하지 않음). 결과를 기다리는 코드는 `DeadlineExceeded`에서 같은 실행을 다시 기다려야 함
- 고침: 시험 클라이언트가 이 오류에서만 같은 실행을 다시 기다리고 `retry`로 남김. 기다린 시간은 실행의 지연에 그대로 들어가 60초를 넘으면 실패하고, 워크플로의 실패와 시간 초과, 그 밖의 오류는 바로 실패함. 업그레이드 리허설에도 실행 하나의 60초 한도를 더함
- 추정: 접속 기한 5초(위의 「고침」)가 없을 때는 접속이 요청의 기한까지 붙잡혀 같은 실패가 `context deadline exceeded`로 보였을 수 있음

다음 실패에서 볼 기록. 실패하면 `tests/temporal.sh`가 진단으로 남김

| 물음 | 기록 |
|---|---|
| 러너의 부하인지 | `/proc/loadavg`, `/proc/pressure`, 노드 컨테이너의 CPU와 메모리 |
| 노드 문제인지 | 노드 조건과 바뀐 시각, 노드 이벤트 |
| 어느 frontend가 답하지 않는지 | 파드마다 요청을 받기 시작한 시각, 파드 주소로 보낸 요청의 답과 걸린 시간 |
| Postgres가 왜 준비되지 않는지 | 파드의 준비 시각과 앞 실행의 종료 이유, 승격 시각, 인스턴스가 보고한 상태, Postgres와 운영자 로그 |
| 멈춘 구간에 서버가 무엇을 했는지 | 가장 길게 멈춘 흐름과 시각, 할당량 알림을 뺀 서버 로그, 다시 보낸 시작 요청과 결과 기다리기의 이유 |

## 자원

사내 값은 [값 계약](tasks/dp-values.md)의 표. web, admin-tools, 스키마와 네임스페이스 Job은 두 대상이 같아 `charts/bot-platform/values.yaml`에 둠.

- 모든 컨테이너에 CPU·메모리 요청과 메모리 상한이 있음. 없으면 `tests/temporal.sh`가 실패함
- 쿠버네티스에는 CPU 상한을 두지 않음. 다른 구성요소와 같은 [값 계약](tasks/dp-values.md)의 규칙. 상한에 걸린 파드는 노드의 CPU가 남아도 느려짐
- 요청량은 부하로 잰 값이 아닌 [인프라 산정](infra-sizing.md)의 추정. 사내 서버에서 부하 테스트를 돌린 뒤 고침

## DB 연결

Temporal은 [연결 풀](postgres.md#연결-풀)을 거치지 않고 `temporal-pg`에 바로 붙음. 파드마다 두 저장소에 따로 풀을 엶.

| | 파드 | 파드당 연결(기록 + 조회) | 최대 | `max_connections` |
|---|---|---|---|---|
| 사내 쿠버네티스 | 12 | 10 + 5 | 180 | 300 |
| 사내, 배포하는 동안(서비스마다 하나씩 더) | 16 | 10 + 5 | 240 | 300 |
| Compose | 네 서비스를 한 프로세스에 | 서비스마다 10 + 10 | 80 | 100 |

- 상한이 없으면 부하가 커질 때 연결을 다 써서 `too many clients already`가 남([Temporal 구성 시제품](tasks/dp-compose.md#temporal))
- 접속은 5초 안에 되지 않으면 포기함(`connect_timeout`). 서버는 시작할 때 실패하면 끝나고 다시 뜸. 떠 있는 서버는 다음 요청에서 다시 접속함
- 남는 60개는 스키마 작업, 관리 접속, 지표 수집, 백업의 몫. `tests/temporal.sh`가 레플리카 수나 상한을 바꿔도 20개 넘게 남는지 계산함
- 이미 떠 있는 클러스터에서 `max_connections`를 바꾸면 CNPG가 인스턴스를 차례로 재시작함
- 10과 5는 계산값. 사내 부하에서 커넥션 대기가 보이면 `loadtest/temporal/persistence/`로 다시 정함

## 네임스페이스

| 네임스페이스 | 닫힌 실행 보관 | 쓰는 곳 |
|---|---|---|
| `bot-runtime` | 30일 | 봇 런타임 |
| `ontology` | 30일 | 온톨로지 서비스 |

- 배포할 때마다 작업이 돌지만 없는 네임스페이스만 만들고 있는 것은 그대로 둠. 손으로 바꾼 보관 기간이 배포로 되돌아가지 않음
- 보관 기간을 바꾸려면 `values.yaml`과 `compose/data.yaml`을 함께 고친 뒤 `temporal operator namespace update -n <이름> --retention <기간>`을 직접 실행함. 줄이면 지난 실행은 다시 볼 수 없음
- 더할 때도 두 파일을 함께 고침. 목록이 다르면 `tests/temporal.sh`가 실패함

## mTLS

이슈 #33. 인증서의 이름과 발급은 [TLS 인증서](tls.md).

| 구간 | 포트 | 서버가 내는 인증서 | 접속하는 쪽이 내는 인증서 | 두 인증서의 CA |
|---|---|---|---|---|
| 클라이언트 → frontend | 7233, 7243 | `temporal-frontend-tls` | `bot-dispatcher-tls`, `bot-worker-tls`, `temporal-web-tls`. admin-tools와 네임스페이스 작업은 `temporal-frontend-tls`, Temporal의 worker 서비스는 `temporal-worker-tls` | 공통 CA |
| 서비스 사이의 gRPC | 7234, 7235 | `temporal-internode-tls` | `temporal-internode-tls` | internode 전용 CA |
| 멤버십 | 6933, 6934, 6935, 6939 | `temporal-internode-tls` | `temporal-internode-tls` | internode 전용 CA |

- 표의 포트는 모두 클라이언트 인증서를 요구함. 인증서가 없거나 다른 CA가 서명했으면 TLS 악수에서 끊음. 값 파일로 끄는 길은 `values.schema.json`이 막음
- 전용 CA가 서명하는 인증서는 `temporal-internode-tls` 하나. 봇과 Web UI의 인증서로 history와 matching에 직접 접속하면 TLS 악수에서 끊김. 그 접속이 되면 frontend에서 하는 [권한 검사](#권한)를 거치지 않음
  - 쿠버네티스는 차트가 만든 자체 서명 CA `temporal-internode-ca`(5년)와 같은 이름의 `Issuer`. `tls.clusterIssuer`를 쓰지 않음. Compose는 `certs.sh`가 만드는 `<디렉터리>/temporal-internode-ca.crt`와 `.key`. 사내 CA를 줘도 internode는 이 CA가 서명함
  - 어느 인증서가 전용 CA를 쓰는지는 `values.yaml`의 `tls.certificates.<이름>.ca`가 정하고, 스키마가 `temporal-internode-tls`에만 허용함
- Temporal의 worker 서비스는 공통 CA가 서명한 `temporal-worker-tls`(CN `temporal-worker`)로 frontend에 접속함(`global.tls.systemWorker`). history가 frontend를 부를 때도 같은 인증서를 씀
  - frontend의 `clientCaFiles`에 internode CA를 더하는 안은 쓰지 않음. frontend가 믿는 CA가 둘이 되고, 서비스 사이의 인증서가 frontend에도 통함
  - CN `temporal-worker`는 역할 `system`([권한](#권한))
- 멤버십 포트는 Temporal의 기본값이 평문. 동적 설정 `system.enableRingpopTLS`로 켬. 시작할 때만 읽고, 켠 파드와 끈 파드는 서로 접속하지 못함. 평문으로 이미 떠 있는 클러스터에 적용할 때는 서버를 모두 멈춘 뒤 띄워야 함
- 쿠버네티스와 Compose가 같은 설정을 씀. 다른 것은 발급하는 쪽뿐

### 서버 설정 파일을 바꾸는 입력 거부

차트는 `TEMPORAL_SERVER_CONFIG_FILE_PATH`로 설정 파일 틀을 가리킴. 값 파일이 이 경로나 파일을 바꾸면 [위 mTLS 설정](#mtls)의 스키마 규칙을 거치지 않아 `values.schema.json`이 아래 입력을 거부.

| 입력 | 규칙 | 거부하는 까닭 |
|---|---|---|
| `temporal.server.additionalEnv`, `temporal.server.{frontend,history,matching,worker}.additionalEnv`, `temporal.admintools.additionalEnv` | 허용 목록. 지금 필요한 이름이 없어 빈 배열만(`maxItems: 0`) | 같은 이름을 뒤에 적으면 뒤의 값이 적용됨. 진입점과 로더가 읽는 변수도 있어 허용 목록으로 둠 |
| `temporal.{server,admintools}.additionalEnvSecretName`, `additionalEnvConfigMapName` | 빈 문자열만 | Secret과 ConfigMap의 값은 스키마가 볼 수 없음 |
| `temporal.server.additionalVolumeMounts` | 차트가 적은 `postgres-ca`, `worker-tls` 마운트와 똑같은 항목만 | 설정 파일 위에 다른 파일을 올릴 수 있음 |
| `temporal.admintools.additionalVolumeMounts` | 차트가 적은 `postgres-ca` 마운트와 똑같은 항목만 | 같음 |
| `temporal.server.additionalVolumes` | 이름이 `postgres-ca`, `worker-tls`인 볼륨만 | 차트가 만든 볼륨과 같은 이름을 적으면 설정 파일 마운트가 가리키는 내용이 바뀔 수 있음 |
| `temporal.admintools.additionalVolumes` | 이름이 `postgres-ca`인 볼륨만. 스키마 Job도 이 값을 씀 | 같음 |
| `temporal.server.tls.{internode,frontend}.mountPath` | `const: /etc/temporal/tls/<구간>` | 인증서 Secret을 설정 파일 자리에 올릴 수 있음 |
| `temporal` 아래 모든 문자열 값과 객체의 키 | 줄바꿈 문자(CR, LF, U+0085, U+2028, U+2029) 거부 | 하위 차트가 여러 값을 따옴표 없이 넣어 줄바꿈 뒤에 `env`나 `envFrom`을 이어 붙일 수 있음 |
| `temporal.extraObjects`, `langfuse.extraManifests`, `clickhouse-operator.extraManifests`, `opensearch.extraObjects`, `otel-collector.extraManifests` | 빈 배열만 | 같은 이름의 ConfigMap을 더하면 설정 파일이 바뀜 |
| `temporal.server.frontend.service.annotations`, `temporal.web.service.annotations` | 빈 객체만(`maxProperties: 0`) | 하위 차트가 템플릿으로 실행해 렌더링 중인 값을 바꿀 수 있음. 스키마 검사는 렌더링 전에 끝남 |
| `langfuse`, `clickhouse-operator` 아래 모든 문자열 값과 객체의 키 | 템플릿 문법(`{{`)은 차트 기본값과 같은 문자열만 | 이 차트들은 Temporal보다 먼저 `tpl`을 실행하고 `.Release`는 모든 하위 차트가 함께 씀 |

- 환경 변수가 필요한 작업은 그 자리의 `maxItems: 0`을 `items`의 `name` `enum`으로 바꾸고 `valueFrom`은 계속 거부. 마운트나 볼륨이 필요한 작업은 그 항목만 허용 목록에 더함
- 1.33.0 서버 이미지는 `TEMPORAL_SERVER_CONFIG_FILE_PATH`가 가리키는 파일을 읽는 것을 Docker로 확인. 같은 이름이 두 번 있을 때 뒤의 값이 적용되는지는 쿠버네티스에서 돌려 보지 못함
- `additionalInitContainers`는 다른 컨테이너를 더할 뿐 서버 컨테이너의 환경 변수와 마운트를 바꾸지 못해 그대로 둠
- 하위 차트 버전을 올려 템플릿이 든 기본값이 바뀌면 렌더링이 실패함. `definitions.noTemplate`의 `enum`을 새 기본값에 맞춤
- Service annotation이 필요한 작업은 `maxProperties: 0`을 키의 허용 목록으로 바꾸고 값의 `{{`는 계속 거부
- Compose의 서버 환경 변수와 마운트는 `compose` 파일에 고정돼 있고 값 파일 입력이 없음

### 인증서 교체

| | 쿠버네티스 | Compose |
|---|---|---|
| 발급 | cert-manager가 만료 30일 전에 | `certs.sh issue`가 남은 기간 30일 미만인 것을. 서버의 cron이나 systemd 타이머로 하루 한 번 root가 실행. 명령은 아래 |
| 서버가 보는 파일 | kubelet이 Secret 볼륨을 갱신. 1분 남짓 | 같은 파일에 덮어써 바로 보임 |
| 서버 | 5분마다 다시 읽음(`refreshInterval`) | 같음 |

Compose의 갱신 명령은 CA에 따라 다름

| CA | 명령 |
|---|---|
| 자체 서명 | `compose/tls/certs.sh issue <디렉터리>` |
| 사내 CA | `compose/tls/certs.sh issue <디렉터리> <CA 인증서> <CA 키>` |

- 사내 CA로 발급한 디렉터리에는 `ca.key`가 없음. 인자 없이 부르면 다시 발급할 것이 없어도 종료 코드 1이고 파일은 그대로

- 새 접속부터 새 인증서를 쓰고 이미 맺은 접속은 끊지 않음. 서버를 다시 시작하지 않음
- 파일을 바꾸는 도중에 읽어 키와 인증서가 어긋나면 쓰던 것을 그대로 쓰고 다음 간격에 다시 읽음
- `refreshInterval`이 없으면 서버는 시작할 때 읽은 인증서를 만료될 때까지 씀. 스키마가 빈 값과 `0`을 거부함
- Web UI는 접속할 때마다 인증서 파일을 확인함(ui 2.61.0 소스 확인)
- 디스패처와 워커는 접속할 때마다 파일을 읽어야 함. Go의 `tls.Config`에 `Certificates` 대신 `GetClientCertificate`를 씀. 시작할 때 한 번만 읽으면 맺은 접속은 이어지지만 만료 뒤의 재접속이 실패함
- 서버가 접속하는 쪽으로 쓰는 CA 목록은 시작할 때만 읽음(server 1.33.0 소스 확인). 키가 다른 CA로 바꾸면 재시작이 필요하고, 옛 CA와 새 CA를 함께 믿는 기간을 두는 구성은 없어 그동안 접속이 끊김

| CA | 쿠버네티스 | Compose |
|---|---|---|
| 공통 | 발급자가 정함 | 새 CA와 키를 주고 `certs.sh issue`. internode 인증서는 그대로 |
| internode 전용 | cert-manager가 만료 180일 전에 같은 키로 갱신. 옛 CA를 읽어 둔 서버도 새 CA가 서명한 인증서를 검증하므로 접속이 이어짐. 180일 안에 서버를 한 번 다시 띄움([경보](#internode-ca를-갱신한-뒤의-재시작-경보)) | 만료(5년) 전에 `temporal-internode-ca.crt`와 `.key`를 지우고 위 갱신 명령, `temporal` 재시작 |

### 만료 경보

| 경보 | 조건 | 등급 | 대상 |
|---|---|---|---|
| `TemporalCertificateExpiresWithin14Days` | 서버가 읽어 둔 인증서나 CA의 만료까지 14일 미만, 1시간 | 티켓 | 둘 다 |
| `TemporalCertificateExpired` | 만료된 것이 있음, 1분 | 호출 | 둘 다 |
| `TemporalCertificateMetricsMissing` | 만료 지표 없음, 15분 | 티켓 | 둘 다 |
| `CertificateExpiresWithin14Days` | cert-manager가 아는 모든 인증서와 internode 전용 CA, 1시간 | 티켓 | 쿠버네티스. Compose의 같은 이름은 [Temporal 밖의 인증서](tls.md#만료-경보) |

- 앞의 셋은 서버의 지표 `certificates_expiring`, `certificates_expired`를 봄. 서버는 internode, frontend, worker 인증서와 두 CA를 셈. 발급은 됐는데 서버가 읽지 못한 경우도 걸림. 규칙은 `alerts/temporal-tls.yaml`, 받은 뒤의 절차는 [런북](../runbooks/temporal/certificate-expiry.md)
- 클라이언트 인증서는 서버의 지표에 없음. 쿠버네티스는 네 번째 규칙이 봄. Compose는 `certs.sh issue`가 서버 인증서와 함께 발급하므로 그 실행이 멈추면 앞의 셋이 울림
- cert-manager는 네임스페이스 `cert-manager`에 같은 이름으로 설치한 것을 읽음(`charts/cert-manager-values.yaml`)

### internode CA를 갱신한 뒤의 재시작 경보

서버는 접속하는 쪽으로 쓰는 CA를 시작할 때만 읽음. 만료 지표는 파일에서 다시 읽은 CA를 세므로 옛 CA를 쥔 서버를 알리지 못함. CA가 나온 시각과 서버가 시작한 시각을 비교함.

| 경보 | 조건 | 등급 | 대상 |
|---|---|---|---|
| `TemporalServerStartedBeforeInternodeCA` | 지금의 internode CA가 나오기 전에 시작한 서버, 1시간 | 티켓 | 둘 다 |
| `TemporalInternodeCARestartMetricsMissing` | CA의 갱신 시각이나 서버의 시작 시각 없음(서버 하나만 빠진 것 포함), 15분 | 티켓 | 둘 다 |

| 지표 | 쿠버네티스 | Compose |
|---|---|---|
| `bot_temporal_internode_ca_not_before_seconds` | cert-manager의 `certmanager_certificate_not_before_timestamp_seconds`(`temporal-internode-ca`) | `certs.sh issue`가 쓰는 `<디렉터리>/temporal-internode-ca.prom`. node-exporter가 읽음 |
| `bot_temporal_server_start_time_seconds` | kubelet `/metrics/resource`의 `container_start_time_seconds`(서버 컨테이너) | `temporal` 컨테이너가 시작할 때 볼륨 `temporal-start`에 쓰는 파일. 소유자는 `secrets-owner`가 바꿈. node-exporter가 읽음 |

- 갱신하고 1시간 뒤에 울림. cert-manager가 만료 180일 전에 갱신하므로 다시 띄울 기간이 거의 그대로 남음. 미리 울려서 생기는 비용은 티켓 하나이고 늦으면 서비스 사이의 접속이 끊김. 1시간은 갱신과 같은 때의 배포를 넘기는 시간
- Compose는 CA를 손으로 바꾸고 키도 새것이라 남는 기간이 없음. 바꾼 직후 다시 띄우는 절차를 빠뜨리면 1시간 뒤에 울림
- 서버가 시작 시각 지표를 내지 않아(1.33.0에서 `/metrics`를 읽어 확인) 컨테이너 쪽에서 받음
- 절차는 [런북](../runbooks/temporal/certificate-expiry.md#temporalserverstartedbeforeinternodeca)

### 교체 측정

`tests/temporal-mtls.sh`로 잼(2026-12-25, [CI 실행](https://github.com/ai-workkit/bot-deploy/actions/runs/51764965799)). 1초마다 진행하는 워크플로 넷과 1초마다 새로 시작하는 워크플로를 돌리는 채로 internode, frontend, worker, 클라이언트 인증서를 모두 바꿈.

| 환경 | 잰 시간 | 가장 긴 공백 | 새 워크플로의 완료 사이 | 실패 | 서버 재시작 |
|---|---|---|---|---|---|
| kind, 서버 파드 12개, 첫 교체 | 67초 | 1.8초 | 2.5초 | 0 | 0 |
| 같음, 두 번째 교체. 직전에 internode 전용 CA를 갱신 | 72초 | 1.3초 | 1.4초 | 0 | 0 |
| Compose, 서버 1개 | 24초 | 1.1초 | 1.2초 | 0 | 0 |

- 다시 읽는 간격은 시험에서만 3초. 새 인증서를 읽기까지의 시간만 달라지고 읽은 뒤의 동작은 같음
- 교체 뒤 history, matching, worker 파드를 하나씩 지워도 새 파드가 새 인증서로 들어오고 워크플로가 이어짐
- kind의 Postgres는 CNPG가 아니라 파드 하나. 서버의 레플리카와 mTLS 설정은 사내 값 그대로

### 남는 위험

- 공통 CA가 다른 곳에 같은 CN을 서명하면 그 주체의 권한을 얻음. 사내 CA를 쓸 때 [권한](#권한) 표의 CN은 이 플랫폼에만 발급하게 해야 함
- internode 포트는 CA만 봄. `temporal-internode-tls`의 키나 전용 CA의 키를 읽은 쪽은 history와 matching에 직접 접속할 수 있음. CA 키는 쿠버네티스에서는 네임스페이스의 Secret `temporal-internode-ca`, Compose에서는 인증서 디렉터리의 `temporal-internode-ca.key`에 있음
- cert-manager가 internode 전용 CA를 갱신한 뒤 180일 동안 서버를 한 번도 다시 띄우지 않으면 서비스 사이의 새 접속이 실패함. [재시작 경보](#internode-ca를-갱신한-뒤의-재시작-경보)는 알리기만 하고 다시 띄우는 것은 사람이 함
- Codec Server는 frontend에 접속하지 않아 인증서를 만들지 않음([bot-runtime의 구현](https://github.com/ai-workkit/bot-runtime/blob/main/cmd/codec-server/main.go) 확인). 접속이 생기면 `tls.certificates`에 더함

## 권한

이슈 #34. frontend가 클라이언트 인증서의 CN으로 역할을 정하고, 아래 표에 없는 요청은 모두 거부함. 결정과 이유는 [계약](tasks/dp-tp-authz.md), 코드는 `temporal-server/authz`.

- 표는 서버 이미지 안에 있음. 바꾸려면 코드, 이 절, 이미지를 한 PR에서 고침. 코드와 이 절이 다르면 `TestPolicyMatchesDocument`가 실패함
- 권한 검사를 끄거나 다른 것으로 바꾸는 설정(`TEMPORAL_ALLOW_NO_AUTH`, `global.authorization`, `internal-frontend`, frontend의 클라이언트 인증 해제)이 있으면 서버가 시작하지 않음. 값 파일로 주면 렌더링에서 먼저 거부함
- 재시작 없이 검사를 비껴가게 하는 동적 설정 네 개는 파일에 적어도 서버가 기본값을 씀([목록](tasks/dp-tp-authz.md#동적-설정))

### 주체

| CN | 역할 | 네임스페이스 | 쓰는 곳 |
|---|---|---|---|
| `bot-dispatcher` | `dispatcher` | `bot-runtime` | 디스패처. 실행 시작, 취소, 스케줄 |
| `bot-worker` | `worker` | `bot-runtime` | 워커와 발행기. 작업 폴링과 응답 |
| `temporal-web` | `operator` | 모두 | Web UI. 조회와 종료 |
| `temporal-frontend` | `admin` | 모두 | admin-tools 파드, 네임스페이스 작업, 런북의 CLI |
| `temporal-worker` | `system` | 모두 | 서버 자신의 시스템 워커 |

- Codec Server는 frontend에 접속하지 않아 주체가 없음
- 주체를 더하는 순서는 [계약](tasks/dp-tp-authz.md#주체를-더할-때). 서버를 먼저, 새 서비스를 나중에 배포함

### 역할별 API

앞에 서비스를 적지 않은 이름은 `temporal.api.workflowservice.v1.WorkflowService`의 메서드.

#### 공통

아는 주체 모두에게 허용

- 상태와 버전: `/grpc.health.v1.Health/Check`, `GetSystemInfo`

#### dispatcher

- 실행: `StartWorkflowExecution`, `RequestCancelWorkflowExecution`, `ListWorkflowExecutions`, `GetWorkflowExecutionHistory`, `DescribeWorkflowExecution`
- 스케줄: `CreateSchedule`, `DescribeSchedule`, `UpdateSchedule`, `ListSchedules`, `DeleteSchedule`
- 큐 `dispatcher`의 활동 워커: `DescribeNamespace`, `PollActivityTaskQueue`, `RecordActivityTaskHeartbeat`, `RespondActivityTaskCompleted`, `RespondActivityTaskFailed`, `RespondActivityTaskCanceled`, `RecordWorkerHeartbeat`, `ShutdownWorker`

#### worker

- 워크플로 작업: `PollWorkflowTaskQueue`, `RespondWorkflowTaskCompleted`, `RespondWorkflowTaskFailed`, `RespondQueryTaskCompleted`, `ResetStickyTaskQueue`, `GetWorkflowExecutionHistory`
- 활동 작업: `PollActivityTaskQueue`, `RecordActivityTaskHeartbeat`, `RespondActivityTaskCompleted`, `RespondActivityTaskFailed`, `RespondActivityTaskCanceled`
- 워커 상태: `DescribeNamespace`, `RecordWorkerHeartbeat`, `ShutdownWorker`
- 없는 것: 시작, 종료, 취소, 신호, 조회 목록, 작업 토큰 없이 응답하는 `*ById`

#### operator

- 종료와 취소: `TerminateWorkflowExecution`, `RequestCancelWorkflowExecution`
- 실행 조회: `DescribeWorkflowExecution`, `GetWorkflowExecutionHistory`, `GetWorkflowExecutionHistoryReverse`, `ListWorkflowExecutions`, `ListOpenWorkflowExecutions`, `ListClosedWorkflowExecutions`, `ListArchivedWorkflowExecutions`, `ScanWorkflowExecutions`, `CountWorkflowExecutions`, `QueryWorkflow`, `PollWorkflowExecutionUpdate`, `PollWorkflowExecutionTimeSkipping`
- 활동과 Nexus 작업 조회: `CountActivityExecutions`, `DescribeActivityExecution`, `ListActivityExecutions`, `PollActivityExecution`, `CountNexusOperationExecutions`, `DescribeNexusOperationExecution`, `ListNexusOperationExecutions`, `PollNexusOperationExecution`
- 스케줄과 일괄 작업 조회: `DescribeSchedule`, `ListSchedules`, `CountSchedules`, `ListScheduleMatchingTimes`, `DescribeBatchOperation`, `ListBatchOperations`
- 큐와 워커 조회: `DescribeTaskQueue`, `ListTaskQueuePartitions`, `ListWorkers`, `CountWorkers`, `DescribeWorker`, `FetchWorkerConfig`, `GetWorkerBuildIdCompatibility`, `GetWorkerVersioningRules`, `GetWorkerTaskReachability`, `DescribeDeployment`, `ListDeployments`, `GetDeploymentReachability`, `GetCurrentDeployment`, `DescribeWorkerDeployment`, `DescribeWorkerDeploymentVersion`, `ListWorkerDeployments`
- 클러스터 조회: `DescribeNamespace`, `ListNamespaces`, `GetClusterInfo`, `GetSearchAttributes`, `DescribeWorkflowRule`, `ListWorkflowRules`
- OperatorService: `ListSearchAttributes`, `ListClusters`, `ListNexusEndpoints`, `GetNexusEndpoint`
- 없는 것: 시작, 신호, 리셋, 삭제, 일괄 작업, 스케줄 변경. UI의 해당 버튼은 권한 오류를 냄

#### admin

`operator`의 전부와 아래

- 네임스페이스: `RegisterNamespace`, `UpdateNamespace`
- 실행 복구: `SignalWorkflowExecution`, `ResetWorkflowExecution`, `DeleteWorkflowExecution`, `StartBatchOperation`, `StopBatchOperation`, `PauseWorkflowExecution`, `UnpauseWorkflowExecution`, `UpdateWorkflowExecutionOptions`, `PauseActivity`, `UnpauseActivity`, `ResetActivity`, `UpdateActivityOptions`
- 스케줄: `PatchSchedule`, `UpdateSchedule`, `DeleteSchedule`
- 워커 배치 버전: `SetWorkerDeploymentCurrentVersion`, `SetWorkerDeploymentRampingVersion`, `DeleteWorkerDeployment`, `DeleteWorkerDeploymentVersion`
- 큐: `UpdateTaskQueueConfig`
- OperatorService: `DeleteNamespace`, `AddSearchAttributes`, `RemoveSearchAttributes`
- 없는 것: AdminService 전부. `tdbg`가 필요해지면 그 메서드를 표에 더하는 PR을 만듦

#### system

frontend의 API 전부. 이 역할만 부를 수 있는 API의 이름은 `temporal-server/authz/testdata/system-only.txt`에 있음. 서버를 올려 새 API가 생기면 이 파일이나 위 목록에 넣기 전까지 `TestEveryAPIIsClassified`가 실패함

### 종료를 일으키는 옵션

종료 API가 없는 `dispatcher`와 `worker`는 다른 실행을 종료하는 옵션도 쓸 수 없음. 아래 값이 든 요청은 통째로 거부함.

| 요청 | 거부하는 값 |
|---|---|
| 실행 시작 | `workflow_id_reuse_policy = TERMINATE_IF_RUNNING`, `workflow_id_conflict_policy = TERMINATE_EXISTING` |
| 스케줄 생성과 변경 | `overlap_policy = TERMINATE_OTHER`, 시작할 실행의 `workflow_id_reuse_policy = TERMINATE_IF_RUNNING` |
| 워크플로 작업 완료 | 자식 워크플로의 `workflow_id_reuse_policy = TERMINATE_IF_RUNNING` |

- 워크플로 코드가 이 옵션을 쓰면 그 작업의 응답이 거부되고 부모 실행은 재시도를 되풀이함. 코드를 고쳐 배포해야 풀림
- 부모가 끝날 때 자기 자식을 종료하는 `parent_close_policy`는 막지 않음

### 서버 자신의 큐와 워크플로

스케줄은 서버 자신의 워크플로 `temporal-sys-scheduler:<스케줄 ID>`가 `bot-runtime`의 큐 `temporal-sys-per-ns-tq`에서 돌림. 이 워크플로에 보내는 `patch`, `update` 신호는 스케줄 변경과 같아, 막지 않으면 종료 권한 없이 돌던 실행을 종료할 수 있음. `temporal-sys-`로 시작하는 이름을 아래처럼 거부함.

| 보는 것 | 자리 | 거부하는 역할 | 이유 |
|---|---|---|---|
| 큐 이름. sticky 큐의 `normal_name`도 봄 | 폴링, 워커 종료와 하트비트, 실행 시작(완료 콜백 포함), 스케줄 생성과 변경, 워크플로 작업 완료의 활동·자식·이어하기 명령과 sticky 속성, 조회 작업의 토큰 | `system`이 아닌 모두 | `internal_task_queue` |
| 대상 워크플로 ID | 실행 시작과 취소, 기록과 상태 조회, `ResetStickyTaskQueue`, 스케줄이 시작할 실행, 워크플로 작업 완료의 신호·취소·자식 시작 명령, 작업 토큰 | `dispatcher`, `worker` | `internal_workflow` |

- 작업 토큰은 서명이 없어 부르는 쪽이 만들 수 있음. 안에 적힌 워크플로 ID를 봄
- 기록 조회를 막는 이유는 시스템 워커의 sticky 큐 이름. 서버는 그 이름만 맞으면 `normal_name`이 달라도 스케줄의 작업을 줌
- Nexus 엔드포인트 `__temporal_system`을 부르는 명령은 거부함. 서버가 대신 신호를 보내는 기능이고 대상이 직렬화된 입력 안에 있음. 서버의 기본 설정에서는 꺼져 있음
- 요청이나 토큰을 읽지 못하면 `internal_workflow`로 거부함
- 봇 워크플로 사이의 신호와 취소, 디스패처의 스케줄 API는 그대로 됨

### 거부 기록

- 부르는 쪽은 `PermissionDenied`와 `Request unauthorized.`만 받음. 스트림 요청은 서버 1.33.0이 코드를 바꾸지 않아 `Unknown`에 같은 문구. 이유는 서버에만 남음
- 지표 `authz_denied_requests`: 라벨 `role`, `reason`. 이유는 `unknown_subject`, `unknown_api`, `api_not_allowed`, `namespace_not_allowed`, `terminate_policy`, `internal_task_queue`, `internal_workflow`
- 로그: Warn `Temporal API 요청 거부`에 `subject`, `role`, `api`, `namespace`, `reason`. 요청 본문은 남기지 않음. 초당 10줄까지이고 넘친 거부도 지표에는 들어감
- 경보 `TemporalRequestDenied`가 한 건이라도 울림. 볼 곳은 [절차](../runbooks/temporal/alerts.md#temporalrequestdenied)

### 서버 이미지

- 태그는 `<Temporal 버전>-<temporal-server/의 트리 해시 앞 12자>`. 브랜치에 push하면 `.github/workflows/temporal-server-image.yml`이 발행하고 실행 요약에 다이제스트를 남김. 다음 커밋에서 `versions.yaml`, `charts/bot-platform/values.yaml`, `compose/data.yaml`에 적음
- 배포가 믿는 것은 다이제스트. `tests/temporal-authz.sh`가 이미지 안의 실행 파일을 소스에서 다시 빌드한 것과 비교함
- 패키지를 공개로 바꾸기 전에는 `docker login ghcr.io`를 한 곳에서만 받을 수 있음. 사내 클러스터에는 그 뒤에 배포함

### 권한의 남는 위험

- `temporal-frontend` 인증서는 서버 인증서와 `admin` 주체를 겸함. frontend 파드의 키가 새면 `admin` 권한도 샘
- `temporal-worker` 인증서는 `system` 권한. 서버 파드와 시험용 스택 밖에 두지 않음
- 워커는 워크플로 명령으로 같은 네임스페이스의 다른 봇 실행에 취소와 신호를 보낼 수 있음. 스케줄 워크플로로 가는 신호는 [거부함](#서버-자신의-큐와-워크플로). 허용하면 스케줄이 돌리던 실행의 종료로 이어짐
- 봇의 큐는 나누지 않음. 워커 인증서로 `bot-runtime`에 있는 봇의 큐를 모두 폴링하고, 다른 봇 실행의 작업 토큰을 만들어 응답할 수 있음
- 시스템 워커의 sticky 큐는 이름이 `<호스트>:<UUID>`라 이름으로 가리지 못함. 그 이름을 아는 워커는 스케줄의 작업을 가져가 늦출 수 있음. 가져간 작업에 응답하는 것은 거부됨. 이름이 적힌 스케줄의 기록은 볼 수 없지만, `admin`이 만든 일괄 작업은 워크플로 ID가 `temporal-sys-`로 시작하지 않아 그 ID를 알면 기록에서 읽을 수 있음

## Web UI

사내 SSO를 아직 붙이지 않아 바깥에서 들어오는 길을 모두 닫음.

- 쿠버네티스는 `web.ingress.enabled: true`와 `ClusterIP` 밖의 Service를 스키마가 거부하고 NetworkPolicy도 UI의 8080을 열지 않음. Compose는 포트를 내지 않고 프록시 경로도 없음
- 볼 일이 있으면 `kubectl port-forward`를 씀. 클러스터 권한이 있는 사람만 가능함
- SSO를 붙이려면 필요한 것
  - UI에서 IdP로 나가는 경로. UI는 시작할 때 IdP의 설정을 읽지 못하면 종료하므로 경로보다 먼저 켤 수 없음(ui 2.61.0 소스 확인)
  - 사람이 쓰는 화면의 인바운드 경로. 지금 있는 것은 웹훅 전용([웹훅 인바운드](ingress.md))
  - 사람별 권한. 지금은 UI에 닿는 사람이 모두 `temporal-web`의 역할 `operator`를 씀([권한](#권한))

### UI의 호스트 검증을 끄는 입력 거부

UI 이미지(2.61.0)는 환경 변수를 설정 파일 틀 `config/docker.yaml`에 따옴표 없이 넣은 뒤 읽음. 차트가 넣은 `TEMPORAL_TLS_ENABLE_HOST_VERIFICATION=true`를 값 파일이 바꾸지 못하게 스키마가 `temporal.web`의 아래 입력을 거부.

| 입력 | 규칙 | 거부하는 까닭 |
|---|---|---|
| `additionalEnv[].name` | 허용 목록. 지금 필요한 이름이 없어 빈 배열만(`maxItems: 0`) | 같은 이름을 뒤에 적으면 뒤의 값이 적용됨. 진입점과 로더가 읽는 변수도 있어 이름을 하나씩 막지 않음 |
| `additionalEnv[].value` | 줄바꿈 문자(CR, LF, U+0085, U+2028, U+2029) 거부 | TLS와 무관한 이름의 값에 `---`를 넣으면 뒤의 `tls` 절이 무시됨 |
| `additionalEnv[]` | `name`과 `value`만. `valueFrom` 거부 | Secret과 ConfigMap의 값은 스키마가 볼 수 없음 |
| `additionalEnvSecretName`, `additionalEnvConfigMapName` | 빈 문자열만 | 같음. 차트가 적지 않은 `TEMPORAL_TLS_*`도 들어옴 |
| `additionalVolumeMounts` | 빈 배열만 | 설정 파일 틀을 다른 파일로 바꿀 수 있음 |
| `tls.mountPath` | `const: /etc/temporal/tls` | 인증서 Secret을 설정 디렉터리에 올릴 수 있고, 값이 `TEMPORAL_TLS_CA` 등에도 들어감 |
| `tls.serverName`, `temporalAddress` | 호스트 이름과 `호스트:포트` 형식 | 설정 파일 틀에 들어가는 값. `temporalAddress`는 매니페스트에도 따옴표 없이 들어감 |

- 같은 이름의 중복과 줄바꿈 값은 이미지를 Docker로 띄워 확인. SAN이 다른 서버 인증서를 쓰면 기본값은 악수를 거부하고, 위 입력은 받아들임. 쿠버네티스에서는 돌려 보지 못함
- 환경 변수가 필요한 작업은 `maxItems: 0`을 지우고 그 이름만 `additionalEnv[].name`의 `enum`에 올림. 줄바꿈 값과 `valueFrom` 거부는 유지
- UI에 비밀값을 넘겨야 하는 SSO 작업은 `valueFrom`을 필요한 이름에만 여는 규칙을 함께 정해야 함
- Compose의 UI 환경 변수는 `compose/data.yaml`에 고정돼 있고 값 파일 입력이 없음

## 지표와 경보

수집, 평가, 알림은 [Postgres와 같은 Prometheus와 Alertmanager](postgres.md#모니터링과-경보)를 씀. 이슈 #36.

| 경보 | 조건 | 등급 | 규칙 |
|---|---|---|---|
| 서비스 지표 없음 | frontend, history, matching, worker 가운데 하나라도 5분 동안 지표를 내지 않음 | 호출 | `TemporalServiceMissing` |
| frontend 오류율 | 5분 요청의 5%를 넘고 5건 이상인 상태가 5분 | 호출 | `TemporalFrontendErrorsHigh` |
| 워크플로 작업을 받는 워커 없음 | 작업이 남은 큐에 5분 동안 묻는 워커가 없는 상태가 5분 | 호출 | `TemporalWorkflowTasksNotPolled` |
| 활동 작업을 받는 워커 없음 | 같음. 긴 활동이 동시 실행 자리를 모두 채운 워커도 묻지 않아 등급을 낮춤 | 티켓 | `TemporalActivityTasksNotPolled` |
| 큐 백로그 | 워커가 묻는데도 가장 오래된 작업이 5분을 넘긴 상태가 5분 | 티켓 | `TemporalTaskQueueBacklogOld` |
| persistence 지연 | 저장소별 p99 100ms 초과 10분. [ADR-0005](../decisions/0005-temporal-자체-운영.md)의 문턱 | 티켓 | `TemporalPersistenceLatencyHigh` |
| shard 잠금 대기 | 메모리 잠금이나 DB 쓰기 차례 대기의 p95 5ms 초과 15분. [shard 수를 고르는 기준](../measurements/temporal-shards.md)과 같음 | 티켓 | `TemporalShardWaitHigh` |
| 권한 없는 요청 | 5분 안에 거부가 한 건이라도 있음 | 티켓 | `TemporalRequestDenied` |
| 워크플로 실패율 | 큐별로 최근 1시간에 끝난 실행의 20%를 넘고 3건 이상 실패(시간 초과 포함) | 티켓 | `TemporalWorkflowFailuresHigh` |

- ADR-0005에서 온 두 기준 말고는 시작값. 첫 달 운영 기록으로 고침
- 규칙은 `alerts/temporal.yaml`, 테스트는 `alerts/tests/temporal_test.yaml`. 경보마다 울리는 경우와 울리지 않는 경우를 봄
- frontend 오류에는 서버 잘못만 들어감. 잘못된 요청, 권한 거부, 네임스페이스별 요청 상한은 빠짐(서버 1.33.0 소스 확인)
- 실패율은 Prometheus의 `increase`로 세므로 워크플로 종류마다 첫 실패 한 건은 빠질 수 있음

### 큐와 봇 그룹

- 봇이 쓰는 큐의 이름이 곧 봇 그룹 이름: `core`, `agent`, `domain-<팀>`, `external-<봇>`([bot-runtime의 규칙](https://github.com/ai-workkit/bot-runtime/blob/main/docs/design/tasks/rt-queues.md#이름-규칙)). 이 큐의 기록 규칙에는 라벨 `bot_group`이 붙고 경보 문구와 대시보드가 이 이름을 씀. `dispatcher`, `record`와 Temporal 내부 큐는 `taskqueue`만 있음
- 서버는 기본 설정에서 라벨 값의 `-`를 `_`로 바꿈. `domain-docs-team`이 `domain_docs_team`이 되므로 `metrics.prometheus.sanitizeOptions`로 `-`를 그대로 두게 함. 값은 `values.yaml`과 `compose/data.yaml`이 같음
- 서버는 5분 동안 쓰지 않은 큐를 메모리에서 내리고 백로그 지표를 0으로 냄(서버 1.33.0 소스와 실행으로 확인). 워커가 없는 큐는 작업이 남아 있어도 0이 되므로 기록 규칙 `temporal:task_queue:unpolled_backlog`가 마지막 값을 워커가 다시 물을 때까지 이어 감
  - 내려간 파티션의 작업은 빠지므로 경보의 건수는 「이상」으로 읽음
  - 남은 실행을 모두 취소하고 큐를 없앴으면 서버가 마지막으로 값을 낸 때부터 24시간 뒤에 풀림. 그 전에는 Alertmanager에서 silence를 둠
  - 큐가 내려간 뒤 Prometheus가 3분 넘게 멈추면 이어 가던 값을 잃음. 다음 작업이 들어오면 다시 잡음
- 워커는 자기가 처리한 워크플로의 활동을 자리가 있으면 큐를 거치지 않고 바로 실행함(SDK 기본값). 이 활동은 서버의 백로그와 스케줄 대기에 남지 않고 SDK 지표에만 남음
- 워커 버전마다 따로 봄. 새 버전이 받고 있어도 이전 버전에 묶인 실행이 남으면 울림. 라벨 `worker_version`은 `<배포 이름>_<빌드 id>`
- 새 버전을 띄우고 현재 버전으로 정하지 않으면 워커는 묻지만 작업을 받지 못함. 큐 백로그 경보로 드러남

### 지표 수집

| | 쿠버네티스 | Compose |
|---|---|---|
| 서버 | 라벨 `app.kubernetes.io/name: temporal`인 파드의 9090 | `temporal-metrics` 네트워크의 `bot-platform-temporal-frontend:9090` |
| 워커의 SDK | 라벨 `bot-platform/metrics: temporal-sdk`인 파드의 9090 | 같은 네트워크에서 별칭 `temporal-sdk`를 쓰는 컨테이너의 9090 |

- 규칙이 읽는 지표만 저장함. 서버 하나가 큐 몇 개로도 시계열 약 1만 9천 개를 내고 큐마다 늘어남. 새 지표를 규칙에 쓰면 두 수집 설정의 목록에도 더함. 빠지면 `tests/temporal-monitor.sh static`이 실패함
- `temporal-sdk` 수집은 Go의 GC 지표 셋도 남김. 규칙이 읽지 않고 [bot-runtime ADR-0001](https://github.com/ai-workkit/bot-runtime/blob/main/docs/decisions/0001-언어-선택.md)의 「다시 볼 조건」을 판정할 때 봄. 이름표가 없고 프로세스 하나에 시계열 10개. 관문은 이 수집에 들지 않음
- `temporal-metrics`를 `monitor`와 나눈 이유: 워커는 신뢰할 수 없는 입력을 읽는데 `monitor`에는 인증 없는 Alertmanager와 Postgres exporter가 있음. Prometheus는 두 네트워크에 모두 붙음
- Prometheus의 조회 API는 인증이 없어 워커가 닿지 못하게 막음. 닿으면 Postgres 지표를 읽고 무거운 조회로 경보를 멈출 수 있음
  - Compose는 `--web.listen-address=127.0.0.1:9090`으로 컨테이너 안에서 오는 접속만 받음
  - 쿠버네티스는 NetworkPolicy가 Prometheus에서 워커로 가는 방향만 열고 Prometheus로 들어오는 접속은 모두 막음
- 사람은 Prometheus 컨테이너 안에서 `promtool`로 조회함. 쿠버네티스에서 화면이 필요하면 `kubectl port-forward`를 씀

  ```sh
  docker compose --env-file env/company.env --env-file env/company.private.env -f compose/compose.yaml \
    exec prometheus promtool query instant http://127.0.0.1:9090 'up{job="temporal"}'
  kubectl -n bot-platform exec prometheus-0 -- promtool query instant http://127.0.0.1:9090 'up{job="temporal"}'
  ```

- 대기 데이터센터에는 Temporal이 없어 규칙과 수집 설정을 두지 않음. 서버 2대 구성의 대기 서버에서는 `temporal-pg`가 대기인 동안 지표 없음 경보를 내지 않음

### 워커가 맞출 것

bot-runtime의 디스패처, 워커, 게시기는 1~3을 맞춰 지표를 냄. 이 저장소가 아직 그 서비스를 띄우지 않아 SDK 패널은 비어 있음. 서비스를 더하는 PR이 4를 맞춤.

1. `client.Options.MetricsHandler`에 `go.temporal.io/sdk/contrib/tally`의 핸들러를 넣고 `0.0.0.0:9090/metrics`에 냄
2. 이름은 `NewPrometheusNamingScope`로 맞춤(`_total`, `_seconds`)
3. SDK의 `PrometheusSanitizeOptions`에서 값에 `-`를 허용함. 그대로 쓰면 큐 이름이 서버 지표와 달라짐
4. 쿠버네티스는 위 라벨과 `containerPort: 9090`, Compose는 `networks`에 `temporal-metrics: {aliases: [temporal-sdk]}`

예시는 `tests/fixtures/temporal/monitor/main.go`의 `metricsHandler`. CI가 이 워커의 지표를 실제로 수집함.

### 대시보드

`dashboards/temporal/temporal.json`. 봇 그룹과 네임스페이스로 골라 백로그, 가장 오래 기다린 작업, 스케줄 대기, 활동 실패, 실패율을 봄. 이 저장소는 Grafana를 띄우지 않음. 쿠버네티스에서는 ConfigMap `bot-platform-temporal-dashboard`에 `grafana_dashboard: "1"` 라벨을 붙여 두고, 다른 곳에서는 파일을 Grafana에 가져옴.

### 발화 기록

`tests/temporal-monitor.sh live`가 PR마다 CI의 Compose에서 경보를 울림. 위 넷은 2026-12-25의 [실행](https://github.com/ai-workkit/bot-deploy/actions/runs/51730398718), 아래 넷은 2026-12-31 로컬(맥의 Docker)에서 같은 스크립트로 함

| 경보 | 한 일 | 결과 |
|---|---|---|
| `TemporalWorkflowTasksNotPolled` | 워커 없는 `domain-docs-team` 큐에 실행 3개를 둠 | 큐에 넣고 7분 안에 울림. 큐가 내려가 백로그가 1로 줄어도 유지. 워커를 붙이고 2분 뒤 풀림 |
| `TemporalWorkflowFailuresHigh` | `core` 큐의 실행 셋 가운데 둘이 실패하거나 시간 초과 | 울림 |
| `TemporalFrontendErrorsHigh` | `temporal-pg`를 멈춤 | 7분 20초 뒤 울림 |
| `TemporalServiceMissing` | Temporal 서버를 멈춤 | 네 서비스 모두 5분 16초 안에 울림 |
| `TemporalActivityTasksNotPolled` | 워커 없는 `external-idle` 큐에 활동 3개를 둠 | 큐에 넣고 6분 45초 뒤 울림. 워커를 붙이면 풀림 |
| `TemporalTaskQueueBacklogOld` | 20초 걸리는 활동 60개를 한 번에 하나씩 받는 워커에 줌(`external-slow`) | 큐에 넣고 11분 45초 뒤 울림 |
| `TemporalPersistenceLatencyHigh` | `temporal-pg`의 커밋마다 0.1초를 더 기다리게 함(`commit_delay`) | p99가 100ms를 넘고 10분 뒤 울림 |
| `TemporalShardWaitHigh` | 같은 때 한 shard에 놓인 실행 넷을 쉬지 않고 다시 돌림 | p99가 100ms를 넘고 15분 34초 뒤 `wait="io"`로 울림 |

- 임계값과 이어져야 하는 시간은 운영과 같은 규칙 파일 그대로임
- shard 대기는 부하를 한 shard에 몰아야 울림. 실행 하나의 활동을 한꺼번에 끝내면 앞선 워크플로 잠금에서 줄을 서 DB 쓰기 차례의 대기는 p95 1ms에 머묾
- 느린 DB의 두 경보가 풀리는 시간은 재지 않음. 쉬지 않는 부하를 남긴 채 지연만 없애면 이 맥에서는 10분 뒤에도 풀리지 않음(p99 124~167ms)
- 호출 등급 경보의 절차는 [런북](../runbooks/temporal/alerts.md)

## 버전 올리기

이슈 #37. 절차와 릴리스 추적은 [업그레이드 런북](../runbooks/temporal-upgrade.md), Compose는 [Compose 업그레이드](../runbooks/compose-upgrade.md#temporal).

- 스키마 Job이 성공한 뒤 네 서비스를 하나씩 바꿈. 마이너를 건너뛰는 변경과 스키마 갱신 실패는 서버를 바꾸기 전에 멈춤
- 스크립트를 거치지 않은 이미지 변경은 `templates/temporal/image-guard.yaml`의 정책이 거부함. [Postgres](../runbooks/postgres-upgrade.md#이미지를-바꾸는-순서)와 같은 방식

### 이미지 정책

| 대상 | 받는 조건 | 이유 |
|---|---|---|
| 네 서비스와 `admintools`의 Deployment 수정 | 이미지가 그대로이거나, 주석 `bot-platform/temporal-image`가 새 이미지와 같음 | 주석은 스크립트가 백업, 버전 간격, 스키마를 확인한 뒤 이미지와 같은 요청으로 적음 |
| Temporal의 Job 만들기(스키마, 네임스페이스) | 이미지가 떠 있는 `admintools`와 같거나, 같은 주석이 있음 | Argo CD는 스키마 Job을 서버와 함께 시작함. 서버만 막으면 스키마가 확인 없이 먼저 올라감 |

- 첫 설치는 통과함. Deployment는 수정만 보고, Job은 비교할 `admintools`가 아직 없으면 받음
- 같은 이미지의 재배포, 설정과 레플리카 변경, 다시 띄우기는 이미지가 그대로라 통과함
- 되돌리기는 스크립트의 `rollback`으로 함. `kubectl rollout undo`나 전 커밋의 동기화는 거부될 수 있음
- Web UI는 상태가 없어 막지 않음
- 실수를 막는 장치이고 권한이 아님. Deployment를 고칠 수 있는 사람은 주석도 적을 수 있고, 지웠다가 다시 만들면 수정으로 보지 않음
- Compose에는 이런 거부 지점이 없음. 지키는 순서는 [Compose 업그레이드](../runbooks/compose-upgrade.md#temporal)

## 확인하지 못한 것

- 사내 클러스터의 노드 비우기와 노드 그룹 교체. 위 측정은 kind 한 대 안의 노드 넷
- [CI의 간헐 실패](#ci의-간헐-실패) 가운데 원인이 「모름」인 것. 실제 전환에서도 생기는지도 모름
- 실제 부하에서 연결 상한과 자원 요청이 맞는지
- 봇 워커의 SDK 지표. 위 확인은 테스트용 워커로 함
- 경보 임계값이 사내 부하에 맞는지, Grafana 화면
- 사내 SSO 로그인
