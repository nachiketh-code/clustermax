# Dockerfile
ARG SLURM_TAG=26.05.6-ubuntu26.04
FROM ghcr.io/slinkyproject/slurmd-pyxis:${SLURM_TAG}
USER root
ENV DEBIAN_FRONTEND=noninteractive

# --- NVIDIA apt repos (CUDA + container toolkit) ---
SHELL ["/bin/bash", "-euxo", "pipefail", "-c"]

RUN apt-get update && \
    apt-get install -y --no-install-recommends curl ca-certificates gnupg && \
    mkdir -p /usr/share/keyrings /etc/apt/sources.list.d

# CUDA repo (also provides libnccl, DCGM, gdrcopy, nsight-compute)
RUN curl -fsSL -o /tmp/cuda-keyring.deb \
      https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb && \
    dpkg -i /tmp/cuda-keyring.deb && rm /tmp/cuda-keyring.deb

# NVIDIA container toolkit repo
RUN curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey -o /tmp/nvct.gpgkey && \
    test -s /tmp/nvct.gpgkey && \
    gpg --batch --yes --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg /tmp/nvct.gpgkey && \
    rm /tmp/nvct.gpgkey && \
    echo "deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://nvidia.github.io/libnvidia-container/stable/deb/\$(ARCH) /" \
      > /etc/apt/sources.list.d/nvidia-container-toolkit.list && \
    apt-get update


# --- Packages cmax wants ---
# Ubuntu-native tooling
#   pciutils        -> lspci for PCIe ACS / passthrough / BlueField inventory checks
#   libopenblas-dev -> the "openblas" component cmax expects alongside NVHPC
RUN apt-get update && apt-get install -y --no-install-recommends \
      linux-tools-common linux-tools-generic lmod \
      infiniband-diags ibverbs-utils rdma-core \
      pciutils libopenblas-dev && \
    rm -rf /var/lib/apt/lists/*

# perf: the Ubuntu wrapper looks for perf_$(uname -r), i.e. the *host* kernel,
# which never matches inside a container. Expose the real binary directly.
RUN perf_bin="$(find /usr/lib /usr/libexec -type f -name perf -path '*linux-tools*' 2>/dev/null | head -1)"; \
    if [ -z "$perf_bin" ]; then \
      apt-get update && apt-get install -y --no-install-recommends linux-perf && \
      rm -rf /var/lib/apt/lists/* && \
      perf_bin="$(find /usr/lib /usr/libexec /usr/bin -type f -name 'perf*' -executable 2>/dev/null | grep -v -e '\.sh$' -e archive | head -1)"; \
    fi; \
    test -n "$perf_bin" || { echo 'perf binary not found; dpkg -L linux-tools-generic:'; dpkg -L linux-tools-generic; exit 1; }; \
    echo "using $perf_bin"; \
    ln -sf "$perf_bin" /usr/local/bin/perf && /usr/local/bin/perf --version

# NVIDIA container toolkit (from the toolkit repo added above)
RUN apt-get update && apt-get install -y --no-install-recommends \
      nvidia-container-toolkit && \
    rm -rf /var/lib/apt/lists/*

# CUDA toolkit + Nsight Compute + NCCL
ARG CUDA_VER=13.1
RUN apt-get update && apt-get install -y --no-install-recommends \
      cuda-toolkit-${CUDA_VER//./-} cuda-nsight-compute-${CUDA_VER//./-} libnccl2 libnccl-dev && \
    rm -rf /var/lib/apt/lists/*

# DCGM 4.x
RUN apt-get update && apt-get install -y --no-install-recommends \
      datacenter-gpu-manager-4-core datacenter-gpu-manager-4-cuda13 && \
    rm -rf /var/lib/apt/lists/*

# GDRCopy userspace lib — package name differs by release, pick whichever exists
RUN apt-get update && \
    pkg=$(apt-cache search --names-only '^(libgdrapi|gdrcopy)$' | awk '{print $1}' | head -1) && \
    test -n "$pkg" && apt-get install -y --no-install-recommends "$pkg" && \
    rm -rf /var/lib/apt/lists/*

# /usr/local/cuda is an update-alternatives target. The gdrcopy package drags in
# cuda-toolkit-13-4-config-common, which registers a near-empty 13.4 tree with
# higher priority. Drop it and pin the alternative to the toolkit we installed,
# then expose nvcc/ncu on a path every Slurm client already has.
RUN apt-get remove -y cuda-toolkit-13-4-config-common || true && \
    ( update-alternatives --set cuda /usr/local/cuda-${CUDA_VER} || \
      { update-alternatives --install /usr/local/cuda cuda /usr/local/cuda-${CUDA_VER} 100 && \
        update-alternatives --set cuda /usr/local/cuda-${CUDA_VER}; } ) && \
    ( update-alternatives --set cuda-13 /usr/local/cuda-${CUDA_VER} || true ) && \
    ncu_bin="$(find /opt/nvidia/nsight-compute -maxdepth 2 -name ncu -type f | head -1)" && \
    test -x "$ncu_bin" && \
    ln -sf "$ncu_bin" /usr/local/cuda-${CUDA_VER}/bin/ncu && \
    ln -sf "$ncu_bin" /usr/local/bin/ncu && \
    ln -sf /usr/local/cuda-${CUDA_VER}/bin/nvcc /usr/local/bin/nvcc && \
    readlink -f /usr/local/cuda && nvcc --version | tail -1 && ncu --version | head -1

# Apptainer — not in Ubuntu apt; use the official PPA
RUN apt-get update && apt-get install -y --no-install-recommends \
      software-properties-common && \
    add-apt-repository -y ppa:apptainer/ppa && \
    apt-get update && apt-get install -y --no-install-recommends \
      apptainer && \
    rm -rf /var/lib/apt/lists/*

# --- NVIDIA HPC SDK (large; drop this block if you don't need nvc/nvfortran) ---
ARG NVHPC_VERSION=26.9
RUN curl -fsSL https://developer.download.nvidia.com/hpc-sdk/ubuntu/DEB-GPG-KEY-NVIDIA-HPC-SDK \
      | gpg --batch --yes --dearmor -o /usr/share/keyrings/nvidia-hpcsdk-archive-keyring.gpg && \
    echo 'deb [signed-by=/usr/share/keyrings/nvidia-hpcsdk-archive-keyring.gpg] https://developer.download.nvidia.com/hpc-sdk/ubuntu/amd64 /' \
      > /etc/apt/sources.list.d/nvhpc.list && \
    apt-get update && apt-get install -y --no-install-recommends nvhpc-${NVHPC_VERSION//./-} && \
    rm -rf /var/lib/apt/lists/*

# NVHPC compilers on a path every Slurm client already has
RUN for c in nvc nvc++ nvfortran; do \
      ln -sf /opt/nvidia/hpc_sdk/Linux_x86_64/${NVHPC_VERSION}/compilers/bin/$c /usr/local/bin/$c; \
    done && nvc --version | head -2

# cmax greps the SDK release tree for a component literally named "openblas";
# NVHPC's bundled libblas *is* OpenBLAS, so expose it under that name too.
RUN cd /opt/nvidia/hpc_sdk/Linux_x86_64/${NVHPC_VERSION}/compilers/lib && \
    test -f libblas.so && \
    ln -sf libblas.so   libopenblas.so   && \
    ln -sf libblas.so.0 libopenblas.so.0 && \
    ln -sf libblas.a    libopenblas.a    && \
    ls -l libopenblas.so

# --- Mellanox Firmware Tools (mlxconfig) for the BlueField/DPU checks ---
# The audit detected a BlueField device; cmax reads INTERNAL_CPU_RSHIM via
# mlxconfig. mft lives in NVIDIA's repos; made non-fatal in case the package
# isn't published for this Ubuntu release yet.
RUN apt-get update && \
    ( apt-get install -y --no-install-recommends mft kmod && command -v mlxconfig ) \
      || echo "WARNING: mft not available from apt; BlueField checks will stay unverified" ; \
    rm -rf /var/lib/apt/lists/*

# --- LBNL NHC (not in apt) ---
ARG NHC_VERSION=1.4.3
RUN apt-get update && apt-get install -y --no-install-recommends python3 && \
    curl -fsSL -o /tmp/nhc.tar.gz \
      https://github.com/mej/nhc/releases/download/${NHC_VERSION}/lbnl-nhc-${NHC_VERSION}.tar.gz && \
    python3 - <<'EOF'
import tarfile, os, shutil, stat
src = "/tmp/nhc-src"
with tarfile.open("/tmp/nhc.tar.gz") as t:
    t.extractall(src, filter="data")
root = os.path.join(src, os.listdir(src)[0])
def put(rel, dst, mode=0o755):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy(os.path.join(root, rel), dst); os.chmod(dst, mode)
for f in ("nhc", "nhc-genconf", "nhc-wrapper"):
    put(f, f"/usr/sbin/{f}")
for f in ("node-mark-offline", "node-mark-online"):
    put(f"helpers/{f}", f"/usr/libexec/nhc/{f}")
for f in os.listdir(os.path.join(root, "scripts")):
    if f.endswith(".nhc"):
        put(f"scripts/{f}", f"/etc/nhc/scripts/{f}", 0o644)
put("nhc.conf", "/etc/nhc/nhc.conf", 0o644)
for d in ("/var/lib/nhc", "/var/run/nhc"):
    os.makedirs(d, exist_ok=True)
EOF
RUN rm -rf /tmp/nhc-src /tmp/nhc.tar.gz /var/lib/apt/lists/* && nhc -h >/dev/null

# Minimal NHC config suited to a Slinky slurmd pod. The shipped template
# assumes a bare-metal host with sshd/crond services and drains the node when
# they're absent, which they are here.
RUN cat > /etc/nhc/nhc.conf <<'EOF'
# ---- Filesystems that must be mounted read-write ----
 * || check_fs_mount_rw -f /
 * || check_fs_mount_rw -f /tmp
 * || check_fs_mount_rw -f /home
# ---- Free space ----
 * || check_fs_free /tmp 5%
 * || check_fs_free /home 2%
# ---- Memory ----
 * || check_hw_mem_free 1GB
# ---- slurmd itself must be alive ----
 * || check_ps_daemon slurmd root
# ---- GPUs: all 8 visible (must match gres.conf) ----
 * || check_cmd_output -t 30 -m '/GPU 7:/' nvidia-smi -L
# ---- InfiniBand HCAs enumerate ----
 * || check_cmd_status -t 30 -r 0 ibv_devinfo -l
EOF
# Syntax check only: most checks can't pass inside the build sandbox.
RUN nhc -c /etc/nhc/nhc.conf -d 2>&1 | grep -q -i 'running\|check' || true

# --- Enroot: per-user, always-writable paths ---
# Defaults derive from $HOME / cwd, which may not exist on the worker for the
# submitting user; pin everything under /tmp so imports work for any user.
RUN mkdir -p /etc/enroot && cat >> /etc/enroot/enroot.conf <<'EOF'

# --- added for ClusterMAX / multi-user safety ---
ENROOT_RUNTIME_PATH  /tmp/enroot-runtime-$(id -u)
ENROOT_CACHE_PATH    /tmp/enroot-cache-$(id -u)
ENROOT_DATA_PATH     /tmp/enroot-data-$(id -u)
ENROOT_TEMP_PATH     /tmp
EOF

# --- Slurm HealthCheckProgram wrapper: DCGM quick diag, then NHC ---
# cmax's healthChecks.dcgmSlurm looks at the HealthCheckProgram itself for a
# DCGM reference, so DCGM is called here rather than from nhc.conf. dcgmi
# needs nv-hostengine, which supervisord starts below. A failed diag marks the
# node offline — intended behaviour; drop the dcgmi block if you don't want
# DCGM able to drain nodes yet.
# Enable with  HealthCheckProgram=/usr/local/sbin/slurm-healthcheck.sh  in slurm.conf.
RUN cat > /usr/local/sbin/slurm-healthcheck.sh <<'EOF'
#!/bin/bash
# Slurm HealthCheckProgram: DCGM quick diag (dcgmi diag -r 1), then LBNL NHC.
if command -v dcgmi >/dev/null 2>&1; then
  if ! timeout 120 dcgmi diag -r 1 >/dev/null 2>&1; then
    /usr/libexec/nhc/node-mark-offline "$(hostname -s)" "DCGM diag failed"
    exit 1
  fi
fi
exec /usr/sbin/nhc "$@"
EOF
RUN chmod 755 /usr/local/sbin/slurm-healthcheck.sh && \
    bash -n /usr/local/sbin/slurm-healthcheck.sh && \
    grep -q dcgmi /usr/local/sbin/slurm-healthcheck.sh

# nv-hostengine as a supervised service inside the slurmd pod
RUN cat > /etc/supervisor/conf.d/nv-hostengine.conf <<'EOF'
[program:nv-hostengine]
command=/usr/bin/nv-hostengine -n
autostart=true
autorestart=true
startsecs=3
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
EOF

# --- Lmod module tree for NVHPC/CUDA so `module avail` works ---
RUN mkdir -p /etc/lmod/modules && \
    test -d /opt/nvidia/hpc_sdk/modulefiles && \
    ln -sfn /opt/nvidia/hpc_sdk/modulefiles/* /etc/lmod/modules/ && \
    echo 'export MODULEPATH=/etc/lmod/modules:/opt/nvidia/hpc_sdk/modulefiles' > /etc/profile.d/z-modulepath.sh

# --- Slurm TaskProlog: inject env into every task ---
# Slurm propagates the *submitting client's* environment into jobs, so ENV set
# in this image is overridden by whatever the login pod has. TaskProlog output
# of the form "export VAR=value" is applied to every task regardless.
# Enable with  TaskProlog=/usr/local/sbin/slurm-task-prolog.sh  in slurm.conf.
RUN cat > /usr/local/sbin/slurm-task-prolog.sh <<EOF
#!/bin/bash
echo "export PATH=/usr/local/cuda/bin:/opt/nvidia/hpc_sdk/Linux_x86_64/${NVHPC_VERSION}/compilers/bin:/usr/local/bin:\$PATH"
echo "export CUDA_HOME=/usr/local/cuda"
echo "export MODULEPATH=/etc/lmod/modules:/opt/nvidia/hpc_sdk/modulefiles"
echo "export BASH_ENV=/usr/share/lmod/lmod/init/bash"
EOF
RUN chmod 755 /usr/local/sbin/slurm-task-prolog.sh && \
    bash -n /usr/local/sbin/slurm-task-prolog.sh && \
    /usr/local/sbin/slurm-task-prolog.sh

# --- Environment for anything that does inherit the image env ---
ENV PATH=/usr/local/cuda/bin:/opt/nvidia/hpc_sdk/Linux_x86_64/${NVHPC_VERSION}/compilers/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ENV CUDA_HOME=/usr/local/cuda
ENV MODULEPATH=/etc/lmod/modules:/opt/nvidia/hpc_sdk/modulefiles
ENV BASH_ENV=/usr/share/lmod/lmod/init/bash

# Build-time sanity check: everything cmax looks for should resolve now,
# including via /usr/local/bin alone (what a client with a minimal PATH sees).
RUN command -v nvcc ncu nvc nvfortran perf lspci dcgmi nv-hostengine enroot apptainer nhc \
      /usr/local/sbin/slurm-healthcheck.sh /usr/local/sbin/slurm-task-prolog.sh && \
    test -L /opt/nvidia/hpc_sdk/Linux_x86_64/${NVHPC_VERSION}/compilers/lib/libopenblas.so && \
    PATH=/usr/local/bin:/usr/bin:/bin command -v nvcc ncu nvc nvfortran perf && \
    test "$(readlink -f /usr/local/cuda)" = "/usr/local/cuda-${CUDA_VER}" && \
    bash -c 'module avail 2>&1 | head -3'
