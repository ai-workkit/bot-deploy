# Temporal 인증서 만료

명령의 `k`, `dc`는 [명령 준비](../postgres/README.md#명령-준비). 구성과 경보의 조건은 [mTLS](../../design/temporal.md#mtls).

- 유효 90일, 만료 30일 전에 자동 갱신하고 서버는 5분마다 파일을 다시 읽음. 14일 전에 `TemporalCertificateExpiresWithin14Days`가 왔으면 갱신이나 다시 읽기가 2주 넘게 멈춘 것
- 절차는 티켓일 때도 같음

## TemporalServerStartedBeforeInternodeCA

알림의 `instance`(A는 파드, C는 `temporal`)가 지금의 internode CA보다 먼저 시작함. 옛 CA만 믿고 있어 옛 CA가 만료되면 서비스 사이의 새 접속이 실패함. A의 기한은 새 CA가 나온 때부터 180일.

### A. 하나씩 다시 띄우기

서비스 하나가 끝난 것을 확인하고 다음으로 감. 서비스 안의 파드는 롤링 업데이트가 차례로 바꿈. 하나라도 `rollout status`가 실패하면 멈추고 [서비스의 지표 없음](alerts.md#temporalservicemissing)

```sh
k rollout restart deployment/bot-platform-temporal-history
k rollout status deployment/bot-platform-temporal-history --timeout=300s
k rollout restart deployment/bot-platform-temporal-matching
k rollout status deployment/bot-platform-temporal-matching --timeout=300s
k rollout restart deployment/bot-platform-temporal-frontend
k rollout status deployment/bot-platform-temporal-frontend --timeout=300s
k rollout restart deployment/bot-platform-temporal-worker
k rollout status deployment/bot-platform-temporal-worker --timeout=300s
```

### C. 다시 띄우기

서버가 하나라 다시 뜨는 동안 요청이 실패함. 실행 중인 워크플로는 이어짐

```sh
dc restart temporal
```

### 확인

결과가 없어야 함. A는 `k exec prometheus-0 -c prometheus --`, C는 `dc exec prometheus`를 앞에 붙임

```sh
k exec prometheus-0 -c prometheus -- promtool query instant http://127.0.0.1:9090 'ALERTS{alertname="TemporalServerStartedBeforeInternodeCA"}'
```

## TemporalInternodeCARestartMetricsMissing

두 시각 가운데 하나가 없어 위 경보가 울리지 않는 상태. 없는 쪽을 찾음

```sh
k exec prometheus-0 -c prometheus -- promtool query instant http://127.0.0.1:9090 '{__name__=~"bot_temporal_.*"}'
```

| 없는 것 | A에서 볼 것 | C에서 볼 것 |
|---|---|---|
| CA의 갱신 시각 | `up{job="cert-manager"}`, `temporal-internode-ca` 인증서의 `READY` | `<디렉터리>/temporal-internode-ca.prom`. 없으면 `certs.sh issue` |
| 서버의 시작 시각 | `up{job="temporal-server-start"}`. 0이면 kubelet 인증서 검증이나 NetworkPolicy | `dc logs temporal`의 「시작 시각 지표를 쓰지 못함」, `dc ps node-exporter` |

## TemporalCertificateExpired

서버가 쓰는 인증서나 CA가 만료됨. 새 접속이 모두 실패하고, 이미 맺은 접속도 끊기면 다시 이어지지 않음.

### 1. 발급과 다시 읽기 가운데 멈춘 쪽

```sh
k get certificate temporal-internode-tls temporal-frontend-tls temporal-worker-tls temporal-internode-ca -o wide
k get certificate temporal-internode-tls temporal-frontend-tls temporal-worker-tls temporal-internode-ca -o jsonpath='{range .items[*]}{.metadata.name} {.status.notAfter}{"\n"}{end}'
k logs -l app.kubernetes.io/name=temporal --prefix --tail=200 | grep 'TLS certificates\|failed to load certificates'
```

| 본 것 | 할 일 |
|---|---|
| 만료 시각이 지났거나 `READY`가 `False` | 2 |
| 만료 시각은 멀고 경보가 이어짐 | 3 |
| CA가 만료됐거나 바뀜 | 2로 모두 다시 발급한 뒤 3 |

### 2. 다시 발급

[Postgres 인증서의 다시 발급](../postgres/certificate-expiry.md#2-다시-발급)에 있는 `renew`를 씀. 발급자가 고장 났으면 그것부터 고침.

```sh
renew temporal-internode-tls
renew temporal-frontend-tls
renew temporal-worker-tls
```

- `temporal-internode-ca`가 만료됐으면 `renew temporal-internode-ca`를 먼저 하고 `renew temporal-internode-tls`, 이어서 3

- 파드의 파일이 바뀌는 데 1분 남짓, 서버가 다시 읽는 데 최대 5분. 그 안에 풀리면 끝

### 3. 서버 다시 띄우기

CA가 바뀌었거나 서버가 새 파일을 읽지 못할 때만. 실행 중인 워크플로는 서버가 돌아온 뒤 이어짐.

```sh
k rollout restart deployment -l app.kubernetes.io/name=temporal
k rollout status deployment -l app.kubernetes.io/name=temporal --timeout=300s
```

### 4. 확인

둘 다 0이어야 함

```sh
k exec prometheus-0 -c prometheus -- promtool query instant http://127.0.0.1:9090 'max(certificates_expired)'
k exec prometheus-0 -c prometheus -- promtool query instant http://127.0.0.1:9090 'max(certificates_expiring)'
```

### Compose

root로 실행함. `secrets`는 `BOT_SECRETS_DIR`의 경로

갱신 명령은 CA에 따라 하나만 실행함. 자체 서명 CA

```sh
secrets=out/secrets
compose/tls/certs.sh check "$secrets"
compose/tls/certs.sh issue "$secrets"
```

사내 CA. `ca_crt`, `ca_key`는 사내 CA의 인증서와 키 경로

```sh
secrets=out/secrets
compose/tls/certs.sh check "$secrets"
compose/tls/certs.sh issue "$secrets" "$ca_crt" "$ca_key"
```

발급한 뒤

```sh
dc logs --tail 200 temporal | grep 'TLS certificates\|failed to load certificates'
dc exec prometheus promtool query instant http://127.0.0.1:9090 'max(certificates_expired)'
```

- 서버가 5분 안에 새 인증서를 읽음. 다시 띄우지 않아도 됨. CA가 바뀌었으면 `dc restart temporal temporal-ui`
- `issue`는 CA를 새로 만들지 않음. 서비스 사이 포트의 CA가 만료됐으면 `temporal-internode-ca.crt`와 `temporal-internode-ca.key`를 지우고 위 갱신 명령, `dc restart temporal`. `temporal-internode-ca.prom`은 지우지 않음. node-exporter가 그 파일을 붙이고 있고 `issue`가 새 시각을 적음
- 경보가 난 까닭은 날마다 도는 `issue`가 멈춘 것. cron이나 systemd 타이머를 고침. 사내 CA인데 명령에 CA 인자가 없으면 `ca.key 없음`이나 `ca.crt의 키가 아님`으로 실패함
