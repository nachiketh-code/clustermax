Docker build and push:
1. build --platform linux/amd64 --progress=plain \                    
   --build-arg SLURM_TAG=26.05.6-ubuntu26.04 \
   -t ghcr.io/nachiketh-code/slinky/slurmd:26.05.6-ubuntu26.04-<TAG> . 2>&1 | tee build.log
2. docker push ghcr.io/nachiketh-code/slinky/slurmd:26.05.6-ubuntu26.04-<TAG>
<TAG> = cmaxN where N = (1,2,3,..)

Helm commands:
1. Helm upgrade to push new image to Slurm cluster
   helm upgrade slurm oci://ghcr.io/slinkyproject/charts/slurm \        
  --namespace slurm --version 1.2.4 -f slurm-values.yaml
