# 문서와 스크립트에서 superuser로 앱 DB에 psql을 여는 명령을 찾음. tests/roles.sh가 씀
# 출력: <pinned|open> <파일>: <명령>. pinned는 접속 옵션으로 search_path를 pg_catalog로 고정한 것
# superuser: 컨테이너나 실행 사용자 postgres, as_superuser, psql의 사용자 옵션, 접속 문자열, PGUSER
# 앱 DB: -d, --dbname, 옵션이 아닌 인자, 접속 문자열, PGDATABASE로 정한 postgres가 아닌 DB. 변수와 자리표시는 앱 DB로 봄
# PGUSER와 PGDATABASE는 앞줄에서 정한 것도 같은 파일의 뒤 명령에 적용. 앞줄의 PGOPTIONS는 고정으로 보지 않음

# 따옴표 안의 공백과 구분자를 바꿔 셸의 단어 하나가 awk의 단어 하나가 되게 함
function mask(s,   out, part) {
  while (match(s, /'[^']*'|"[^"]*"/)) {
    part = substr(s, RSTART + 1, RLENGTH - 2)
    gsub(/[ \t]/, "\002", part)
    gsub(/[|;&<>#`()]/, "\001", part)
    out = out substr(s, 1, RSTART - 1) part
    s = substr(s, RSTART + RLENGTH)
  }
  return out s
}
# 줄에서 환경 변수의 마지막 값. 셸의 대입, YAML의 키와 {name:, value:}
function env_value(s, name,   value) {
  gsub(/["']/, "", s)
  while (match(s, name "(=|: *|, *value: *)[^ ,}`]+")) {
    value = substr(s, RSTART, RLENGTH)
    s = substr(s, RSTART + RLENGTH)
    sub(name "(=|: *|, *value: *)", "", value)
  }
  return value
}
function set_user(name) { if (name != "") user = name }
# DB 자리의 값. 이름, key=value 접속 문자열, postgres:// 주소
function set_db(value,   n, i, part, query) {
  if (value ~ /^postgres(ql)?:\/\//) {
    sub(/^[^:]*:\/\//, "", value)
    if (match(value, /\?/)) { query = substr(value, RSTART + 1); value = substr(value, 1, RSTART - 1) }
    if (match(value, /@/)) { part = substr(value, 1, RSTART - 1); sub(/:.*/, "", part); set_user(part) }
    db = match(value, /\//) ? substr(value, RSTART + 1) : ""
    n = split(query, part_of, "\001")
  } else if (value ~ /=/) {
    db = ""
    gsub(/\002*=\002*/, "=", value)
    n = split(value, part_of, "\002")
  } else {
    db = value
    return
  }
  for (i = 1; i <= n; i++) {
    part = part_of[i]
    gsub(/["']/, "", part)
    if (part ~ /^dbname=/) db = substr(part, 8)
    if (part ~ /^user=/) set_user(substr(part, 6))
  }
}
# psql 뒤의 인자에서 user와 db를 정함
function read_args(s,   n, i, word, name, value) {
  user = db = ""
  gsub(/\$\([^()]*\)/, "$", s)
  s = mask(s)
  gsub(/<[^<> ]+>/, "$", s)
  gsub(/[0-9]*[<>]+&? *[^ ]+/, "", s)
  sub(/[|;&`)].*| #.*/, "", s)
  n = split(s, words, " ")
  for (i = 1; i <= n; i++) {
    word = words[i]
    if (word ~ /^--./) {
      name = word
      value = ""
      if (match(word, /=/)) { name = substr(word, 1, RSTART - 1); value = substr(word, RSTART + 1) }
      else if (word ~ /^--(command|dbname|field-separator|file|host|log-file|output|port|pset|record-separator|set|table-attr|username|variable)$/) value = words[++i]
      if (name == "--dbname") set_db(value)
      if (name == "--username") set_user(value)
    } else if (match(word, /^-[^cdfhopvFLPRTU]*[cdfhopvFLPRTU]/)) {
      name = substr(word, RLENGTH, 1)
      value = length(word) > RLENGTH ? substr(word, RLENGTH + 1) : words[++i]
      if (name == "d") set_db(value)
      if (name == "U") set_user(value)
    } else if (word !~ /^-/) {
      if (db == "") set_db(word)
      else if (user == "") set_user(word)
    }
  }
}
function report(line,   rest, head, at, super) {
  rest = line
  while (match(rest, /(^|[^A-Za-z0-9_.-])psql([ '"`;|)]|$)/)) {
    at = RSTART + RLENGTH - 1
    if (substr(rest, RSTART + RLENGTH - 4, 4) == "psql") at++
    head = substr(line, 1, length(line) - length(rest) + at - 1)
    rest = substr(rest, at)
    read_args(rest)
    if (user == "") user = env_value(head, "PGUSER")
    if (user == "") user = file_user
    if (db == "") db = env_value(head, "PGDATABASE")
    if (db == "") db = file_db
    gsub(/["']/, "", head)
    super = user == "postgres" || head ~ /(-c|-u|--container|--user)[ =]?postgres([^A-Za-z0-9_-]|$)|(as_superuser|as_postgres) /
    if (super && db != "" && db != "postgres") {
      print (line ~ /PGOPTIONS=.-c search_path=pg_catalog. |as_superuser / ? "pinned" : "open") " " FILENAME ": " line
      return
    }
  }
}

FNR == 1 { held = file_user = file_db = "" }
# 역슬래시로 이은 줄은 한 명령
{ line = held $0 }
/\\$/ { held = substr(line, 1, length(line) - 1); next }
{ held = "" }
line ~ /psql/ { report(line); next }
line ~ /PGUSER/ { file_user = env_value(line, "PGUSER") }
line ~ /PGDATABASE/ { file_db = env_value(line, "PGDATABASE") }
