# OpenSearch

- 쓰는 곳 둘: Postgres [감사 로그](postgres.md#감사-로그)(`pg-audit-YYYY.MM`)와 ontology의 검색 색인(`ontology-search*`). Langfuse는 ClickHouse를 써서 OpenSearch에 닿지 않음
- 색인의 이름, 재색인, 색인기의 환경 변수는 ontology 저장소의 `docs/design/search.md`가 원본

| 조각 | 상태 |
|---|---|
| 온톨로지의 계정 둘, 한국어 형태소 분석을 더한 이미지의 정의와 발행 워크플로 | 있음 |
| 그 이미지로 바꾸기 | 없음. [발행](#이미지)한 다이제스트가 있어야 함 |
| 색인기와 API의 배치, 두 서비스에서 9200으로 가는 네트워크 경로 | 없음. 서비스를 더하는 PR의 일 |

## 하나를 함께 씀

온톨로지 것을 따로 띄우지 않음.

| 기준 | 함께 씀(채택) | 따로 띄움 |
|---|---|---|
| 구성요소 목록 | [ADR-0006](../decisions/0006-사내-로컬-동일-배포.md)의 목록 그대로 | 세 대상에 하나씩 늘어남 |
| 로컬 메모리 상한의 합 | 9,408MiB | 10,944MiB. VM 10GiB를 넘어 못 띄움 |
| Compose 서버 | 26.75GiB | 30.75GiB. 상한 36GiB 안 |
| 쿠버네티스 최소 사양 | 87.5 vCPU, 197GiB | 93.5 vCPU, 221GiB. 워커 한 대가 빠지면 94.5 vCPU만 남아 여유가 거의 없음 |
| 서로 닿지 못하게 하기 | 계정의 색인 권한 | 서버가 다름 |
| 장애 | 멈추면 둘 다 멈춤 | 하나씩 |

- 숫자는 [인프라 산정](infra-sizing.md)과 [Compose 계약](tasks/dp-compose.md)의 값에 지금 OpenSearch 한 벌(로컬 1,536MiB, Compose 서버 4GiB, 쿠버네티스 3 × 2/8)을 더한 것
- 함께 멈춰도 잃는 것이 적음. 감사 로그는 읽기를 멈췄다가 이어 보내고(노드의 로그가 회전되기 전까지), 검색은 Postgres의 정확 일치로 넘어갈 예정임
- 검색 색인의 크기: 객체 30만 개의 재색인이 힙 512MB에서 끝남(ontology의 측정). 로컬의 힙은 768MB
- 따로 띄울 때: 재색인하는 동안 감사 로그의 전송이 밀리거나 힙이 모자랄 때. 색인기와 API는 주소만 바꾸고 재색인하면 됨
- 검색을 고치려고 OpenSearch의 볼륨을 비우지 않음. 감사 기록이 함께 사라짐. 검색 색인만 지우고 재색인함

## 계정

| 계정 | Secret / 키 | 권한 |
|---|---|---|
| `admin` | `opensearch-admin` / `password` | 전부. 감사 로그의 수집과 아래 두 계정을 적는 일이 씀 |
| `ontology-indexer` | `opensearch-ontology-indexer` / `password` | `ontology-search*`의 별칭 보기, 색인 만들기와 지우기, 별칭 바꾸기, `_refresh`, 묶음 쓰기. 문서를 읽거나 찾지 못함 |
| `ontology-api` | `opensearch-ontology-api` / `password` | 별칭 `ontology-search`에서 찾기만 |

- 역할의 원본은 `charts/bot-platform/templates/opensearch/_ontology-indexer.json.tpl`과 `_ontology-api.json.tpl`. 쿠버네티스는 설치 훅 `opensearch-accounts`(설치하고 올릴 때마다), Compose는 같은 이름의 일회성 서비스(`up`마다)가 같은 스크립트로 적음. 비밀번호나 역할을 바꾸면 다시 올림
- 색인기에 읽기를 주지 않음. `search/opensearch`에서 찾기를 부르는 것은 API뿐이고 색인기가 읽는 것은 별칭의 목록임
- 찾는 쪽은 별칭 이름 하나만 적음. OpenSearch가 별칭이 가리키는 색인으로 풀어 줌. 만드는 중인 색인은 보이지 않음
- 계정의 이름을 `ontology-search*`에 맞게 짓지 않음. OpenSearch의 내장 역할 `own_index`는 사용자 이름과 같은 색인의 모든 권한을 줌. 지금은 아무에게도 붙어 있지 않지만 붙으면 권한이 넓어짐
- 비밀번호는 `"`와 `\`를 받지 않고 OpenSearch의 강도 검사를 통과해야 함([비밀값](secrets.md))

### 색인기가 맞출 것

- 색인의 목록을 `GET /ontology-search*/_alias`로 물어야 함. ontology의 지금 코드가 쓰는 `GET /_alias/ontology-search*`는 색인을 적지 않아 모든 색인에 대한 요청이 되고, 위 권한으로는 색인이 있어도 없어도 403임(3.10.1에서 확인)
- 그 요청을 되게 하려면 `*`에 `indices:admin/aliases/get`을 줘야 함. 감사 색인의 이름과 별칭이 보이므로 주지 않음
- 바꾼 요청은 색인이 없을 때 404가 아니라 200과 `{}`를 돌려줌
- 데모 인증서로는 접속하지 못함. 색인기는 서버 인증서의 이름을 검증하는데 데모 인증서에는 `node-0.example.com`, `localhost`, `127.0.0.1`뿐이고 `opensearch-cluster-master`가 없음. 색인기를 배치하기 전에 인증서를 바꿔야 함

## 이미지

- `images/opensearch/Dockerfile`: 공식 이미지에 `analysis-nori`만 더함. 공식 이미지에는 없고, 없으면 색인기의 재색인이 첫 단계에서 실패함
- 플러그인은 빌드할 때 받아 sha256으로 확인함. 띄울 때 받는 방법(차트의 `plugins.enabled`)은 쓰지 않음. 파드가 바깥에 나가야 하고 받은 내용을 고정할 수 없음
- 플러그인은 서버와 버전이 정확히 같아야 뜸. OpenSearch를 올릴 때 Dockerfile의 기반 이미지 둘, 플러그인의 주소와 sha256을 함께 올림. 기반 이미지가 `versions.yaml`의 버전과 다르면 `tests/opensearch.sh`가 실패함
- 발행은 Temporal [서버 이미지](temporal.md#서버-이미지)와 같음. 태그는 `<OpenSearch 버전>-<images/opensearch/의 트리 해시 앞 12자>`. 브랜치에 push하면 `.github/workflows/opensearch-image.yml`이 `ghcr.io/ai-workkit/opensearch`로 발행하고 실행 요약에 다이제스트를 남김
- 이미지를 바꾸면 발행한 뒤 다음 커밋에서 함께 고칠 곳: `versions.yaml`의 `opensearch`, `charts/bot-platform/values.yaml`의 `opensearch.image`, `compose/data.yaml`의 이미지 셋(`opensearch`, `opensearch-accounts`, `pg-audit-index`), [우산 차트 계약](tasks/dp-umbrella.md)의 이미지 표
- 배포가 믿는 것은 다이제스트. `tests/opensearch.sh`가 고정한 태그를 `images/opensearch/`의 트리 해시와, 고정한 이미지의 플러그인 파일을 소스에서 다시 빌드한 것과 비교함
- 패키지를 공개로 바꾸기 전에는 `docker login ghcr.io`를 한 곳에서만 받을 수 있음. 사내 클러스터에는 그 뒤에 배포함

## 남은 위험

- 데모 인증서를 바꾸기 전까지 계정의 경계는 네트워크 정책에 기댐([TLS](tls.md#남은-것))
- 계정을 적는 스크립트는 감사 로그와 같이 서버의 인증서를 검증하지 않음. 데모 인증서를 바꿀 때 함께 고침
- `admin`을 감사 로그의 수집과 함께 씀([감사 로그](postgres.md#감사-로그))

## 확인

| 안전장치 | `tests/opensearch.sh`의 테스트 |
|---|---|
| 세 대상이 같은 스크립트와 역할을 쓰고 비밀값 셋만 읽음 | `targets_run_same_script` |
| 플러그인이 고정한 버전의 서버에서 뜨고 조사를 떼어 찾음 | `image_is_pinned_version_with_nori`, `api_searches_korean` |
| 배포에 고정한 이미지의 태그와 플러그인이 소스와 같음 | `pinned_tag_matches_source`, `pinned_plugin_matches_source` |
| 색인기가 재색인의 요청을 모두 할 수 있음 | `indexer_reindexes` |
| 색인기는 읽기, 찾기, 문서 지우기, 매핑과 설정 바꾸기를 못 함 | `indexer_has_nothing_else` |
| 찾는 쪽은 찾기만 하고 만드는 중인 색인을 못 봄 | `api_has_nothing_else` |
| 둘 다 감사 기록, 보관 정책, 계정, 클러스터 설정, 다른 색인에 닿지 못함 | 위 둘 |
| 다시 올리면 새 비밀번호만 통함 | `rerun_changes_password` |
