# DevOps Lab

A Flask service with health and Prometheus metrics endpoints. The Helm chart runs two replicas and uses readiness checks to keep healthy pods serving during a rollout.

## Run the local Kubernetes demo

You need a running Docker daemon and the `kind`, `kubectl`, `helm`, and `curl` commands. The first run downloads public base images and Python dependencies. No cloud account or registry credentials are needed.

```bash
git clone https://github.com/tejas-ops/devops-lab.git
cd devops-lab
bash scripts/kind-smoke.sh
```

If you're reviewing a pull request that adds this demo, check out the PR branch before running the script.

The script creates a temporary kind cluster and kubeconfig without changing your default Kubernetes context. It runs pytest through the Dockerfile's test stage, builds and loads the app image locally, then:

1. Deploys the Helm chart and verifies two replicas plus `/health` and `/metrics`.
2. Rolls out an image that isn't loaded and checks for `ErrImageNeverPull`, while verifying both old replicas remain available and the service still answers.
3. Rolls back to the original Helm revision and verifies the original image, two ready replicas, and both endpoints again.

Expect a final `PASS` line. The script attempts to remove its test cluster and temporary files on exit. The separate pull request check runs the same demo in a throwaway cluster on the runner. Neither path pushes an image or deploys to a shared cluster. The existing main-branch CI/CD is separate.
