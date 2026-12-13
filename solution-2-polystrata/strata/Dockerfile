# PolyStrata (strata-poly engine) built from source for a GTX 1650 (Turing, sm_75).
# Compiles the engine for compute 7.5 (sm_75). Tested working on a GTX 1650 Mobile, 2026-12-09.
# Note: setup.sh also downloads a ready-made engine that reports sm_75 support (untested here).
#
# Build:  docker compose --profile strata build strata
# Run:    see README.md, section "PolyStrata (strata-poly) for testing"

ARG CUDA_IMAGE=nvidia/cuda:13.5.0-devel-ubuntu24.04
FROM ${CUDA_IMAGE}

ARG POLYSTRATA_REPO=https://github.com/simplexai-labs/PolyStrata.git
ARG POLYSTRATA_REF=v0.2.20-poly.12
# GPU architecture: 75 = GTX 16xx / RTX 20xx (Turing)
ARG CUDA_ARCH=75
# Parallel compile jobs. nvcc uses a lot of RAM per job; 6 is safe on 31 GiB.
ARG BUILD_JOBS=6
# Optional: build the products with llama.cpp's MMQ (dp4a) kernels, as the Reddit poster did.
# OFF = PolyStrata's own kernels (documented default). Set ON if OFF runs badly on the 1650.
ARG STRATA_POLY_MMQ=OFF
ARG LLAMA_CPP_REPO=https://github.com/ggml-org/llama.cpp.git
ARG LLAMA_CPP_REF=master

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential cmake ninja-build git ca-certificates curl \
        python3 python3-venv python3-pip \
    && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 --branch "${POLYSTRATA_REF}" "${POLYSTRATA_REPO}" /opt/PolyStrata

RUN if [ "${STRATA_POLY_MMQ}" = "ON" ]; then \
        git clone --depth 1 --branch "${LLAMA_CPP_REF}" "${LLAMA_CPP_REPO}" /opt/llama.cpp; \
    fi

WORKDIR /opt/PolyStrata

# CUDAARCHS is also read by the engine's CMake, so a later "setup.sh --build" targets sm_75 too.
ENV CUDAARCHS=${CUDA_ARCH}

# Not a documented command (PolyStrata has no build doc); composed from engine/CMakeLists.txt options.
RUN MMQ_FLAGS=""; \
    if [ "${STRATA_POLY_MMQ}" = "ON" ]; then \
        MMQ_FLAGS="-DSTRATA_POLY_MMQ=ON -DSTRATA_GGML_DIR=/opt/llama.cpp"; \
    fi; \
    cmake -S engine -B build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DSTRATA_ENABLE_CUDA=ON \
        -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCH}" \
        -DSTRATA_BUILD_TESTS=OFF \
        ${MMQ_FLAGS} \
    && cmake --build build --target strata-poly -j"${BUILD_JOBS}" \
    && mkdir -p /opt/strata-poly-sm75 terminal/engine-poly \
    && cp build/strata-poly /opt/strata-poly-sm75/ \
    && cp build/strata-poly terminal/engine-poly/ \
    && rm -rf build

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY set-engine-args.py /usr/local/bin/set-engine-args.py
RUN chmod +x /usr/local/bin/entrypoint.sh

# Models, the PLE table and downloads live here (mount a host folder on the NVMe)
VOLUME /data
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
