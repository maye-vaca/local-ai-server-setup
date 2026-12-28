FROM ghcr.io/open-webui/open-terminal@sha256:348666ae902584b3945156006965034d5e9007548d9f252a53c587c0a316457b AS core

USER root
RUN setcap -r /usr/local/bin/python3-ot \
    && mkdir -p /workspace/cad \
    && chown user:user /workspace/cad
ENV CAD_RUNTIME_SCOPE=core
USER user
WORKDIR /workspace/cad

FROM core AS cad

USER root
COPY requirements.txt /opt/cad-tools/requirements.txt
COPY wheels/ /opt/cad-wheels/
RUN python3 -m venv /opt/cad-venv \
    && /opt/cad-venv/bin/pip install --no-index --find-links=/opt/cad-wheels --no-cache-dir --require-hashes -r /opt/cad-tools/requirements.txt \
    && /opt/cad-venv/bin/pip check
COPY environment-smoke.py /opt/cad-tools/environment-smoke.py
COPY connectivity_smoke.py /opt/cad-tools/connectivity_smoke.py

ENV VIRTUAL_ENV=/opt/cad-venv
ENV PATH="/opt/cad-venv/bin:${PATH}"
ENV CAD_RUNTIME_SCOPE=cad
USER user
WORKDIR /workspace/cad
