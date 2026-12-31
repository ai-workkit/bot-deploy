-- ontology DB의 접속과 스키마 권한. DB 소유자가 실행함(docs/design/roles.md)
-- 표와 열의 GRANT는 ontology 저장소의 마이그레이션이 가짐
REVOKE ALL ON DATABASE ontology FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE ontology TO ontology_analyst, ontology_api, ontology_derive, ontology_sync, ontology_export, ontology_backup;
GRANT USAGE ON SCHEMA public TO ontology_analyst, ontology_api, ontology_derive, ontology_sync, ontology_export, ontology_backup,
    ontology_sync_alert, ontology_sync_botdef, ontology_sync_botrun, ontology_sync_catalog, ontology_sync_deploy,
    ontology_sync_doc, ontology_sync_doc_extract, ontology_sync_github, ontology_sync_idp, ontology_sync_incident,
    ontology_sync_issue, ontology_sync_ops_board, ontology_sync_slack;

-- 액션 기록은 추가만 함. 마이그레이션이 권한을 줬어도 거둠. 표에서 거두면 열 권한도 함께 사라짐
-- 상태를 옮기고 연쇄를 잇고 이력을 쓰는 트리거와 erase_action()은 표 소유자의 권한으로 돌아 영향을 받지 않음
-- action_audit에 준 권한은 pgAudit이 그 표의 쓰기를 기록하는 기준. 로그인하는 역할은 이 권한을 쓰지 못함
DO $$
DECLARE
    service_roles text := (SELECT string_agg(quote_ident(rolname), ', ') FROM pg_roles WHERE rolname LIKE 'ontology\_%');
    names text[] := ARRAY['obj_proposal', 'obj_approval', 'obj_execution', 'obj_outcome', 'proposal_event',
                          'action_ref', 'action_log', 'action_log_head',
                          'obj_proposal_history', 'obj_approval_history', 'obj_execution_history', 'obj_outcome_history'];
    missing text;
    journal regclass;
BEGIN
    -- bot-migrate의 기록이 있으면 마이그레이션을 마친 DB라 목록의 표가 모두 있어야 함. 기록을 남긴 서비스의 이름은 보지 않음
    -- 첫 설치에서 마이그레이션 전에 이 파일만 실행한 DB에는 기록이 없어 있는 표만 처리함
    IF to_regclass('bot_migrate.history') IS NOT NULL THEN
        IF EXISTS (SELECT FROM bot_migrate.history) THEN
            SELECT string_agg(name, ', ' ORDER BY name) INTO missing FROM unnest(names) AS name
             WHERE NOT EXISTS (SELECT FROM pg_class
                                WHERE relnamespace = 'public'::regnamespace AND relname = name AND relkind IN ('r', 'p'));
            IF missing IS NOT NULL THEN
                RAISE EXCEPTION '액션 기록 표가 없음: %', missing;
            END IF;
        END IF;
    END IF;
    -- 부모 표의 권한은 파티션에 내려가지 않아 있는 파티션에도 따로 적용함
    FOR journal IN
        WITH parents AS (SELECT oid FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relname = ANY (names))
        SELECT oid::regclass FROM parents
         UNION ALL
        SELECT inhrelid::regclass FROM pg_inherits WHERE inhparent IN (SELECT oid FROM parents)
    LOOP
        EXECUTE format('REVOKE UPDATE, DELETE, TRUNCATE ON %s FROM PUBLIC, %s', journal, service_roles);
        EXECUTE format('GRANT INSERT, UPDATE, DELETE ON %s TO action_audit', journal);
    END LOOP;
END $$;
