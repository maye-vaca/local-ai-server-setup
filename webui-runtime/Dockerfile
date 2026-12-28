ARG WEBUI_BASE_IMAGE=ghcr.io/open-webui/open-webui@sha256:2fd7822caace87f6280511ac393ad943eef17abfdf6951b86b39f75c91fdf0c2
FROM ${WEBUI_BASE_IMAGE}
USER root
COPY baseline-hashes.json verify_baseline.py run_tests.py /opt/local-ai-overlay/
RUN python3 /opt/local-ai-overlay/verify_baseline.py
COPY open_webui/ /app/backend/open_webui/
COPY tests/ /opt/local-ai-tests/
RUN python3 -m compileall -q /app/backend/open_webui
LABEL local-ai-server.overlay="cad-context-v2"
