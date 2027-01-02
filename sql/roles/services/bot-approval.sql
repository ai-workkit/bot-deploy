-- bot-approval 표의 권한. 열 목록의 근거는 bot-approval 저장소의 docs/design/gate-service.md 「서비스 역할 권한」
-- 먼저 모두 거둬 앞 배포가 준 권한이 남지 않게 함
REVOKE ALL ON approval_proposals, approval_approvers FROM bot_approval, bot_runtime, bot_gateway, bot_dispatcher, bot_worker, bot_publisher, bot_budget_api, bot_external_worker, bot_ontology_collector;
GRANT SELECT, INSERT ON approval_proposals, approval_approvers TO bot_approval;
-- 뒤의 셋과 rejected_role은 bot-approval 0006이, rejected_reason은 0008이 더하는 열. 그 전 이미지로 배포하면 여기서 실패하고 앞 배포의 권한이 남음
GRANT UPDATE (rejected_by, rejected_role, rejected_reason, rejected_at, claimed_at, finished_at, run_err, delivery_failed_at, decisions_done, decision_refusal)
    ON approval_proposals TO bot_approval;
