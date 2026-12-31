-- ontology 저장소의 표 가운데 권한 확인에 쓰는 것
CREATE TABLE service (id text PRIMARY KEY, name text, owner text);
GRANT SELECT ON service TO ontology_api, ontology_analyst;
GRANT SELECT, INSERT (id, name), UPDATE (name) ON service TO ontology_sync_github;

-- 액션 기록. 표 이름과 함수의 실행 권한은 ontology 저장소의 migrations/0004_action_log.sql과 같고 열은 줄임
CREATE TABLE obj_proposal (id int, note text, status text DEFAULT 'pending');
CREATE TABLE obj_approval (id int, note text);
CREATE TABLE obj_execution (id int, note text);
CREATE TABLE obj_outcome (id int, note text);
CREATE TABLE proposal_event (id int, note text);
CREATE TABLE action_ref (id int, note text);
CREATE TABLE action_log (id int, note text);
CREATE TABLE action_log_head (id int, note text);
INSERT INTO action_log_head VALUES (0, '');

-- 객체 표의 이력. ontology 저장소처럼 월 파티션 표이고 파티션은 monthly 스키마에 둠
CREATE SCHEMA monthly;
CREATE TABLE obj_proposal_history (id int, note text) PARTITION BY RANGE (id);
CREATE TABLE obj_approval_history (id int, note text) PARTITION BY RANGE (id);
CREATE TABLE obj_execution_history (id int, note text) PARTITION BY RANGE (id);
CREATE TABLE obj_outcome_history (id int, note text) PARTITION BY RANGE (id);
CREATE TABLE monthly.obj_proposal_history_default PARTITION OF obj_proposal_history DEFAULT;
CREATE TABLE monthly.obj_approval_history_default PARTITION OF obj_approval_history DEFAULT;
CREATE TABLE monthly.obj_execution_history_default PARTITION OF obj_execution_history DEFAULT;
CREATE TABLE monthly.obj_outcome_history_default PARTITION OF obj_outcome_history DEFAULT;

-- 기록을 더하면 연쇄가 한 행 늘고, 제안의 상태는 이벤트를 따라감. 서비스 역할에 없는 권한을 소유자 권한으로 씀
CREATE FUNCTION append_action() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    INSERT INTO public.action_ref VALUES (NEW.id, TG_TABLE_NAME);
    UPDATE public.action_log_head SET id = id + 1;
    INSERT INTO public.action_log SELECT id, TG_TABLE_NAME FROM public.action_log_head;
    RETURN NULL;
END $$;
CREATE FUNCTION project_proposal_status() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    INSERT INTO public.obj_proposal_history SELECT id, status FROM public.obj_proposal WHERE id = NEW.id;
    UPDATE public.obj_proposal SET status = NEW.note WHERE id = NEW.id;
    RETURN NULL;
END $$;
CREATE TRIGGER append_action AFTER INSERT ON obj_proposal FOR EACH ROW EXECUTE FUNCTION append_action();
CREATE TRIGGER append_action AFTER INSERT ON obj_approval FOR EACH ROW EXECUTE FUNCTION append_action();
CREATE TRIGGER append_action AFTER INSERT ON obj_execution FOR EACH ROW EXECUTE FUNCTION append_action();
CREATE TRIGGER append_action AFTER INSERT ON obj_outcome FOR EACH ROW EXECUTE FUNCTION append_action();
CREATE TRIGGER append_action AFTER INSERT ON proposal_event FOR EACH ROW EXECUTE FUNCTION append_action();
CREATE TRIGGER project_proposal_status AFTER INSERT ON proposal_event FOR EACH ROW EXECUTE FUNCTION project_proposal_status();

-- DB 소유자만 실행함
CREATE FUNCTION erase_action(target int) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM FROM public.obj_proposal WHERE id = target FOR UPDATE;
    DELETE FROM public.obj_proposal WHERE id = target;
    DELETE FROM public.obj_approval WHERE id = target;
    DELETE FROM public.obj_execution WHERE id = target;
    DELETE FROM public.obj_outcome WHERE id = target;
    DELETE FROM public.proposal_event WHERE id = target;
    DELETE FROM public.obj_proposal_history WHERE id = target;
    DELETE FROM public.obj_approval_history WHERE id = target;
    DELETE FROM public.obj_execution_history WHERE id = target;
    DELETE FROM public.obj_outcome_history WHERE id = target;
    DELETE FROM public.action_ref WHERE id = target;
    UPDATE public.action_log_head SET id = id + 1;
    INSERT INTO public.action_log SELECT id, 'erase' FROM public.action_log_head;
END $$;
REVOKE ALL ON FUNCTION append_action(), project_proposal_status(), erase_action(int) FROM PUBLIC;

GRANT SELECT, INSERT ON obj_proposal, obj_approval, obj_execution, obj_outcome, proposal_event TO ontology_api;
-- 실수로 준 권한. sql/roles가 거둬야 함
GRANT UPDATE, DELETE, TRUNCATE ON obj_proposal, obj_approval, obj_execution, obj_outcome, proposal_event,
    action_ref, action_log, action_log_head TO PUBLIC, ontology_analyst, ontology_api, ontology_derive, ontology_sync, ontology_export, ontology_backup;
GRANT SELECT, UPDATE (note) ON obj_proposal, obj_approval, obj_execution, obj_outcome, proposal_event,
    action_ref, action_log, action_log_head TO ontology_sync_github;
GRANT UPDATE, DELETE, TRUNCATE ON obj_proposal_history, obj_approval_history, obj_execution_history, obj_outcome_history
    TO PUBLIC, ontology_analyst, ontology_api, ontology_derive, ontology_sync, ontology_export, ontology_backup;
GRANT SELECT, UPDATE (note) ON obj_proposal_history, obj_approval_history, obj_execution_history, obj_outcome_history
    TO ontology_sync_github;
-- 파티션 이름으로 바로 고치는 길도 열어 둠
GRANT USAGE ON SCHEMA monthly TO ontology_analyst, ontology_api, ontology_derive, ontology_sync, ontology_export, ontology_backup, ontology_sync_github;
GRANT SELECT, UPDATE, DELETE, TRUNCATE ON monthly.obj_proposal_history_default, monthly.obj_approval_history_default,
    monthly.obj_execution_history_default, monthly.obj_outcome_history_default
    TO PUBLIC, ontology_analyst, ontology_api, ontology_derive, ontology_sync, ontology_export, ontology_backup, ontology_sync_github;
