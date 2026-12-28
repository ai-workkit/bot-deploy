{{- define "bot-platform.image" -}}
{{- $tag := toString .tag -}}
{{- if or (not .repository) (hasPrefix "latest@" $tag) (not (regexMatch "^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}@sha256:[0-9a-f]{64}$" $tag)) -}}
{{- fail (printf "bot-platform: 이미지 %q 태그 %q: <태그>@sha256:<64자리 16진수> 형식이 아님" (toString .repository) $tag) -}}
{{- end -}}
{{- printf "%s:%s" .repository $tag -}}
{{- end -}}

{{- define "bot-platform.validate" -}}
{{- if and .Release.IsUpgrade (not .Values.tags.data) -}}
{{- fail "bot-platform: tags.data=false는 첫 설치에만 씀. 업그레이드에 쓰면 데이터 구성요소가 지워짐" -}}
{{- end -}}
{{- $left := regexFindAll "[A-Za-z0-9-]+\\.invalid" (toJson .Values) -1 | uniq -}}
{{- if $left -}}
{{- fail (printf "bot-platform: 채우지 않은 자리표시자: %s. 회사 값 파일을 -f로 함께 줌" (join ", " $left)) -}}
{{- end -}}
{{- $_ := include "bot-platform.image" .Values.postgres.image -}}
{{- include "bot-platform.validate-replica" . -}}
{{- include "bot-platform.validate-langfuse-deadline" . -}}
{{- end -}}

{{- /* langfuse-web의 배포 제한 시간은 startupProbe가 기다리는 시간보다 길어야 함. 값이 없으면 쿠버네티스 기본 600초 */ -}}
{{- define "bot-platform.validate-langfuse-deadline" -}}
{{- $web := .Values.langfuse.langfuse.web -}}
{{- with $web.startupProbe -}}
{{- if .enabled -}}
{{- $wait := add (int .initialDelaySeconds) (mul (.periodSeconds | default 10 | int) (.failureThreshold | default 30 | int)) -}}
{{- $line := regexFind "(?m)^  progressDeadlineSeconds: [0-9]+$" (toString $web.revisionHistoryLimit) -}}
{{- $deadline := regexFind "[0-9]+$" $line | default "600" | int -}}
{{- if le $deadline (int $wait) -}}
{{- fail (printf "bot-platform: langfuse-web의 progressDeadlineSeconds %d초가 startupProbe가 기다리는 %d초보다 길지 않음. langfuse.langfuse.web.revisionHistoryLimit을 확인" $deadline (int $wait)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* 상대 데이터센터의 쓰기를 따라가는 쪽이면 true, 아니면 빈 문자열 */ -}}
{{- define "bot-platform.standby" -}}
{{- with .Values.postgres.replica -}}
{{- if and .peer (ne .self .primary) -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{- define "bot-platform.validate-replica" -}}
{{- $r := .Values.postgres.replica -}}
{{- if and $r.peer (eq $r.self $r.peer) -}}
{{- fail (printf "bot-platform: postgres.replica.self와 peer가 같음: %s" $r.self) -}}
{{- end -}}
{{- if and $r.peer (not (has $r.primary (list $r.self $r.peer))) -}}
{{- fail (printf "bot-platform: postgres.replica.primary %q는 self %q나 peer %q여야 함" $r.primary $r.self $r.peer) -}}
{{- end -}}
{{- if and $r.isolated (ne $r.isolated $r.peer) -}}
{{- fail (printf "bot-platform: postgres.replica.isolated %q는 상대 데이터센터 %q여야 함" $r.isolated $r.peer) -}}
{{- end -}}
{{- /* 앞선 전환의 확인이 남아 있으면 다음 승격이 확인 없이 통과함 */ -}}
{{- if and (include "bot-platform.standby" .) (or $r.isolated $r.promotionTokens) -}}
{{- fail "bot-platform: 대기 데이터센터에는 postgres.replica.isolated와 promotionTokens를 두지 않음. 승격할 때 primary와 함께 적음" -}}
{{- end -}}
{{- if and (eq (toString .Values.workloads.enabled) "false") (not $r.peer) -}}
{{- fail "bot-platform: workloads.enabled=false는 대기 데이터센터에만 씀. 데이터센터가 하나면 Temporal, Langfuse, OpenSearch가 지워짐" -}}
{{- end -}}
{{- end -}}
