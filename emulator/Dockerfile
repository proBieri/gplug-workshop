# gPlug-Emulator: Berry aus der Tasmota-Quelle (gleiche Version wie auf dem gPlug) + Python.
# Start: docker compose up -d emulator   →  http://localhost:8080/
# Grundlage: Dockerfile von Michael Bieri, proBieri/glue-workshop-smart-energy (MIT).

FROM debian:bookworm-slim AS berry
ARG TASMOTA_REF=v15.3.0
RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates build-essential python3 \
 && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 --branch "${TASMOTA_REF}" --filter=blob:none --sparse \
        https://github.com/arendst/Tasmota.git /src \
 && cd /src \
 && git sparse-checkout set --no-cone \
        /lib/libesp32/berry/ /lib/libesp32/berry_mapping/ \
        /lib/libesp32/berry_int64/ /lib/libesp32/re1.5/ /lib/libesp32/berry_custom/ \
 && cd lib/libesp32/berry \
 # Abweichung vom Gerät: Datei und Zeile bei Laufzeitfehlern (auf dem Gerät nur der Fehlername)
 && sed -i -E 's/^(#define BE_DEBUG_(SOURCE_FILE|RUNTIME_INFO)[[:space:]]+)0/\11/' default/berry_conf.h \
 && make -j"$(nproc)" \
 && install -m 755 berry /usr/local/bin/berry \
 && berry -v

FROM python:3.12-slim-bookworm
COPY --from=berry /usr/local/bin/berry /usr/local/bin/berry
ENV PYTHONUNBUFFERED=1
# Code liegt im Image; das Dateisystem des Emulators kommt als Volume (/emu/fs)
COPY . /emu
WORKDIR /emu
EXPOSE 8080
CMD ["python3", "/emu/server.py"]
