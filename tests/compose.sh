#!/usr/bin/env bash
# compose/와 env/의 규칙 검사. 컨테이너와 네트워크를 쓰지 않음. 규칙은 docs/design/tasks/dp-compose.md
# 사용법: tests/compose.sh                               전체 테스트
#         tests/compose.sh check [--pair] <env 파일>...  배포에 줄 env 파일로 렌더링해 규칙만 검사. --pair는 서버 2대 구성
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail

usage='사용법: tests/compose.sh [check [--pair] <env 파일>...]'
env_args=()
files=(-f compose/compose.yaml)
pair=(-f compose/postgres/pair.yaml)
if [ $# -gt 0 ]; then
  if [ "$1" != check ] || [ $# -lt 2 ]; then echo "$usage" >&2; exit 2; fi
  shift
  if [ "$1" = --pair ]; then
    files+=("${pair[@]}")
    shift
  fi
  [ $# -gt 0 ] || { echo "$usage" >&2; exit 2; }
  for file in "$@"; do
    case $file in /*) ;; *) file=$PWD/$file ;; esac
    env_args+=(--env-file "$file")
  done
fi
cd "$(dirname "$0")/.." || exit

for tool in docker yq python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
docker compose version >/dev/null 2>&1 || { echo "docker compose 없음" >&2; exit 2; }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

# render <docker compose 인자>...: 셸 변수가 env 파일보다 우선하므로 환경을 비움. profile이 붙은 서비스도 모두 펼침
render() {
  env -i PATH="$PATH" HOME="$HOME" docker compose --profile '*' "$@" config --format json
}

# rules <렌더링 JSON>: 어긴 곳마다 stderr에 한 줄. 하나라도 있으면 1
rules() {
  yq '(.images[], .composeImages[]) | .repository + ":" + .tag + "@" + .digest' versions.yaml >"$tmp/images"
  PYTHONUTF8=1 python3 - "$1" "$tmp/images" <<'PY'
import hashlib
import ipaddress
import json
import os
import re
import sys
from collections import Counter

with open(sys.argv[1], encoding="utf-8") as f:
    project = json.load(f)
with open(sys.argv[2], encoding="utf-8") as f:
    pinned = set(f.read().split())

services = project["services"]
configs = project.get("configs") or {}
private = [ipaddress.ip_network(n) for n in
           ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7")]
secret_name = re.compile(r"(PASSWORD|SECRET|TOKEN|SALT|PRIVATE_KEY|ENCRYPTION_KEY|ACCESS_KEY|ACCESS_KEY_ID|API_KEY)$",
                         re.I)
always_ok = re.compile(r"(^|;|\|\||\n)\s*((/usr)?/bin/)?(true|:|exit\s+0)\s*;?\s*$")
pg_dirs = ("/var/lib/postgresql/data", "/var/lib/postgresql/wal")
sockets = ("/run/docker.sock", "/var/run/docker.sock")
# Docker 기본 권한 안에 있는 것만. 진입 스크립트가 파일 소유자를 바꾸고 사용자를 내릴 때 씀
base_caps = {"CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"}
# init을 1번 프로세스로 두는 Postgres 서버. root인 init이 postgres 사용자에게 신호를 넘기므로 KILL을 더 받음
pg_servers = {f"{cluster}-pg" for cluster in ("runtime", "ontology", "temporal", "langfuse")}
# 컨테이너 밖에 닿는 설정. 쓰는 서비스가 없으므로 값이 있으면 거부
host_keys = ("devices", "device_cgroup_rules", "gpus", "userns_mode", "uts", "cgroup", "cgroup_parent",
             "group_add", "volumes_from", "runtime", "sysctls", "post_start", "pre_stop")
# 호스트 마운트의 허용 범위. 저장소 위치는 이 스크립트가 옮겨 온 현재 디렉터리
data_root = "/srv/bot-platform"
repo = os.path.realpath(os.getcwd())
server_secrets = "/etc/bot-platform/secrets"
local_secrets = os.path.join(repo, "out/secrets")
errors = []
proxies = {n for n in project.get("networks") or {} if n.startswith("egress-")}

waited = {name for s in services.values() for name, d in (s.get("depends_on") or {}).items()
          if d["condition"] == "service_completed_successfully"}


def positive(value):
    return value is not None and float(value) > 0


def closed_address(value):
    try:
        ip = ipaddress.ip_address(value)
    except ValueError:
        return False
    return any(ip in net for net in private)


def noop(test):
    if test[0] == "CMD-SHELL":
        script = test[1]
    elif len(test) > 3 and os.path.basename(test[1]) in ("sh", "bash") and re.fullmatch(r"-\w*c", test[-2]):
        script = test[-1]
    else:
        script = " ".join(test[1:])
    return bool(always_ok.search(script))


def reaches_socket(source):
    source = os.path.normpath(source)
    return os.path.basename(source) == "docker.sock" or \
        any(s.startswith(source.rstrip("/") + "/") for s in sockets)


def within(path, root):
    return path == root or path.startswith(root + os.sep)


def secrets_path(path):
    return within(os.path.normpath(path), server_secrets) or within(os.path.realpath(path), local_secrets)


# 서비스마다 붙일 수 있는 호스트 원본 경로. 값이 True면 읽기 전용으로만. 새 바인드 마운트는 여기에 더함
def host_mounts():
    data = f"{data_root}/data"
    backup = f"{data_root}/backup/postgres"
    table = {"node-exporter": {backup: True}}
    for cluster in ("runtime", "ontology", "temporal", "langfuse"):
        disks = (f"{data}/{cluster}-pg", f"{data_root}/wal/{cluster}-pg")
        table[f"{cluster}-pg"] = {**dict.fromkeys(disks, False), backup: False}
        table[f"{cluster}-pg-backup"] = {**dict.fromkeys(disks, True), backup: False}
        table["node-exporter"].update(dict.fromkeys(disks, True))
    for name in ("alertmanager", "clickhouse", "clickhouse-keeper", "opensearch", "otel-collector", "pg-audit",
                 "prometheus", "seaweedfs", "valkey"):
        table[name] = {f"{data}/{name}": False}
    table["otel-probe"] = {f"{data}/otel-collector": False}
    table["monitor-owner"] = {f"{data}/prometheus": False, f"{data}/alertmanager": False}
    table["pg-audit"]["/var/lib/docker/containers"] = True
    table["secrets-owner"] = {server_secrets: False, local_secrets: False}
    # internode CA의 갱신 시각 파일. 비밀값 폴더에서 이 파일 하나만 붙임
    table["node-exporter"].update({f"{d}/temporal-internode-ca.prom": True for d in (server_secrets, local_secrets)})
    return table


mounts = host_mounts()


# 표에서 찾을 경로. Postgres 메이저 업그레이드는 새 폴더 <클러스터>-pg-<버전>으로 옮김(compose-upgrade.md)
def mount_key(source):
    source = os.path.normpath(source)
    if os.path.realpath(source) == local_secrets:
        return local_secrets
    return re.sub(rf"^({data_root}/(?:data|wal)/[a-z]+-pg)-[0-9]{{2}}\Z", r"\1", source)


def config_bytes(name):
    c = configs[name]
    if "file" in c:
        with open(c["file"], "rb") as f:
            return f.read()
    return c["content"].replace("$$", "$").encode()


# global 절의 지시어 값. .if 안의 줄은 조건에 따라 빠지므로 세지 않음
def haproxy_global(text, key):
    section, depth, values = None, 0, []
    for line in text.splitlines():
        words = line.split("#")[0].split()
        if not words:
            continue
        if words[0].startswith(".if"):
            depth += 1
        elif words[0] == ".endif":
            depth -= 1
        elif words[0] in ("global", "defaults", "listen", "frontend", "backend", "resolvers"):
            section = words[0]
        elif section == "global" and depth == 0 and words[0] == key:
            values.append(" ".join(words[1:]))
    return values


# HAProxy는 값이 없으면 호스트의 파일 수 한도와 CPU 수를 따라 메모리를 잡음(상한 64M).
# maxconn의 하한은 네 클러스터의 pgBackRest가 겹쳐 여는 접속 수
haproxy_bounds = {"maxconn": (64, 128), "nbthread": (1, 2)}


# 설정 이름순으로 <이름>\0<내용>\0을 이은 SHA-256의 앞 12자리
def config_hash(names):
    h = hashlib.sha256()
    for name in sorted(names):
        h.update(name.encode() + b"\0" + config_bytes(name) + b"\0")
    return h.hexdigest()[:12]


def pg_sources(service):
    return {v["target"].rstrip("/"): os.path.normpath(v["source"]) for v in service.get("volumes") or []
            if v.get("source") and v["target"].rstrip("/") in pg_dirs}


# 백업 컨테이너(<이름>-backup)는 자기 Postgres와 같은 볼륨을 씀
pg_use = Counter(source for source, _ in {(source, name.removesuffix("-backup")) for name, s in services.items()
                                          for source in pg_sources(s).values()})

# 바깥 경로가 있는 네트워크와 거기에 붙을 수 있는 서비스 하나
external = {"edge": "proxy", "backup": "backup-relay", "replication": "postgres-peer"}

for name, s in services.items():
    def bad(text):
        errors.append(f"{name}: {text}")

    one_shot = s.get("restart") == "no" and name in waited
    if not one_shot:
        if s.get("restart") != "unless-stopped":
            bad("재시작 정책이 unless-stopped가 아님")
        health = s.get("healthcheck") or {}
        test = health.get("test") or ["NONE"]
        if health.get("disable") or test[0] == "NONE":
            bad("헬스체크 없음")
        elif noop(test):
            bad("항상 성공하는 헬스체크")

    for port in s.get("ports") or []:
        if name not in ("proxy", "postgres-peer"):
            bad(f"포트 공개 금지: {port.get('published', port['target'])}")
        elif not closed_address(port.get("host_ip", "")):
            bad(f"외부에 열린 포트: {port.get('host_ip') or '0.0.0.0'}")

    limits = ((s.get("deploy") or {}).get("resources") or {}).get("limits") or {}
    for key, label in (("cpus", "CPU"), ("memory", "메모리"), ("pids", "프로세스 수")):
        if not positive(limits.get(key)):
            bad(f"{label} 상한 없음")

    mode = s.get("network_mode")
    networks = s.get("networks") or {}
    if mode and mode != "none":
        bad(f"network_mode {mode} 금지")
    if not mode and (not networks or "default" in networks):
        bad("네트워크를 지정하지 않음")
    for network, only in external.items():
        if network in networks and name != only:
            bad(f"{network} 네트워크는 {only}만")
    # egress-<구성요소> 프록시만 바깥 경로(egress)를 갖고 자기 네트워크 하나에서만 요청을 받음
    own = {n for n in networks if n.startswith("egress-")}
    if name in proxies:
        if set(networks) != {"egress", name}:
            bad(f"프록시의 네트워크는 egress와 {name}만")
    elif "egress" in networks:
        bad("egress 네트워크는 egress-* 프록시만")
    elif len(own) > 1:
        bad(f"egress-* 네트워크가 둘 이상: {', '.join(sorted(own))}")

    if "build" in s or s.get("image") not in pinned:
        bad(f"versions.yaml에 없는 이미지: {'build' if 'build' in s else s.get('image')}")

    for key, value in (s.get("environment") or {}).items():
        if secret_name.search(key) and value != "":
            bad(f"환경 변수에 비밀값: {key}")
        # 서버 인증서와 호스트 이름을 확인하지 않는 Postgres 접속
        modes = [value] if key == "PGSSLMODE" else re.findall(r"\bsslmode=([\w-]*)", value or "")
        if any(mode != "verify-full" for mode in modes):
            bad(f"Postgres 접속이 verify-full이 아님: {key}")

    added = s.get("cap_add") or []
    for cap in added:
        if cap in base_caps or (cap == "KILL" and name in pg_servers):
            continue
        # 소유자가 다른 0600 파일을 읽는 root. pg-audit과 마이그레이션 작업(compose/migrate/의 up)만,
        # 이 권한 하나만 받고 루트 파일 시스템이 읽기 전용일 때
        migration = one_shot and name.startswith("migrate-") and name != "migrate-install"
        if cap == "DAC_READ_SEARCH" and (name == "pg-audit" or migration) and added == [cap] and s.get("read_only"):
            continue
        bad(f"허용 목록 밖 cap_add: {cap}")
    if name in pg_servers:
        if s.get("init") is not True:
            bad("init: true 없음")
        if "KILL" not in added:
            bad("cap_add KILL 없음. init이 Postgres에 종료 신호를 넘기지 못함")
    for option in s.get("security_opt") or []:
        if option != "no-new-privileges:true":
            bad(f"허용 목록 밖 security_opt: {option}")
    for key in host_keys:
        if s.get(key):
            bad(f"호스트 권한 설정 금지: {key}")
    if (((s.get("deploy") or {}).get("resources") or {}).get("reservations") or {}).get("devices"):
        bad("호스트 권한 설정 금지: deploy.resources.reservations.devices")

    if "ALL" not in (s.get("cap_drop") or []):
        bad("cap_drop ALL 없음")
    if "no-new-privileges:true" not in (s.get("security_opt") or []):
        bad("no-new-privileges 없음")
    if s.get("privileged") or s.get("pid") or s.get("ipc", "private") not in ("private", "none"):
        bad("privileged·pid·ipc 공유 금지")
    binds = [v for v in s.get("volumes") or [] if v["type"] == "bind"]
    if s.get("use_api_socket") or any(reaches_socket(v["source"]) for v in binds):
        bad("docker.sock 마운트 금지")
    for v in binds:
        if reaches_socket(v["source"]):
            continue
        read_only = mounts.get(name, {}).get(mount_key(v["source"]))
        if read_only is None:
            bad(f"허용 범위 밖 호스트 마운트: {v['source']}")
        elif read_only and not v.get("read_only"):
            bad(f"읽기 전용이 아닌 호스트 마운트: {v['source']}")
    for v in s.get("volumes") or []:
        if v["type"] not in ("bind", "volume", "tmpfs"):
            bad(f"허용하지 않는 마운트 종류: {v['type']}")

    logging = s.get("logging") or {}
    options = logging.get("options") or {}
    if logging.get("driver") != "json-file" or not options.get("max-size") or not options.get("max-file"):
        bad("로그 회전 없음")

    for other, d in (s.get("depends_on") or {}).items():
        if d["condition"] not in ("service_healthy", "service_completed_successfully"):
            bad(f"depends_on {other}: 헬스 조건 없음")

    # 같은 경로를 두 Postgres가 써도 거부
    sources = pg_sources(s)
    if sources and (len(set(sources.values())) < len(pg_dirs) or any(pg_use[v] > 1 for v in sources.values())):
        bad("데이터·WAL 볼륨이 나뉘지 않음")

    if (s.get("image") or "").startswith("docker.io/library/haproxy:"):
        mounted = [c["source"] for c in s.get("configs") or []
                   if c.get("target") == "/usr/local/etc/haproxy/haproxy.cfg"]
        text = config_bytes(mounted[0]).decode() if mounted else ""
        for key, (low, high) in haproxy_bounds.items():
            values = haproxy_global(text, key)
            if not values or not all(v.isdigit() and low <= int(v) <= high for v in values):
                bad(f"haproxy.cfg의 global {key} 값이 {low}~{high} 밖: {', '.join(values) or '없음'}")

    if s.get("configs"):
        want = config_hash(c["source"] for c in s["configs"])
        if (s.get("labels") or {}).get("bot-platform.config") != want:
            bad(f"bot-platform.config 라벨이 설정 내용과 다름. 기대값 {want}")

# 이름 있는 볼륨, config, secret으로도 호스트 경로가 붙음
for name, volume in (project.get("volumes") or {}).items():
    if any((volume or {}).get(key) for key in ("driver", "driver_opts", "external")):
        errors.append(f"볼륨 {name}: driver·driver_opts·external 금지")
for name, c in configs.items():
    if "file" in c and not within(os.path.realpath(c["file"]), repo):
        errors.append(f"config {name}: 저장소 밖 파일: {c['file']}")
for name, secret in (project.get("secrets") or {}).items():
    if "file" in secret and not secrets_path(secret["file"]):
        errors.append(f"secret {name}: 비밀값 폴더 밖 파일: {secret['file']}")

for name, network in (project.get("networks") or {}).items():
    if name not in external and name != "egress" and not network.get("internal"):
        errors.append(f"네트워크 {name}: internal 아님")
    if network.get("internal") and \
            (network.get("driver_opts") or {}).get("com.docker.network.bridge.gateway_mode_ipv4") != "isolated":
        errors.append(f"네트워크 {name}: 호스트에 닿을 수 있음(gateway_mode_ipv4가 isolated가 아님)")

for line in errors:
    print(line, file=sys.stderr)
sys.exit(1 if errors else 0)
PY
}

if [ ${#env_args[@]} -gt 0 ]; then
  render "${env_args[@]}" "${files[@]}" >"$tmp/check.json" || exit 1
  rules "$tmp/check.json" || exit 1
  # 서버를 잃으면 백업도 잃음(ADR-0004)
  if [ "$(yq -p=json -oy '.services.runtime-pg.environment.POSTGRES_BACKUP_ENDPOINT_URL' "$tmp/check.json")" = none ]; then
    echo "원격 백업 저장소 없음: POSTGRES_BACKUP_ENDPOINT_URL" >&2
    exit 1
  fi
  echo "규칙 통과"
  exit 0
fi

local_args=(--env-file env/local.env -f compose/compose.yaml)
site=tests/fixtures/compose/company-site.env
company_args=(--env-file env/company.env --env-file "$site" -f compose/compose.yaml)
pair_env=tests/fixtures/compose/company-pair.env

# 어떤 규칙도 어기지 않는 서비스의 본문. 테스트가 이름을 붙이고 한 곳만 바꿈
busybox=$(yq '.images[] | select(.name == "busybox") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
good="
    image: $busybox
    restart: unless-stopped
    healthcheck: {test: [CMD, test, -e, /tmp]}
    cap_drop: [ALL]
    security_opt: ['no-new-privileges:true']
    logging: {driver: json-file, options: {max-size: 10m, max-file: '5'}}
    networks: [app]
    deploy: {resources: {limits: {cpus: '0.1', memory: 16M, pids: 16}}}"

# with <override 내용>: 정상 구성에 override 하나를 더해 규칙을 돌리고 stderr를 $tmp/err에 둠
with() {
  printf '%s\n' "$1" >"$tmp/override.yaml"
  render "${local_args[@]}" -f "$tmp/override.yaml" >"$tmp/override.json" || return 2
  rules "$tmp/override.json" 2>"$tmp/err"
}

# rejects <override 내용> <기대하는 stderr 전체>
rejects() {
  with "$1"
  local rc=$?
  [ "$rc" -eq 1 ] || { echo "종료 코드 $rc, 기대값 1"; cat "$tmp/err"; return 1; }
  diff <(printf '%s\n' "$2") "$tmp/err"
}

accepts() {
  with "$1" || { cat "$tmp/err"; return 1; }
}

# ui <temporal-ui에 더할 항목> <기대하는 문구>
ui() {
  rejects "services: {temporal-ui: {$1}}" "temporal-ui: $2"
}

proxy_port() {
  printf 'services: {proxy: {ports: !override [%s]}}\n' "$1"
}

rules_pass_local() { render "${local_args[@]}" >"$tmp/local.json" && rules "$tmp/local.json"; }
rules_pass_company() { render "${company_args[@]}" >"$tmp/company.json" && rules "$tmp/company.json"; }

rules_pass_pair() {
  render "${company_args[@]}" --env-file "$pair_env" "${pair[@]}" >"$tmp/pair.json" && rules "$tmp/pair.json"
}
# pair.yaml의 포트도 사설 주소에만
rejects_replication_port_on_any_address() {
  { cat "$pair_env"; echo PG_REPLICATION_ADDRESS=0.0.0.0; } >"$tmp/open.env"
  render "${company_args[@]}" --env-file "$tmp/open.env" "${pair[@]}" >"$tmp/open.json" || return 1
  if rules "$tmp/open.json" 2>"$tmp/err"; then echo "통과함"; return 1; fi
  diff <(printf 'postgres-peer: 외부에 열린 포트: %s\n' 0.0.0.0 0.0.0.0 0.0.0.0 0.0.0.0) "$tmp/err"
}

# haproxy_rejects <설정의 sed 식> <지시어> <범위> <검사가 보는 값>: 두 HAProxy의 설정을 고쳐 라벨까지 맞춘 뒤 규칙을 돌림
haproxy_rejects() {
  render "${company_args[@]}" --env-file "$pair_env" "${pair[@]}" >"$tmp/haproxy.json" || return 2
  local name
  : >"$tmp/want"
  for name in backup-relay postgres-peer; do
    sed "$1" "compose/postgres/${name#postgres-}.cfg" >"$tmp/$name.cfg" || return 2
    ! cmp -s "compose/postgres/${name#postgres-}.cfg" "$tmp/$name.cfg" || { echo "$name: 고친 것이 없음"; return 2; }
    python3 - "$tmp/haproxy.json" "$name" "$tmp/$name.cfg" <<'PY' || return 2
import hashlib, json, sys
path, name, cfg = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    p = json.load(f)
with open(cfg, encoding="utf-8") as f:
    text = f.read()
s = p["services"][name]
h = hashlib.sha256()
for source in sorted(c["source"] for c in s["configs"]):
    c = p["configs"][source]
    if c.get("file", "").endswith(".cfg"):
        c = p["configs"][source] = {"name": c["name"], "content": text.replace("$", "$$")}
    if "file" in c:
        with open(c["file"], "rb") as f:
            content = f.read()
    else:
        content = c["content"].replace("$$", "$").encode()
    h.update(source.encode() + b"\0" + content + b"\0")
s["labels"]["bot-platform.config"] = h.hexdigest()[:12]
with open(path, "w", encoding="utf-8") as f:
    json.dump(p, f)
PY
    echo "$name: haproxy.cfg의 global $2 값이 $3 밖: $4" >>"$tmp/want"
  done
  if rules "$tmp/haproxy.json" 2>"$tmp/err"; then echo "통과함: $1"; return 1; fi
  diff <(LC_ALL=C sort "$tmp/want") <(LC_ALL=C sort "$tmp/err")
}
rejects_haproxy_without_maxconn() {
  haproxy_rejects '/^  maxconn /d' maxconn 64~128 없음 &&
    haproxy_rejects 's/^  maxconn .*/.if false\
&\
.endif/' maxconn 64~128 없음 &&
    haproxy_rejects '/^  maxconn /{h;d;}
/^defaults/{p;g;}' maxconn 64~128 없음
}
rejects_haproxy_maxconn_out_of_range() {
  haproxy_rejects 's/^  maxconn .*/  maxconn 63/' maxconn 64~128 63 &&
    haproxy_rejects 's/^  maxconn .*/  maxconn 129/' maxconn 64~128 129
}
rejects_haproxy_unbounded_threads() {
  haproxy_rejects '/^  nbthread /d' nbthread 1~2 없음 &&
    haproxy_rejects 's/^  nbthread .*/  nbthread 64/' nbthread 1~2 64
}

# 설정을 붙이지 않은 HAProxy
rejects_haproxy_without_config() {
  local image
  image=$(yq '.composeImages[] | select(.name == "haproxy") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
  rejects "services: {temporal-ui: {image: '$image'}}" "temporal-ui: haproxy.cfg의 global maxconn 값이 64~128 밖: 없음
temporal-ui: haproxy.cfg의 global nbthread 값이 1~2 밖: 없음"
}
rejects_missing_healthcheck() { ui 'healthcheck: !reset null' '헬스체크 없음'; }
rejects_disabled_healthcheck() {
  ui 'healthcheck: {disable: true}' '헬스체크 없음' &&
    ui 'healthcheck: !override {test: [NONE]}' '헬스체크 없음' &&
    ui 'healthcheck: !override {interval: 10s}' '헬스체크 없음'
}
rejects_noop_healthcheck() {
  local test
  for test in '[CMD, "true"]' '[CMD, /bin/true]' '"true"' '"exit 0"' '":"' '[CMD-SHELL, "wget -q x || true"]' \
    '[CMD-SHELL, "wget -q x; exit 0"]' '[CMD, sh, -c, "exit 0"]'; do
    ui "healthcheck: {test: $test}" '항상 성공하는 헬스체크' || { echo "$test"; return 1; }
  done
}

rejects_port_on_other_service() {
  ui 'ports: ["127.0.0.1:18080:8080"]' '포트 공개 금지: 18080' && ui 'ports: ["8080"]' '포트 공개 금지: 8080'
}
rejects_profiled_port() {
  rejects "services:
  debug:$good
    profiles: [debug]
    ports: ['8080:8080']" 'debug: 포트 공개 금지: 8080'
}
rejects_proxy_port_without_host_ip() { rejects "$(proxy_port '"443:8443"')" 'proxy: 외부에 열린 포트: 0.0.0.0'; }
rejects_proxy_port_on_any_address() {
  rejects "$(proxy_port '"0.0.0.0:443:8443"')" 'proxy: 외부에 열린 포트: 0.0.0.0' &&
    rejects "$(proxy_port '"[::]:443:8443"')" 'proxy: 외부에 열린 포트: ::'
}
rejects_proxy_port_on_public_address() {
  rejects "$(proxy_port '"203.0.113.10:443:8443"')" 'proxy: 외부에 열린 포트: 203.0.113.10' &&
    rejects "$(proxy_port '"172.32.0.1:443:8443"')" 'proxy: 외부에 열린 포트: 172.32.0.1'
}
accepts_proxy_port_on_loopback() { accepts "$(proxy_port '"127.0.0.1:8443:8443", "[::1]:8443:8443"')"; }
accepts_proxy_port_on_private_address() { accepts "$(proxy_port '"10.0.0.10:443:8443"')"; }

# limit <항목> <문구>: 지운 것과 0을 모두 거부
limit() {
  ui "deploy: {resources: {limits: {$1: !reset null}}}" "$2" && ui "deploy: {resources: {limits: {$1: $3}}}" "$2"
}
rejects_missing_cpus_limit() { limit cpus 'CPU 상한 없음' '"0"'; }
rejects_missing_memory_limit() { limit memory '메모리 상한 없음' '"0"'; }
rejects_missing_pids_limit() { limit pids '프로세스 수 상한 없음' -1; }
rejects_missing_deploy() {
  ui 'deploy: !reset null' $'CPU 상한 없음\ntemporal-ui: 메모리 상한 없음\ntemporal-ui: 프로세스 수 상한 없음'
}

rejects_host_network() { ui 'networks: !reset null, network_mode: host' 'network_mode host 금지'; }
rejects_shared_network() {
  ui 'networks: !reset null, network_mode: "service:pgbouncer"' 'network_mode service:pgbouncer 금지
temporal-ui: depends_on pgbouncer: 헬스 조건 없음'
}
rejects_external_network() { rejects 'networks: {data: {internal: false}}' '네트워크 data: internal 아님'; }
rejects_network_reaching_host() {
  rejects 'networks: {app: {driver_opts: !reset null}}' \
    '네트워크 app: 호스트에 닿을 수 있음(gateway_mode_ipv4가 isolated가 아님)'
}
rejects_edge() { ui 'networks: {edge: {}}' 'edge 네트워크는 proxy만'; }
rejects_backup_network() { ui 'networks: {backup: {}}' 'backup 네트워크는 backup-relay만'; }
rejects_replication_network() {
  rejects 'services: {runtime-pg: {networks: {replication: {}}}}
networks: {replication: {}}' 'runtime-pg: replication 네트워크는 postgres-peer만'
}
rejects_external_network_on_service() { ui 'networks: {egress: {}}' 'egress 네트워크는 egress-* 프록시만'; }
rejects_two_egress_networks() {
  ui 'networks: {egress-worker: {}, egress-guard: {}}' 'egress-* 네트워크가 둘 이상: egress-guard, egress-worker'
}
accepts_one_egress_network() { accepts 'services: {temporal-ui: {networks: {egress-worker: {}}}}'; }
rejects_shared_egress_proxy() {
  rejects 'services: {egress-worker: {networks: {app: {}}}}' \
    'egress-worker: 프록시의 네트워크는 egress와 egress-worker만'
}
rejects_default_network() {
  ui 'networks: !reset null' '네트워크를 지정하지 않음
네트워크 default: internal 아님'
}

rejects_missing_cap_drop() { ui 'cap_drop: !reset null' 'cap_drop ALL 없음'; }
rejects_new_privileges() { ui 'security_opt: !reset null' 'no-new-privileges 없음'; }
rejects_privileged() { ui 'privileged: true' 'privileged·pid·ipc 공유 금지'; }
rejects_host_pid() { ui 'pid: host' 'privileged·pid·ipc 공유 금지'; }
rejects_host_ipc() { ui 'ipc: host' 'privileged·pid·ipc 공유 금지'; }
rejects_docker_socket() {
  local source
  for source in /var/run/docker.sock /var/run / /home/user/.colima/default/docker.sock; do
    ui "volumes: ['$source:/host:ro']" 'docker.sock 마운트 금지' || { echo "$source"; return 1; }
  done
  ui 'use_api_socket: true' 'docker.sock 마운트 금지'
}

rejects_cap_outside_list() {
  local cap
  for cap in ALL SYS_ADMIN NET_ADMIN SYS_PTRACE CAP_CHOWN chown KILL; do
    ui "cap_add: [$cap]" "허용 목록 밖 cap_add: $cap" || { echo "$cap"; return 1; }
  done
}
accepts_base_caps() { accepts 'services: {temporal-ui: {cap_add: [CHOWN, DAC_OVERRIDE, FOWNER, SETGID, SETUID]}}'; }
# company_rejects <python 문장>: 사내 구성의 렌더링 결과 p를 고쳐 규칙을 돌림. 문장이 want에 담은 줄이 모두, 그것만 나와야 함
company_rejects() {
  render "${company_args[@]}" >"$tmp/company.json" || return 2
  python3 - "$1" "$tmp/company.json" "$tmp/mutated.json" "$tmp/want" <<'PY' || return 2
import json, os, sys
code, source, target, expected = sys.argv[1:]
with open(source, encoding="utf-8") as f:
    p = json.load(f)
want = []
exec(code)
assert want, "거부할 것이 없음"
with open(target, "w", encoding="utf-8") as f:
    json.dump(p, f)
with open(expected, "w", encoding="utf-8") as f:
    f.write("".join(line + "\n" for line in want))
PY
  rules "$tmp/mutated.json" 2>"$tmp/err"
  local rc=$?
  [ "$rc" -eq 1 ] || { echo "종료 코드 $rc, 기대값 1"; cat "$tmp/err"; return 1; }
  diff <(LC_ALL=C sort "$tmp/want") <(LC_ALL=C sort "$tmp/err")
}

# DAC_READ_SEARCH는 정한 서비스가 읽기 전용이면서 이 권한 하나만 받을 때
rejects_read_search_without_conditions() {
  local want='pg-audit: 허용 목록 밖 cap_add: DAC_READ_SEARCH'
  rejects 'services: {pg-audit: {read_only: false}}' "$want" &&
    rejects 'services: {pg-audit: {cap_add: !override [DAC_READ_SEARCH, CHOWN]}}' "$want"
}
rejects_read_search_on_other_service() {
  company_rejects '
for name, s in p["services"].items():
    if name != "pg-audit":
        s["read_only"], s["cap_add"] = True, ["DAC_READ_SEARCH"]
        want.append(f"{name}: 허용 목록 밖 cap_add: DAC_READ_SEARCH")
        # cap_add를 갈아 끼우면 Postgres 서버의 KILL도 없어짐
        if name in ("langfuse-pg", "ontology-pg", "runtime-pg", "temporal-pg"):
            want.append(f"{name}: cap_add KILL 없음. init이 Postgres에 종료 신호를 넘기지 못함")'
}
# migration_job <이름> <재시작 정책>: 읽기 전용이고 DAC_READ_SEARCH만 받는 서비스를 temporal-ui가 기다림
migration_job() {
  printf 'services:\n  %s:%s\n    read_only: true\n    cap_add: [DAC_READ_SEARCH]\n' "$1" "${good/unless-stopped/$2}"
  printf '  temporal-ui: {depends_on: {%s: {condition: service_completed_successfully}}}\n' "$1"
}
accepts_read_search_on_migration_job() { accepts "$(migration_job migrate-bot "'no'")"; }
# 설치 작업과, 이름만 migrate-이고 계속 도는 서비스
rejects_read_search_on_other_migrate_service() {
  local want='허용 목록 밖 cap_add: DAC_READ_SEARCH'
  rejects "$(migration_job migrate-install "'no'")" "migrate-install: $want" &&
    rejects "$(migration_job migrate-bot unless-stopped)" "migrate-bot: $want"
}
rejects_security_opt_outside_list() {
  local opt
  for opt in seccomp:unconfined seccomp=unconfined apparmor:unconfined systempaths=unconfined label:disable \
    no-new-privileges:false; do
    ui "security_opt: ['$opt']" "허용 목록 밖 security_opt: $opt" || { echo "$opt"; return 1; }
  done
}

# host_setting <키> <값>
host_setting() { ui "$1: $2" "호스트 권한 설정 금지: $1"; }
rejects_devices() { host_setting devices '["/dev/null:/dev/x"]'; }
rejects_device_cgroup_rules() { host_setting device_cgroup_rules '["c 1:3 mr"]'; }
rejects_gpus() {
  host_setting gpus '[{capabilities: [gpu]}]' &&
    ui 'deploy: {resources: {reservations: {devices: [{capabilities: [gpu]}]}}}' \
      '호스트 권한 설정 금지: deploy.resources.reservations.devices'
}
rejects_host_userns() { host_setting userns_mode host; }
rejects_host_uts() { host_setting uts host; }
rejects_host_cgroup() { host_setting cgroup host && host_setting cgroup_parent /; }
rejects_group_add() { host_setting group_add '["0"]'; }
rejects_volumes_from() { host_setting volumes_from '["container:other"]'; }
rejects_runtime() { host_setting runtime other; }
rejects_sysctls() { host_setting sysctls '{net.core.somaxconn: "1024"}'; }
rejects_lifecycle_hooks() {
  host_setting post_start '[{command: id, privileged: true}]' &&
    host_setting pre_stop '[{command: id, privileged: true}]'
}

# mount <원본>: temporal-ui에 읽기 전용으로 붙였을 때 거부
mount() { ui "volumes: ['$1:/host:ro']" "허용 범위 밖 호스트 마운트: $1"; }
rejects_host_folder_mount() {
  local source
  for source in /etc /root /home/user /srv /srv/bot-platform /srv/bot-platform-other /var/lib/docker/containers \
    /etc/bot-platform/secrets "$PWD/out/secrets" "$PWD"; do
    mount "$source" || { echo "$source"; return 1; }
  done
}
# 사내 구성의 원본과 그 상위·하위 폴더를, 지금 그 원본을 쓰지 않는 모든 서비스에 붙임
rejects_mount_outside_service_paths() {
  company_rejects '
used = {n: {v["source"] for v in s.get("volumes", []) if v["type"] == "bind"} for n, s in p["services"].items()}
listed = set().union(*used.values())
candidates = listed | {os.path.dirname(x) for x in listed} | {x + "/x" for x in listed}
for name, s in p["services"].items():
    others = sorted(candidates - used[name])
    s["volumes"] = [{"type": "bind", "source": x, "target": f"/m/{i}"} for i, x in enumerate(others)]
    want += [f"{name}: 허용 범위 밖 호스트 마운트: {x}" for x in others]'
}
# node-exporter 10, <이름>-backup의 데이터·WAL 8, pg-audit의 컨테이너 로그 1
rejects_read_only_mount_with_write() {
  company_rejects '
for name, s in p["services"].items():
    for v in s.get("volumes", []):
        if v["type"] == "bind" and v.pop("read_only", False):
            want.append(f"{name}: 읽기 전용이 아닌 호스트 마운트: " + v["source"])
assert len(want) == 19, len(want)'
}
# major_folder <키=값>...: 사내 예시 값 뒤에 더해 check를 돌림
major_folder() {
  { cat "$site"; printf '%s\n' "$@"; } >"$tmp/major.env"
  tests/compose.sh check env/company.env "$tmp/major.env" >"$tmp/out.check" 2>"$tmp/err"
}
accepts_major_upgrade_folder() {
  major_folder RUNTIME_PG_DATA=/srv/bot-platform/data/runtime-pg-19 \
    RUNTIME_PG_WAL=/srv/bot-platform/wal/runtime-pg-19 || { cat "$tmp/err"; return 1; }
}
rejects_other_folder_suffix() {
  local source
  for source in runtime-pg-old runtime-pg-19/x runtime-pg-19-19; do
    source=/srv/bot-platform/data/$source
    ! major_folder "RUNTIME_PG_DATA=$source" || { echo "$source 통과"; return 1; }
    diff <(printf "%s: 허용 범위 밖 호스트 마운트: $source\n" node-exporter runtime-pg-backup runtime-pg) \
      <(LC_ALL=C sort "$tmp/err") || return 1
  done
  # 다른 클러스터의 새 폴더
  source=/srv/bot-platform/data/runtime-pg-19
  ! major_folder "ONTOLOGY_PG_DATA=$source" || { echo "$source 통과"; return 1; }
  diff <(printf "%s: 허용 범위 밖 호스트 마운트: $source\n" ontology-pg ontology-pg-backup) "$tmp/err"
}
# 허용한 원본도 정해진 서비스와 읽기 전용 조건이 있음
rejects_docker_log_mount_with_write() {
  rejects "services: {pg-audit: {volumes: ['/var/lib/docker/containers:/var/lib/docker/containers']}}" \
    'pg-audit: 읽기 전용이 아닌 호스트 마운트: /var/lib/docker/containers'
}
rejects_secrets_owner_other_folder() {
  rejects "services: {secrets-owner: {volumes: ['/etc:/secrets']}}" 'secrets-owner: 허용 범위 밖 호스트 마운트: /etc'
}
# config_from <파일>: 저장소 밖으로 판정해야 함. 설정 라벨도 함께 달라지므로 해당 줄만 봄
config_from() {
  with "services: {temporal-ui: {configs: [{source: extra, target: /extra}]}}
configs: {extra: {file: '$1'}}"
  local rc=$?
  if [ "$rc" -ne 1 ] || ! grep -qxF "config extra: 저장소 밖 파일: $1" "$tmp/err"; then
    echo "종료 코드 $rc"; cat "$tmp/err"; return 1
  fi
}
# 저장소 안의 링크가 밖을 가리키는 것도 거부
rejects_config_outside_repo() (
  link=$PWD/tests/fixtures/compose/.outside-$$
  trap 'rm -f "$link"' EXIT
  ln -s /etc/hosts "$link" || exit 1
  config_from /etc/hosts && config_from "$link"
)
rejects_secret_outside_secrets_folder() {
  rejects 'secrets: {edge-tls-key: {file: /etc/hosts}}' 'secret edge-tls-key: 비밀값 폴더 밖 파일: /etc/hosts'
}
# 윈도 파이프처럼 위 검사를 지나는 마운트 종류
rejects_other_mount_type() {
  ui "volumes: [{type: npipe, source: '//./pipe/docker_engine', target: /pipe}]" '허용하지 않는 마운트 종류: npipe'
}
rejects_volume_bound_to_host() {
  local setting
  for setting in 'driver_opts: {type: none, o: bind, device: /etc}' 'driver: local' 'external: true'; do
    rejects "volumes: {valkey-data: {$setting}}" '볼륨 valkey-data: driver·driver_opts·external 금지' ||
      { echo "$setting"; return 1; }
  done
}

rejects_unknown_image() {
  local other
  other=${busybox%?}
  case $busybox in *0) other=${other}1 ;; *) other=${other}0 ;; esac
  ui "image: '$other'" "versions.yaml에 없는 이미지: $other" &&
    ui 'image: "docker.io/library/busybox:1.37.0"' 'versions.yaml에 없는 이미지: docker.io/library/busybox:1.37.0'
}
rejects_build() { ui 'build: {context: .}' 'versions.yaml에 없는 이미지: build'; }

rejects_restart() {
  ui 'restart: always' '재시작 정책이 unless-stopped가 아님' && ui 'restart: "no"' '재시작 정책이 unless-stopped가 아님'
}
rejects_unwaited_one_shot() {
  rejects "services:
  once:${good/restart: unless-stopped/restart: \"no\"}" 'once: 재시작 정책이 unless-stopped가 아님'
}

# !override가 없으면 병합이 옵션을 버려 드라이버 조건을 빼도 거부됨
rejects_other_log_driver() {
  ui 'logging: !override {driver: local, options: {max-size: 10m, max-file: "5"}}' '로그 회전 없음'
}
rejects_unrotated_logs() {
  ui 'logging: {options: {max-size: !reset null}}' '로그 회전 없음' &&
    ui 'logging: {options: {max-file: !reset null}}' '로그 회전 없음'
}

# 값은 메시지에 나오지 않음. 기대한 stderr 전체와 비교하므로 함께 확인됨
rejects_plain_secret() {
  local key
  for key in DB_PASSWORD CLIENT_SECRET GH_TOKEN APP_SALT TLS_PRIVATE_KEY APP_ENCRYPTION_KEY S3_ACCESS_KEY \
    S3_ACCESS_KEY_ID LLM_API_KEY; do
    ui "environment: {$key: leak-me}" "환경 변수에 비밀값: $key" || return 1
  done
  # 값을 적지 않으면 셸에서 넘어옴
  ui 'environment: {DB_PASSWORD: null}' '환경 변수에 비밀값: DB_PASSWORD'
}

rejects_unverified_postgres_tls() {
  local mode
  for mode in disable allow prefer require verify-ca; do
    ui "environment: {PGSSLMODE: $mode}" 'Postgres 접속이 verify-full이 아님: PGSSLMODE' || return 1
  done
  ui 'environment: {DATABASE_URL: "postgres://db/app?sslmode=require"}' 'Postgres 접속이 verify-full이 아님: DATABASE_URL' &&
    accepts 'services: {temporal-ui: {environment: {PGSSLMODE: verify-full}}}'
}

rejects_shared_data_and_wal() {
  rejects 'services: {runtime-pg: {volumes: ["runtime-pg-data:/var/lib/postgresql/wal"]}}' \
    'runtime-pg: 데이터·WAL 볼륨이 나뉘지 않음'
}
# 다른 Postgres의 백업 컨테이너가 같은 볼륨을 붙이는 실수
rejects_backup_of_other_postgres() {
  rejects 'services: {ontology-pg-backup: {volumes: ["runtime-pg-data:/var/lib/postgresql/data:ro"]}}' \
    'ontology-pg-backup: 데이터·WAL 볼륨이 나뉘지 않음
runtime-pg: 데이터·WAL 볼륨이 나뉘지 않음
runtime-pg-backup: 데이터·WAL 볼륨이 나뉘지 않음'
}
rejects_missing_wal_volume() {
  rejects 'services: {runtime-pg: {volumes: !override ["runtime-pg-data:/var/lib/postgresql/data"]}}' \
    'runtime-pg: 데이터·WAL 볼륨이 나뉘지 않음'
}

rejects_postgres_without_init() {
  local name
  for name in langfuse-pg ontology-pg runtime-pg temporal-pg; do
    rejects "services: {$name: {init: !reset null}}" "$name: init: true 없음" &&
      rejects "services: {$name: {init: false}}" "$name: init: true 없음" || return 1
  done
}
rejects_postgres_without_kill() {
  local name
  for name in langfuse-pg ontology-pg runtime-pg temporal-pg; do
    rejects "services: {$name: {cap_add: !override [CHOWN, DAC_OVERRIDE, FOWNER, SETGID, SETUID]}}" \
      "$name: cap_add KILL 없음. init이 Postgres에 종료 신호를 넘기지 못함" || return 1
  done
}

rejects_stale_config_label() {
  cp compose/postgres/entrypoint.sh "$tmp/entrypoint.sh"
  echo '# 바뀜' >>"$tmp/entrypoint.sh"
  local want name lines=
  want=$( (printf 'postgres-entrypoint\0'; cat "$tmp/entrypoint.sh"
    printf '\0postgres-lib\0'; cat compose/postgres/lib.sh; printf '\0') |
    python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:12])')
  for name in langfuse ontology runtime temporal; do
    lines="$lines${lines:+$'\n'}${name}-pg: bot-platform.config 라벨이 설정 내용과 다름. 기대값 $want"
  done
  lines="$lines"$'\n'"config postgres-entrypoint: 저장소 밖 파일: $tmp/entrypoint.sh"
  rejects "configs: {postgres-entrypoint: {file: '$tmp/entrypoint.sh'}}" "$lines"
}

rejects_started_dependency() {
  ui 'depends_on: {temporal: {condition: service_started}}' 'depends_on temporal: 헬스 조건 없음'
}

render_ignores_shell_variables() (
  render "${local_args[@]}" >"$tmp/plain.json" || exit 1
  export RUNTIME_PG_MEMORY=1M PG_INIT=deny
  render "${local_args[@]}" | cmp - "$tmp/plain.json"
)

# max_connections에서 스키마 작업과 관리 접속 몫 10개를 남김
temporal_pool_fits_postgres() {
  render "${local_args[@]}" >"$tmp/pool.json" || return 1
  yq -p=json -oy '.configs.temporal-config.content' "$tmp/pool.json" | sed 's/{{.*}}/x/' >"$tmp/temporal.yaml"
  local pool limit
  pool=$(yq '.persistence.datastores[].sql.maxConns' "$tmp/temporal.yaml" |
    awk '!/^[1-9][0-9]*$/ { exit 1 } { t += $1 } END { print t + 0 }') ||
    { echo "maxConns가 없는 저장소가 있음"; return 1; }
  pool=$((pool * $(yq '.services | length' "$tmp/temporal.yaml")))
  limit=$(yq -p=json -oy '.services.temporal-pg.command[]' "$tmp/pool.json" | sed -n 's/^-cmax_connections=//p')
  if [ "$pool" -eq 0 ] || [ "$pool" -gt $((limit - 10)) ]; then
    echo "연결 상한 ${pool}, max_connections ${limit}"
    return 1
  fi
}

temporal_shards_match_chart() {
  local shards
  shards=$(yq '.configs.temporal-config.content' compose/data.yaml | sed -n 's/^ *numHistoryShards: //p')
  [ -n "$shards" ] &&
    [ "$shards" = "$(yq '.temporal.server.config.persistence.numHistoryShards' charts/bot-platform/values.yaml)" ]
}

pairs() { grep -v -e '^#' -e '^$' "$1"; }
keys() { pairs "$1" | cut -d= -f1; }

env_same_keys() {
  [ -z "$(keys env/local.env | sort | uniq -d)" ] || { echo "두 번 적은 키가 있음"; return 1; }
  diff <(keys env/company.env) <(keys env/local.env)
}
env_values_differ() {
  local same
  same=$(comm -12 <(pairs env/company.env | sort) <(pairs env/local.env | sort))
  [ -z "$same" ] || { echo "값이 같음: $same"; return 1; }
}
env_has_no_secret_keys() {
  ! keys env/company.env | grep -E '(PASSWORD|SECRET|TOKEN|SALT|PRIVATE_KEY|ENCRYPTION_KEY|ACCESS_KEY|ACCESS_KEY_ID|API_KEY)$'
}

# 아직 읽는 Compose 파일이 없어도 되는 키. 읽는 이슈는 계약 문서의 「뒤 작업이 읽는 키」 표
pending='TEMPORAL_HOST CODEC_HOST OIDC_ADMIN_GROUP OIDC_VIEWER_GROUP'

# 주석과 $$를 뺀 보간 자리
interpolations() { sed -e 's/^ *#.*//' -e 's/\$\$//g' compose/*.yaml | grep -oE '\$[^}]*\}?'; }

env_keys_used_or_pending() {
  interpolations | sed -E 's/^\$\{?([A-Za-z0-9_]+).*/\1/' | sort -u >"$tmp/used"
  keys env/local.env | sort >"$tmp/declared"
  [ -s "$tmp/used" ] || { echo "Compose가 읽는 키를 찾지 못함"; return 1; }
  [ -z "$(comm -23 "$tmp/used" "$tmp/declared")" ] ||
    { echo "env에 없는 키:"; comm -23 "$tmp/used" "$tmp/declared"; return 1; }
  comm -13 "$tmp/used" "$tmp/declared" >"$tmp/unused"
  # shellcheck disable=SC2086  # 목록을 단어로 나눔
  comm -23 "$tmp/unused" <(printf '%s\n' $pending | sort) >"$tmp/stray"
  [ ! -s "$tmp/stray" ] || { echo "읽는 곳이 없는 키:"; cat "$tmp/stray"; return 1; }
}
variables_are_required() {
  ! interpolations | grep -vE '^\$\{[A-Z0-9_]+:\?\}$'
}

company_blank_keys_match_site() {
  diff <(pairs env/company.env | sed -n 's/=$//p') <(keys "$site") && ! pairs "$site" | grep '=$'
}
company_without_site_rejected() {
  if render --env-file env/company.env -f compose/compose.yaml >/dev/null 2>"$tmp/err"; then
    echo "렌더링이 성공함"
    return 1
  fi
  # 빈 키가 여럿이면 Compose가 먼저 알리는 키는 실행마다 다를 수 있음
  local named blank
  # 이름이 없을 때 <<<가 만드는 빈 줄이 빈 패턴과 맞지 않게 -n을 먼저 봄
  { named=$(sed -n 's/.*required variable \([A-Z0-9_]*\) is missing a value.*/\1/p' "$tmp/err") && [ -n "$named" ] &&
    blank=$(pairs env/company.env | sed -n 's/=$//p') && grep -qxF "$blank" <<<"$named"; } || { cat "$tmp/err"; return 1; }
}

service_defined_once() {
  yq -N '.services // {} | keys | .[]' compose/*.yaml | sort >"$tmp/names"
  uniq -d "$tmp/names" >"$tmp/twice"
  cat "$tmp/twice"
  [ -s "$tmp/names" ] && [ ! -s "$tmp/twice" ]
}
networks_in_root_only() {
  local found
  found=$(for f in compose/*.yaml; do [ "$(yq 'has("networks")' "$f")" = false ] || echo "$f"; done)
  [ "$found" = compose/compose.yaml ] || { echo "$found"; return 1; }
}
no_dotenv_in_compose_dir() { [ ! -e compose/.env ]; }

# memory_total <env 파일> <상한 MiB>
memory_total() {
  local total
  total=$(pairs "$1" | sed -n 's/^[A-Z_]*_MEMORY=//p' |
    awk '/^[0-9]+G$/ { t += $1 * 1024; next } /^[0-9]+M$/ { t += $1; next } { exit 1 } END { print t + 0 }') || return 1
  echo "$1: ${total}MiB, 상한 $2MiB"
  [ "$total" -gt 0 ] && [ "$total" -le "$2" ]
}
memory_limits_fit_server() { memory_total env/local.env 10240 && memory_total env/company.env 36864; }

check_command() {
  local out
  out=$(tests/compose.sh check env/company.env "$site" 2>&1) || { echo "$out"; return 1; }
  ! tests/compose.sh check env/company.env >/dev/null 2>&1 || { echo "빈 값을 통과시킴"; return 1; }
  out=$(tests/compose.sh check --pair env/company.env "$site" "$pair_env" 2>&1) || { echo "$out"; return 1; }
  { cat "$site"; echo POSTGRES_BACKUP_ENDPOINT_URL=none; } >"$tmp/no-remote.env"
  if tests/compose.sh check env/company.env "$tmp/no-remote.env" >/dev/null 2>"$tmp/err"; then
    echo "원격 저장소 없이 통과시킴"
    return 1
  fi
  diff <(echo '원격 백업 저장소 없음: POSTGRES_BACKUP_ENDPOINT_URL') "$tmp/err" || return 1
  # 두 Postgres가 같은 디스크 경로를 쓰는 실수
  { cat "$site"; echo ONTOLOGY_PG_DATA=/srv/bot-platform/data/runtime-pg/; } >"$tmp/shared.env"
  if tests/compose.sh check env/company.env "$tmp/shared.env" >/dev/null 2>"$tmp/err"; then
    echo "같은 경로를 통과시킴"
    return 1
  fi
  local mount='허용 범위 밖 호스트 마운트: /srv/bot-platform/data/runtime-pg/' split='데이터·WAL 볼륨이 나뉘지 않음'
  diff <(printf '%s\n' "ontology-pg: $mount" "ontology-pg: $split" "ontology-pg-backup: $mount" \
    "ontology-pg-backup: $split" "runtime-pg: $split" "runtime-pg-backup: $split") "$tmp/err"
}

ran=0 failed=0
for t in rules_pass_local rules_pass_company rules_pass_pair rejects_replication_port_on_any_address \
  rejects_haproxy_without_maxconn rejects_haproxy_maxconn_out_of_range rejects_haproxy_unbounded_threads rejects_haproxy_without_config \
  rejects_missing_healthcheck rejects_disabled_healthcheck rejects_noop_healthcheck \
  rejects_port_on_other_service rejects_profiled_port rejects_proxy_port_without_host_ip \
  rejects_proxy_port_on_any_address rejects_proxy_port_on_public_address \
  accepts_proxy_port_on_loopback accepts_proxy_port_on_private_address \
  rejects_missing_cpus_limit rejects_missing_memory_limit rejects_missing_pids_limit rejects_missing_deploy \
  rejects_host_network rejects_shared_network rejects_external_network rejects_network_reaching_host rejects_edge \
  rejects_backup_network rejects_replication_network rejects_external_network_on_service \
  rejects_two_egress_networks accepts_one_egress_network rejects_shared_egress_proxy rejects_default_network \
  rejects_missing_cap_drop rejects_new_privileges rejects_privileged rejects_host_pid rejects_host_ipc \
  rejects_docker_socket rejects_cap_outside_list accepts_base_caps rejects_read_search_without_conditions \
  rejects_read_search_on_other_service accepts_read_search_on_migration_job rejects_read_search_on_other_migrate_service \
  rejects_security_opt_outside_list rejects_devices rejects_device_cgroup_rules rejects_gpus rejects_host_userns \
  rejects_host_uts rejects_host_cgroup rejects_group_add rejects_volumes_from rejects_runtime rejects_sysctls \
  rejects_lifecycle_hooks rejects_host_folder_mount rejects_mount_outside_service_paths \
  rejects_read_only_mount_with_write accepts_major_upgrade_folder rejects_other_folder_suffix rejects_docker_log_mount_with_write \
  rejects_secrets_owner_other_folder rejects_config_outside_repo rejects_secret_outside_secrets_folder \
  rejects_volume_bound_to_host rejects_other_mount_type rejects_unknown_image rejects_build rejects_restart rejects_unwaited_one_shot \
  rejects_other_log_driver rejects_unrotated_logs rejects_plain_secret rejects_unverified_postgres_tls \
  rejects_shared_data_and_wal rejects_backup_of_other_postgres rejects_missing_wal_volume rejects_postgres_without_init rejects_postgres_without_kill \
  rejects_stale_config_label rejects_started_dependency \
  render_ignores_shell_variables temporal_pool_fits_postgres temporal_shards_match_chart \
  env_same_keys env_values_differ env_has_no_secret_keys env_keys_used_or_pending variables_are_required \
  company_blank_keys_match_site company_without_site_rejected \
  service_defined_once networks_in_root_only no_dotenv_in_compose_dir memory_limits_fit_server check_command; do
  ran=$((ran + 1))
  if "$t" >"$tmp/out" 2>&1; then
    echo "ok $t"
  else
    echo "FAIL $t"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
