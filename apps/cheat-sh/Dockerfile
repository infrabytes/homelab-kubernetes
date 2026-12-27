FROM alpine:3.23

RUN apk add --update --no-cache git py3-six py3-pygments py3-yaml py3-gevent \
      libstdc++ py3-colorama py3-requests py3-icu py3-redis sed

WORKDIR /app
COPY . /app
# OEIS creates relative temp dirs; /app stays read-only at runtime.
RUN sed -i 's#mktemp -d oeis\.#mktemp -d /tmp/oeis.#' share/adapters/oeis.sh

# Alpine's Python is externally managed; this disposable image deliberately
# installs upstream's unpinned requirements into its system Python.
RUN apk add --no-cache --virtual build-deps py3-pip g++ python3-dev libffi-dev \
    && pip3 install --break-system-packages --no-cache-dir --upgrade pygments \
    && pip3 install --break-system-packages --no-cache-dir -r requirements.txt \
    && apk del build-deps

RUN mkdir -p /root/.cheat.sh/log/ \
    && python3 lib/fetch.py fetch-all

# Alpine has no grc package; grcat itself is a self-contained Python script.
# Renovate tracks this commit; the image workflow pins the resulting OCI digest.
ARG GRC_COMMIT=f4a579e08d356a3ea00a8c6fda7de84fff5f676a
RUN apk add --update --no-cache \
      py3-jinja2 py3-flask bash gawk bc curl util-linux vim \
    && wget -qO /usr/local/bin/grcat "https://raw.githubusercontent.com/garabik/grc/${GRC_COMMIT}/grcat" \
    && chmod 755 /usr/local/bin/grcat \
    && addgroup -S -g 10001 cheat \
    && adduser -S -D -u 10001 -G cheat -h /home/cheat cheat \
    && mv /root/.cheat.sh /home/cheat/.cheat.sh \
    && chown -R cheat:cheat /home/cheat/.cheat.sh

ENV HOME=/home/cheat
USER 10001:10001
EXPOSE 8002

ENTRYPOINT ["python3", "-u", "/app/bin/srv.py"]
CMD [""]
