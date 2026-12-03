# Slurm on NKS with Slinky — Setup Runbook

Nov 17, 2026 · @Nachiketh Potlapally

## Target environment

All commands run from your Mac against the NKS API server; nothing is installed on the nodes. The cluster is Kubernetes v1.37 and exposes GPUs through DRA, not the classic device plugin.

| Item | Value on this cluster |
| --- | --- |
| GPU nodes | `nks-b60a9fb9-…-placement-0`, `nks-bf5428f5-…-placement-0` (label `nvidia.com/gpu.present=true`) |
| CPU nodes | `nks-efbc8716-…-7btlb-c5bs2-worker`, `nks-efbc8716-…-7btlb-m8r69-worker` |
| GPU exposure | DRA: DeviceClass `gpu.nvidia.com`, one `gpu.nvidia.com` ResourceSlice per B200 node; `nvidia.com/gpu` allocatable is `null` and will stay so |
| DRA API | `resource.k8s.io/v1` |
| GPU operator | Running in namespace `nvidia-platform` (driver + `nvidia-dra-driver-*`) |
| StorageClasses | `nscale-filestorage` (Retain), `openshell-sandbox` (Delete); no default |
| Slinky version | slurm-operator 1.2.4, Slurm 25.11 images |
| Other DeviceClasses | `rdma.nscale.com`, `dra.net` (RDMA/NIC, optional later), `compute-domain-*` (IMEX, not needed on B200 HGX) |

## Step 0 — Prerequisites and pre-flight checks

Helm and kubectl both read the same kubeconfig and talk only to the API server, so install Helm on the Mac and reuse the kubeconfig you already have.

```bash
brew install helm
export KUBECONFIG=~/.kube/nks-config   # whatever file kubectl already uses
kubectl config current-context
helm list -A                           # succeeds = Helm reaches NKS
```

Confirm the facts the values file depends on:

```bash
# GPU nodes and their label
kubectl get nodes -L nvidia.com/gpu.present

# DRA: device class and one slice per B200 node, each with 8 devices
kubectl get deviceclasses | grep gpu.nvidia.com
kubectl get resourceslices -o wide | grep gpu.nvidia.com
SLICE=$(kubectl get resourceslices -o name | grep gpu.nvidia.com | head -1)
kubectl get $SLICE -o jsonpath='{.spec.devices[*].name}{"\n"}' | wc -w          # expect 8
kubectl get $SLICE -o jsonpath='{.spec.devices[0].attributes.productName}{"\n"}'  # expect NVIDIA B200

# Storage class to use for slurmctld state
kubectl get sc

# SSH key for root access to the login node
ssh-keygen -t ed25519 -f ~/.ssh/slurm_nks -N ""
```

If `productName` is not `B200`, change `Gres: ["gpu:B200:8"]` in Step 4 to match.

## Step 1 — Install cert-manager

The operator's admission webhook needs a TLS certificate; cert-manager issues it. Skip this if `kubectl get ns cert-manager` already exists.

```bash
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --namespace cert-manager --create-namespace \
  --set crds.enabled=true

kubectl -n cert-manager rollout status deploy/cert-manager-webhook --timeout=120s
```

## Step 2 — Install the Slurm operator and CRDs

Two charts: the CRDs first, then the operator into its own `slinky` namespace.

```bash
helm install slurm-operator-crds oci://ghcr.io/slinkyproject/charts/slurm-operator-crds \
  --version 1.2.4

helm install slurm-operator oci://ghcr.io/slinkyproject/charts/slurm-operator \
  --version 1.2.4 \
  --namespace slinky --create-namespace
```

Verify: two Running pods and six CRDs.

```bash
kubectl -n slinky get pods -l app.kubernetes.io/instance=slurm-operator
kubectl get crds | grep slinky.slurm.net
```

Expected CRDs: `accountings`, `controllers`, `loginsets`, `nodesets`, `restapis`, `tokens`.

## Step 3 — Namespace and DRA ResourceClaimTemplate

The template tells Kubernetes to hand each slurmd pod every GPU on its node. It must exist in the `slurm` namespace before the chart creates the NodeSet pods.

```bash
kubectl create namespace slurm

kubectl apply -f - <<'EOF'
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: slurm-b200-all-gpus
  namespace: slurm
spec:
  spec:
    devices:
      requests:
        - name: gpus
          exactly:
            deviceClassName: gpu.nvidia.com
            allocationMode: All
EOF

kubectl -n slurm get resourceclaimtemplates
```

## Step 4 — slurm-values.yaml

One GPU NodeSet in DaemonSet mode (one slurmd per B200 node), the control-plane pods pinned to the two CPU nodes, and controller state on `nscale-filestorage`.

```bash
cat > slurm-values.yaml <<'EOF'
# ---------------------------------------------------------------
# Storage: NKS has no StorageClass any more. Both volumes are
# statically provisioned PVCs created before the chart:
#   slurm-controller-state  10Gi RWO  slurmctld save-state
#   slurm-home             200Gi RWX  shared /home on every pod
# ---------------------------------------------------------------
controller:
  persistence:
    enabled: true
    existingClaim: slurm-controller-state   # storageClassName/resources are ignored when set
  extraConfMap:
    GresTypes: "gpu"
  podSpec:
    affinity:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - key: nvidia.com/gpu.present
                  operator: DoesNotExist
    volumes:
      - name: home
        persistentVolumeClaim:
          claimName: slurm-home
  slurmctld:
    volumeMounts:
      - name: home
        mountPath: /home

configFiles:
  gres.conf: |
    AutoDetect=nvidia

nodesets:
  b200:
    enabled: true
    scalingMode: DaemonSet            # exactly one slurmd per matching node
    slurmd:
      resources:
        requests:
          cpu: "16"
          memory: "64Gi"
        claims:
          - name: gpus                # binds the DRA claim to the slurmd container
      volumeMounts:
        - name: home
          mountPath: /home
    extraConfMap:
      Gres: ["gpu:B200:8"]           # must equal the GPU count the claim delivers
    podSpec:
      nodeSelector:
        nvidia.com/gpu.present: "true"
        # kubernetes.io/hostname: <node>   # uncomment to run on one B200 node only
      resourceClaims:
        - name: gpus
          resourceClaimTemplateName: slurm-b200-all-gpus
      volumes:
        - name: home
          persistentVolumeClaim:
            claimName: slurm-home
      tolerations:
        - key: nvidia.com/gpu
          operator: Exists
          effect: NoSchedule

partitions:
  all:
    enabled: true

loginsets:
  slinky:
    enabled: true
    replicas: 1
    podSpec:
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: nvidia.com/gpu.present
                    operator: DoesNotExist
      volumes:
        - name: home
          persistentVolumeClaim:
            claimName: slurm-home
    login:
      volumeMounts:
        - name: home
          mountPath: /home
    service:
      spec:
        type: LoadBalancer            # ClusterIP if NKS gives no external IP

restapi:
  enabled: true

accounting:
  enabled: false                      # see Optional: accounting
EOF
```

Create the controller claim first. It reuses the `slurm-home` share at a subdirectory, with its own `volumeHandle`; the subdirectory must exist before the PV is mounted.

```bash
# create the subdirectory on the share
kubectl -n slurm run mkstate --rm -i --image=busybox --restart=Never \
  --overrides='{"spec":{"volumes":[{"name":"h","persistentVolumeClaim":{"claimName":"slurm-home"}}],"containers":[{"name":"mk","image":"busybox","command":["sh","-c","mkdir -p /h/.slurmctld-state && chmod 700 /h/.slurmctld-state"],"volumeMounts":[{"name":"h","mountPath":"/h"}]}]}}'

kubectl apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolume
metadata:
  name: slurm-controller-state
  labels:
    nscale.com/file-storage-name: slurm-home
spec:
  accessModes:
  - ReadWriteMany
  capacity:
    storage: 10Gi
  claimRef:
    apiVersion: v1
    kind: PersistentVolumeClaim
    name: slurm-controller-state
    namespace: slurm
  csi:
    driver: filestorage.csi.nscale.com
    volumeAttributes:
      filestorage.csi.nscale.com/export-path: /uni-stor-cb171cc8-e502-463e-bad1-0145b9416d3a/a66b691d-b8f7-4fbe-a945-7a2f2e954578/.slurmctld-state
      filestorage.csi.nscale.com/server: 10.124.234.16
    volumeHandle: static:a66b691d-b8f7-4fbe-a945-7a2f2e954578-ctlstate
  mountOptions:
  - remoteports=10.124.234.16-10.124.234.63
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  volumeMode: Filesystem
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: slurm-controller-state
  namespace: slurm
spec:
  storageClassName: ""
  accessModes:
  - ReadWriteMany
  volumeName: slurm-controller-state
  resources:
    requests:
      storage: 10Gi
EOF

kubectl -n slurm get pvc        # slurm-controller-state and slurm-home both Bound
```

If the controller pod later reports `MountVolume.SetUp failed`, the driver does not accept sub-paths; provision a second file storage volume in the Nscale console and use its generated PV instead.

What each choice does:

| Setting | Why |
| --- | --- |
| `scalingMode: DaemonSet` + `nodeSelector` | One slurmd pod on each B200 node, none elsewhere; no replica count to keep in sync |
| `resources.claims` + `podSpec.resourceClaims` | The DRA way to request GPUs; replaces `limits: nvidia.com/gpu` which does not exist on this cluster |
| `Gres: ["gpu:B200:8"]` + `AutoDetect=nvidia` | Slurm registers 8 GPUs per node and verifies them with NVML at slurmd start |
| `nodeAffinity … DoesNotExist` on controller/login | Keeps slurmctld and the login pod off the GPU nodes so no GPU-node CPU is wasted |
| `storageClassName: nscale-filestorage` | The PVC would stay Pending without an explicit class |

## Step 5 — Install the Slurm cluster

```bash
helm install slurm oci://ghcr.io/slinkyproject/charts/slurm \
  --version 1.2.4 \
  --namespace slurm \
  -f slurm-values.yaml \
  --set-file "loginsets.slinky.rootSshAuthorizedKeys=${HOME}/.ssh/slurm_nks.pub"

kubectl -n slurm get pods -w     # Ctrl-C once everything is Running
```

Later changes to the values file go in with the same arguments and `helm upgrade` in place of `helm install`.

## Step 6 — Verify the deployment

```bash
# Pods and where they landed
kubectl -n slurm get pods -o wide

# DRA claims: one per worker pod, both allocated,reserved
kubectl -n slurm get resourceclaims

# Controller state volume bound on nscale-filestorage
kubectl -n slurm get pvc

# NodeSet status from the operator (desired 2, slurmIdle 2)
kubectl -n slurm get nodeset slurm-worker-b200 -o jsonpath='{.status}' | jq

# Login service external IP (may be <pending> if NKS has no LB)
kubectl -n slurm get svc slurm-login-slinky

# Operator logs if anything is stuck
kubectl -n slinky logs deploy/slurm-operator --tail=100
```

| Pod | Ready | Node |
| --- | --- | --- |
| `slurm-controller-0` | 3/3 | a `…-worker` CPU node |
| `slurm-restapi-*` | 1/1 | any |
| `slurm-login-slinky-*` | 1/1 | a `…-worker` CPU node |
| `slurm-worker-b200-*` (×2) | 2/2 | one on each `…-placement-0` node |

## Step 7 — Test Slurm

Start from inside the controller pod; it needs no SSH or load balancer.

```bash
kubectl -n slurm exec -it slurm-controller-0 -- bash -c '
  sinfo
  scontrol show nodes | grep -E "NodeName|Gres="
  srun -N2 hostname
  srun -N1 --gres=gpu:8 nvidia-smi -L
  srun -N2 --gres=gpu:8 bash -c "hostname; nvidia-smi --query-gpu=name --format=csv,noheader | wc -l"
'
```

Expected: `sinfo` lists partition `all` with 2 nodes `idle`; each node shows `Gres=gpu:B200:8`; the last command prints each hostname followed by `8`.

A 2-node, 16-GPU batch job:

```bash
kubectl -n slurm exec slurm-controller-0 -- \
  sbatch -N2 --gres=gpu:8 --wrap="srun nvidia-smi -L | wc -l"
kubectl -n slurm exec slurm-controller-0 -- squeue
kubectl -n slurm exec slurm-controller-0 -- cat slurm-1.out     # expect 16
```

SSH through the login node:

```bash
# With a LoadBalancer IP
SLURM_LOGIN_IP=$(kubectl -n slurm get svc slurm-login-slinky -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
ssh -i ~/.ssh/slurm_nks root@${SLURM_LOGIN_IP}

# Without one
kubectl -n slurm port-forward svc/slurm-login-slinky 2222:22 &
ssh -i ~/.ssh/slurm_nks -p 2222 root@localhost
```

Then inside: `sinfo`, `srun hostname`, `sbatch --wrap="sleep 60"`, `squeue`.

Operator-behaviour checks, once:

```bash
# Cordon a B200 node; its Slurm node should go to DRAIN, then back to IDLE on uncordon
kubectl cordon nks-b60a9fb9-89fe-40a3-a56e-82a07d24469d-placement-0
kubectl -n slurm exec slurm-controller-0 -- sinfo -R
kubectl uncordon nks-b60a9fb9-89fe-40a3-a56e-82a07d24469d-placement-0
```

## Docker build, push and upgrade
```bash
docker build --platform linux/amd64 --progress=plain \                    
  --build-arg SLURM_TAG=26.05.6-ubuntu26.04 \
  -t ghcr.io/nachiketh-code/slinky/slurmd:26.05.6-ubuntu26.04-<TAG> . 2>&1 | tee build.log
docker push ghcr.io/nachiketh-code/slinky/slurmd:26.05.6-ubuntu26.04-<TAG>
helm upgrade slurm oci://ghcr.io/slinkyproject/charts/slurm \        
  --namespace slurm --version 1.2.4 -f slurm-values.yaml
```
where TAG="cmaxN" where N is the docker build revision. Update TAG in slurm-values.yaml file before helm upgrade

## Optional — Accounting with MariaDB

Accounting (`sacct`, fairshare, job history) needs a MariaDB. The mariadb-operator runs one in-cluster on a PVC.

```bash
helm repo add mariadb-operator https://helm.mariadb.com/mariadb-operator && helm repo update
helm install mariadb-operator-crds mariadb-operator/mariadb-operator-crds
helm install mariadb-operator mariadb-operator/mariadb-operator -n mariadb --create-namespace

kubectl apply -f - <<'EOF'
apiVersion: k8s.mariadb.com/v1alpha1
kind: MariaDB
metadata: { name: mariadb, namespace: slurm }
spec:
  rootPasswordSecretKeyRef: { name: mariadb-root, key: password, generate: true }
  username: slurm
  database: slurm_acct_db
  passwordSecretKeyRef: { name: mariadb-password, key: password, generate: true }
  storage: { size: 16Gi, storageClassName: nscale-filestorage }
  myCnf: |
    [mariadb]
    bind-address=*
    default_storage_engine=InnoDB
    binlog_format=row
    innodb_autoinc_lock_mode=2
    innodb_buffer_pool_size=4096M
    innodb_lock_wait_timeout=900
    innodb_log_file_size=1024M
    max_allowed_packet=256M
EOF
```

Then set `accounting.enabled: true` in `slurm-values.yaml` and run the Step 5 command with `helm upgrade`. Verify with `kubectl -n slurm exec slurm-controller-0 -- sacctmgr show cluster`.

## Troubleshooting

| Symptom | Likely cause | Fix |  |
| --- | --- | --- | --- |
| PVC `Pending` | No default StorageClass | `controller.persistence.storageClassName: nscale-filestorage` is set in the values file. If `helm install` fails with `.spec.persistence.size: field not declared in schema`, the size must be `resources.requests.storage`, not `size` |  |
| Worker pod `Pending`, ResourceClaim `pending` | Wrong `deviceClassName` or template not in `slurm` ns | `kubectl -n slurm describe resourceclaim <name>`; confirm `gpu.nvidia.com` and re-apply Step 3 |  |
| Worker pod `Pending`, no claim created | Template name mismatch | `resourceClaimTemplateName` must equal the template's `metadata.name` |  |
| Slurm node `INVAL` or `DOWN` | `Gres` type string disagrees with NVML autodetect | Match `Gres: ["gpu:<productName>:8"]` to the ResourceSlice `productName`; check `kubectl -n slurm logs <worker-pod> -c slurmd` |  |
| `nvidia-smi` fails inside `srun` but Slurm shows Gres | DRA did not inject devices | `kubectl -n slurm exec <worker-pod> -c slurmd -- nvidia-smi -L`; if it fails, check `nvidia-dra-driver-kubelet-plugin` logs in `nvidia-platform` |  |
| Login service `<pending>` external IP | NKS has no LoadBalancer | Use `port-forward` (Step 7) or set `service.spec.type: ClusterIP` |  |
| Controller or login pod `Pending` | CPU nodes tainted | Remove the `nodeAffinity` blocks so they can land on the B200 nodes |  |
| Operator pod restarting | Webhook cert not issued | `kubectl -n slinky describe pod` and `kubectl -n slinky get certificate` |  |

## Teardown

```bash
helm -n slurm uninstall slurm
kubectl -n slurm delete pvc --all
kubectl get pv | grep slurm      # Retain policy leaves PVs behind; delete by name
kubectl -n slurm delete resourceclaimtemplate slurm-b200-all-gpus
helm -n slinky uninstall slurm-operator
helm uninstall slurm-operator-crds
```

## Sources

- [Slinky slurm-operator Installation Guide v1.2.4](https://slinky.schedmd.com/slurm-operator/v1.2.4/installation.html)
- [slurm-operator v1beta1 API reference](https://pkg.go.dev/github.com/SlinkyProject/slurm-operator/api/v1beta1)
- [slurm-operator repository](https://github.com/SlinkyProject/slurm-operator)
- [Kubernetes Dynamic Resource Allocation](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/)

