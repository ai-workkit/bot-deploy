-- bot-approval의 0005, 0006이 더하는 열. 이 파일이 없는 이미지는 배포가 거부돼야 함
ALTER TABLE approval_approvers ADD COLUMN role_at_decision text NOT NULL DEFAULT '';
ALTER TABLE approval_proposals
    ADD COLUMN rejected_role text NOT NULL DEFAULT '',
    ADD COLUMN delivery_failed_at bigint NOT NULL DEFAULT 0,
    ADD COLUMN decisions_done integer NOT NULL DEFAULT 0,
    ADD COLUMN decision_refusal text NOT NULL DEFAULT '';
