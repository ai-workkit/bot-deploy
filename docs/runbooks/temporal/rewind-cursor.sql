-- 디스패처의 inbox 커서를 since 앞으로 되돌림. 쓰는 때와 순서는 restore.md
-- 사용법: psql -X -v since='2026-12-31 09:00:00+09' -f - <rewind-cursor.sql   (superuser나 표 소유자로)
-- 커서 역행은 트리거가 막으므로 이 트랜잭션 안에서만 끔. 표를 잠그고 있어 다른 세션이 꺼진 상태에서 쓰지 못함
\set ON_ERROR_STOP on
SELECT :'since' ~ '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(\.\d+)?[+-]\d\d(:?\d\d)?$' AS zoned \gset
\if :zoned
\else
DO $$ BEGIN RAISE EXCEPTION 'since 형식: 2026-12-31 09:00:00+09'; END $$;
\endif
-- Temporal은 끝난 실행을 30일 뒤에 지우고, 그 뒤에는 같은 이벤트가 다시 시작됨
SELECT :'since'::timestamptz > now() - interval '29 days' AS kept \gset
\if :kept
\else
DO $$ BEGIN RAISE EXCEPTION 'since가 29일보다 오래됨. 중복 시작을 막는 기록이 지워졌을 수 있음'; END $$;
\endif
BEGIN;
SET LOCAL lock_timeout = '5s';
ALTER TABLE public.inbox_cursor DISABLE TRIGGER inbox_cursor_forward;
SELECT last_id AS was FROM public.inbox_cursor WHERE consumer = 'dispatcher' \gset
UPDATE public.inbox_cursor
   SET last_id = least(last_id, (SELECT min(id) - 1 FROM public.inbox WHERE received_at >= :'since'::timestamptz))
 WHERE consumer = 'dispatcher'
RETURNING :was AS "앞 커서", last_id AS "새 커서",
  (SELECT count(*) FROM public.inbox WHERE id > last_id AND id <= :was) AS "다시 읽을 이벤트";
ALTER TABLE public.inbox_cursor ENABLE TRIGGER inbox_cursor_forward;
COMMIT;
