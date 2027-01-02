#!/usr/bin/env bash
# 서비스에 접속해 지금 내주는 인증서의 만료 시각을 node-exporter가 읽는 파일로 씀
# Postgres, PgBouncer, 프록시는 뜰 때 읽은 인증서를 계속 쓰므로 비밀값 폴더의 파일을 보면 다시 띄우지 않은 서비스를 놓침
# 인증서만 받고 로그인하지 않으므로 비밀값을 붙이지 않음
set -uo pipefail
interval=300
file=/var/lib/bot-tls-metrics/tls-probe.prom

# not_after <주소> [<starttls 프로토콜>]
not_after() {
  local end
  end=$(timeout 10 openssl s_client -connect "$1" ${2:+-starttls "$2"} </dev/null 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null)
  [ -n "$end" ] && date -d "${end#notAfter=}" +%s
}

# 인증서 이름, 주소, starttls 프로토콜
measure() {
  local name address starttls at
  while read -r name address starttls; do
    if at=$(not_after "$address" "$starttls"); then
      echo "bot_tls_certificate_not_after_seconds{name=\"$name\"} $at"
      echo "bot_tls_probe_success{name=\"$name\"} 1"
    else
      echo "$name: $address가 내주는 인증서를 읽지 못함" >&2
      echo "bot_tls_probe_success{name=\"$name\"} 0"
    fi
  done <<LIST
runtime-pg-server-tls runtime-pg:5432 postgres
ontology-pg-server-tls ontology-pg:5432 postgres
temporal-pg-server-tls temporal-pg:5432 postgres
langfuse-pg-server-tls langfuse-pg:5432 postgres
pgbouncer-tls pgbouncer:6432 postgres
opensearch-tls opensearch-cluster-master:9200
edge-tls proxy:8443
LIST
}

trap 'exit 0' TERM INT
while :; do
  # 쓰는 도중의 파일을 읽지 않게 이름을 바꿔 넣음
  measure >"$file.new" && chmod 644 "$file.new" && mv "$file.new" "$file" || echo "지표 파일을 쓰지 못함: $file" >&2
  sleep "$interval" &
  wait $!
done
