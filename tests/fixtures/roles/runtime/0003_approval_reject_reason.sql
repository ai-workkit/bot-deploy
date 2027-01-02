-- bot-approval의 0008이 더하는 열. 이 파일이 없는 이미지는 배포가 거부돼야 함
ALTER TABLE approval_proposals ADD COLUMN rejected_reason text NOT NULL DEFAULT '';
