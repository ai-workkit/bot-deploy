# 공식 이미지에 한국어 형태소 분석(analysis-nori)을 더함. 엔트리포인트와 사용자는 공식 값
# 플러그인은 자바라 두 아키텍처가 같음. 설치는 빌드하는 기계의 아키텍처로 한 번만 함
FROM --platform=$BUILDPLATFORM docker.io/opensearchproject/opensearch:3.10.1@sha256:e4376b22e50c281676aba06a35eefcb28c6481d956ac751c71f2a4551eb4a108 AS plugin
ADD --chmod=644 --checksum=sha256:752033d9318f6983add6d781388c759c969cef3d07032cf79866cba13c10fabc \
  https://artifacts.opensearch.org/releases/plugins/analysis-nori/3.10.1/analysis-nori-3.10.1.zip /tmp/analysis-nori.zip
RUN bin/opensearch-plugin install --batch file:///tmp/analysis-nori.zip

FROM docker.io/opensearchproject/opensearch:3.10.1@sha256:e4376b22e50c281676aba06a35eefcb28c6481d956ac751c71f2a4551eb4a108
LABEL org.opencontainers.image.source=https://github.com/ai-workkit/bot-deploy
COPY --from=plugin /usr/share/opensearch/plugins/analysis-nori /usr/share/opensearch/plugins/analysis-nori
