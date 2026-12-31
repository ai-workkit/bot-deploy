{{- $clusters := printf "(%s)-pg" (keys .Values.postgres.clusters | sortAlpha | join "|") -}}
global: {scrape_interval: 15s, evaluation_interval: 15s}
storage: {tsdb: {retention: {time: 30d, size: 8GB}}}
rule_files: [/etc/prometheus/rules/*.yaml]
alerting:
  alertmanagers:
    - static_configs: [{targets: ["alertmanager:9093"]}]
scrape_configs:
  # CNPG 인스턴스에 든 exporter. 시점 복구와 업그레이드로 잠시 띄우는 클러스터는 뺌
  - job_name: postgres
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: cnpg.io/podRole=instance}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_label_cnpg_io_cluster], regex: {{ $clusters | quote }}}
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9187"}
      - {source_labels: [__meta_kubernetes_pod_label_cnpg_io_cluster], target_label: cluster}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: pod}
      - {source_labels: [__meta_kubernetes_namespace], target_label: namespace}
  # 운영자와 백업 플러그인. 규칙(alerts/cnpg.yaml)은 up만 보므로 다른 지표는 버림. ready는 준비된 파드만 세는 데 씀
  - job_name: cnpg-operator
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: app.kubernetes.io/name=cloudnative-pg}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "8080"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
      - {source_labels: [__meta_kubernetes_pod_ready], target_label: ready}
    metric_relabel_configs:
      - {action: drop, source_labels: [__name__], regex: ".+"}
  # 플러그인 차트는 지표 포트 8080을 파드에 선언하지 않아 gRPC 포트의 대상에서 포트만 바꿈
  - job_name: barman-plugin
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: app.kubernetes.io/name=plugin-barman-cloud}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9090"}
      - {source_labels: [__meta_kubernetes_pod_ip], regex: "(.+)", replacement: "${1}:8080", target_label: __address__}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
      - {source_labels: [__meta_kubernetes_pod_ready], target_label: ready}
    metric_relabel_configs:
      - {action: drop, source_labels: [__name__], regex: ".+"}
  {{- if include "bot-platform.restore-check.enabled" . }}
  # 복구 리허설의 결과. 지표에 적힌 cluster를 그대로 씀
  - job_name: restore-check
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: app.kubernetes.io/name=restore-check}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "8080"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
  {{- end }}
  {{- if ne (toString .Values.workloads.enabled) "false" }}
  # Temporal 서비스 넷. web과 작업 파드는 이 포트를 열지 않음
  - job_name: temporal
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: app.kubernetes.io/name=temporal}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9090"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
    metric_relabel_configs:
      # 규칙이 읽는 지표만 남김. 서버 하나가 큐마다 수백 개씩 냄
      - action: keep
        source_labels: [__name__]
        regex: "persistence_requests|persistence_latency_bucket|visibility_persistence_latency_bucket\
          |service_requests|service_errors|lock_latency_bucket|semaphore_latency_bucket\
          |approximate_backlog_count|approximate_backlog_age_seconds|poll_success|poll_timeouts\
          |task_schedule_to_start_latency_bucket|workflow_success|workflow_failed|workflow_timeout\
          |certificates_expiring|certificates_expired|authz_denied_requests"
  # 워커의 SDK 지표. 워커 파드가 이 라벨을 붙이고 9090을 엶(docs/design/temporal.md 「워커가 맞출 것」)
  - job_name: temporal-sdk
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: bot-platform/metrics=temporal-sdk}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9090"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
    metric_relabel_configs:
      - action: keep
        source_labels: [__name__]
        # go_*는 규칙이 읽지 않음. bot-runtime ADR-0001의 「다시 볼 조건」 2를 이 값으로 판정함
        regex: "temporal_(activity|workflow_task)_schedule_to_start_latency_seconds_bucket|temporal_activity_execution_failed_total\
          |go_sched_pauses_total_gc_seconds_bucket|go_cpu_classes_gc_total_cpu_seconds_total|go_cpu_classes_total_cpu_seconds_total"
  # 서버 컨테이너의 시작 시각. 서버는 자기 시작 시각을 내지 않아 kubelet에서 받음(alerts/temporal-tls.yaml)
  - job_name: temporal-server-start
    scrape_interval: 60s
    scheme: https
    metrics_path: /metrics/resource
    # kubelet은 이 지표의 표본 시각에 시작 시각을 적음. 그대로 두면 오래된 표본으로 버려짐
    honor_timestamps: false
    authorization: {credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token}
    tls_config: {ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt}
    kubernetes_sd_configs: [{role: node}]
    metric_relabel_configs:
      - action: keep
        source_labels: [__name__, namespace, container]
        regex: "container_start_time_seconds;{{ .Release.Namespace }};temporal-(frontend|history|matching|worker)"
      # 서버 지표의 instance와 같은 파드 이름
      - {source_labels: [pod], target_label: instance}
      - {target_label: __name__, replacement: bot_temporal_server_start_time_seconds}
  {{- end }}
  # 인증서의 만료 시각. templates/tls/alerts.yaml의 규칙이 읽음
  - job_name: cert-manager
    static_configs: [{targets: ["cert-manager.cert-manager.svc:9402"]}]
    metric_relabel_configs:
      - action: keep
        source_labels: [__name__, namespace, name]
        regex: "certmanager_certificate_expiration_timestamp_seconds;{{ .Release.Namespace }};.*\
          |certmanager_certificate_not_before_timestamp_seconds;{{ .Release.Namespace }};temporal-internode-ca"
      - source_labels: [__name__]
        regex: certmanager_certificate_not_before_timestamp_seconds
        target_label: __name__
        replacement: bot_temporal_internode_ca_not_before_seconds
  # 볼륨 사용률은 Postgres가 내지 않아 kubelet에서 받음. kubelet 인증서를 클러스터 CA로 검증함
  - job_name: kubelet
    scrape_interval: 60s
    scheme: https
    authorization: {credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token}
    tls_config: {ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt}
    kubernetes_sd_configs: [{role: node}]
    metric_relabel_configs:
      - action: keep
        source_labels: [__name__, namespace, persistentvolumeclaim]
        regex: "kubelet_volume_stats_(used|available|capacity)_bytes;{{ .Release.Namespace }};{{ $clusters }}-[0-9]+(-wal)?"
