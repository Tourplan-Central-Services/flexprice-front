#!/usr/bin/env bash
# Deploy flexprice images to AKS (namespace flexprice) in release order:
#
#   flexprice:       1. Postgres migration Job (./migrate, Ent schema) from the new image; must succeed.
#                    2. flexprice-api, flexprice-consumer, flexprice-worker on the new image.
#   flexprice-front: flexprice-front on the new image.
#
# Same pattern as Tourplan-Central-Services/core .github/scripts/aks/deploy-core-aks.sh: runs inside
# `az aks command invoke` (kubectl, jq, bash), because the cluster API only admits allowlisted addresses.
# The manifests (Deployments, env, identities, routes) are owned by cloud-infrastructure; this script only
# moves images: it sets the new tag, which rolls the pods, or recycles the pods when the tag is unchanged.
# ClickHouse migrations and Kafka topics are not handled here.
#
# Usage: deploy-flexprice-aks.sh <acr-login-server> <image-tag> <app,app,...|all>
#   apps: flexprice, flexprice-front
# This file is kept identical in Tourplan-Central-Services/flexprice and flexprice-front.
set -euo pipefail

acr="$1"
tag="$2"
apps="$3"
ns="${FLEXPRICE_NAMESPACE:-flexprice}"
rollout_timeout=900s
migrate_timeout=1800

backend_deployments=(flexprice-api flexprice-consumer flexprice-worker)

selected() {
  [[ "$apps" == "all" ]] && return 0
  [[ ",$apps," == *",$1,"* ]]
}

# Point the Deployment at <image>; the image change rolls its pods. When it already runs that
# image (a by-hand rerun), set image changes nothing, so recycle the pods instead.
set_image() {
  local deployment="$1" image="$2" current
  current="$(kubectl -n "$ns" get "deployment/$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  if [[ "$current" == "$image" ]]; then
    echo "deploy: $deployment already on $image; recycling its pods"
    kubectl -n "$ns" rollout restart "deployment/$deployment"
  else
    echo "deploy: $deployment -> $image"
    kubectl -n "$ns" set image "deployment/$deployment" "*=$image"
  fi
}

wait_rollout() {
  local deployment="$1"
  if ! kubectl -n "$ns" rollout status "deployment/$deployment" --timeout="$rollout_timeout"; then
    echo "deploy: $deployment did not become ready; rolling it back" >&2
    kubectl -n "$ns" rollout undo "deployment/$deployment" || true
    return 1
  fi
}

# One Job, cloned from the live flexprice-api Deployment's pod (service account, env, config volumes),
# on the new image, running ./migrate, without probes or ports.
migrate_postgres() {
  local image="$1" short="${tag:0:12}" run="${EPOCHSECONDS:-$RANDOM}" job status
  job="$(printf 'flexprice-migrate-%s-%s' "$short" "$run" | cut -c1-63)"
  echo "migrate: $job with $image"
  kubectl -n "$ns" get deployment flexprice-api -o json |
    jq --arg name "$job" --arg img "$image" --arg tag "$tag" '
      {
        apiVersion: "batch/v1",
        kind: "Job",
        metadata: {
          name: $name,
          namespace: .metadata.namespace,
          labels: {
            "app.kubernetes.io/name": "flexprice-migrate",
            "app.kubernetes.io/part-of": "flexprice"
          },
          annotations: { "flexprice.tourplan.net/image-tag": $tag }
        },
        spec: {
          backoffLimit: 0,
          ttlSecondsAfterFinished: 604800,
          template: {
            metadata: {
              labels: ((.spec.template.metadata.labels // {})
                | with_entries(select(.key | startswith("azure.workload.identity")))
                + { "app.kubernetes.io/name": "flexprice-migrate" })
            },
            spec: (.spec.template.spec
              | .restartPolicy = "Never"
              | del(.initContainers)
              | .containers = [ .containers[0]
                  | .name = "migrate"
                  | .image = $img
                  | .command = ["./migrate"]
                  | .args = ["--timeout", "300"]
                  | del(.ports, .readinessProbe, .livenessProbe, .startupProbe) ])
          }
        }
      }' | kubectl apply -f -

  local deadline=$((SECONDS + migrate_timeout))
  while :; do
    status="$(kubectl -n "$ns" get "job/$job" -o jsonpath='{.status.succeeded}/{.status.failed}')"
    case "$status" in
      1/*) break ;;
      */1) kubectl -n "$ns" logs "job/$job" --tail=80 || true
           echo "migrate: failed; the flexprice images are not swapped" >&2
           return 1 ;;
    esac
    if ((SECONDS > deadline)); then
      echo "migrate: still running after ${migrate_timeout}s" >&2
      return 1
    fi
    sleep 10
  done
  kubectl -n "$ns" logs "job/$job" --tail=40 || true
}

if selected flexprice; then
  migrate_postgres "$acr/flexprice:$tag"
  for d in "${backend_deployments[@]}"; do set_image "$d" "$acr/flexprice:$tag"; done
  for d in "${backend_deployments[@]}"; do wait_rollout "$d"; done
fi

if selected flexprice-front; then
  set_image flexprice-front "$acr/flexprice-front:$tag"
  wait_rollout flexprice-front
fi

echo "deploy: done ($tag)"
