-- runtime-pg의 로그인 역할. superuser의 psql로 실행하고 여러 번 실행해도 결과가 같음(docs/design/roles.md)
-- 쿠버네티스에서는 templates/postgres/roles.yaml이 같은 역할을 만듦
\set ON_ERROR_STOP on
\ir session.sql
-- DB 소유자. 마이그레이션만 씀
\set role runtime
\ir login.sql
\set role bot_approval
\ir login.sql
\set role bot_runtime
\ir login.sql
-- bot-runtime의 프로세스마다 하나. 접속 상한은 values.yaml의 connectionLimit과 같음
\set role bot_gateway
\ir login.sql
ALTER ROLE bot_gateway CONNECTION LIMIT 4;
\set role bot_dispatcher
\ir login.sql
ALTER ROLE bot_dispatcher CONNECTION LIMIT 4;
\set role bot_worker
\ir login.sql
ALTER ROLE bot_worker CONNECTION LIMIT 4;
\set role bot_publisher
\ir login.sql
ALTER ROLE bot_publisher CONNECTION LIMIT 4;
\set role bot_budget_api
\ir login.sql
ALTER ROLE bot_budget_api CONNECTION LIMIT 4;
\set role bot_external_worker
\ir login.sql
ALTER ROLE bot_external_worker CONNECTION LIMIT 4;
-- ontology 저장소의 수집기. inbox를 읽는 쪽이라 ontology-pg가 아니라 여기에 있음
\set role bot_ontology_collector
\ir login.sql
ALTER ROLE bot_ontology_collector CONNECTION LIMIT 4;
