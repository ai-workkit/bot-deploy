# 온톨로지의 OpenSearch 계정과 역할. 여러 번 실행해도 같음(docs/design/opensearch.md 「계정」)
set -eu
api=https://opensearch-cluster-master:9200/_plugins/_security/api

# 비밀번호를 명령 인자에 남기지 않음
call() {
  curl -sSk --max-time 30 --fail-with-body \
    -H @<(printf 'Authorization: Basic %s\n' "$( (printf admin: && cat /run/secrets/opensearch-admin/password) | base64 -w0)") "$@"
  echo
}
put() { call -X PUT -H 'Content-Type: application/json' "$@"; }

call --retry 60 --retry-delay 5 --retry-all-errors -o /dev/null "$api/account"

for account in ontology-indexer ontology-api; do
  put --data-binary "@/etc/opensearch-accounts/$account.json" "$api/roles/$account"
  # local/secrets.sh가 큰따옴표와 역슬래시가 든 비밀번호를 거부함
  put --data-binary @<(printf '{"password": "%s", "opendistro_security_roles": ["%s"]}' \
    "$(cat "/run/secrets/opensearch-$account/password")" "$account") "$api/internalusers/$account"
done
