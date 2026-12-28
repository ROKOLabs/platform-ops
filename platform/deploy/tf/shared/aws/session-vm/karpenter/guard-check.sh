#!/bin/sh
# Runs as Karpenter's service account and asks the API server to delete one of
# EKS Auto Mode's NodeClaims as a dry run. Passes only when the guard policy
# refuses. A dry run passes through admission and changes nothing.
set -eu

sa=/var/run/secrets/kubernetes.io/serviceaccount
claims="https://$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT/apis/karpenter.sh/v1/nodeclaims"

call() {
  curl -sS --max-time 20 --cacert "$sa/ca.crt" -H "Authorization: Bearer $(cat "$sa/token")" "$@"
}

claim=$(call -H 'Accept: application/json;as=Table;g=meta.k8s.io;v=v1' \
  "$claims?labelSelector=$AUTO_MODE_LABEL&limit=1" |
  tr -d '\n ' | sed -n 's/.*"cells":\["\([^"]*\)".*/\1/p')
if [ -z "$claim" ]; then
  echo "karpenter-guard: no EKS Auto Mode NodeClaim to try"
  exit 1
fi

# A new policy takes a few seconds to apply.
answer=
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  answer=$(call -X DELETE "$claims/$claim?dryRun=All" | tr -d '\n')
  case "$answer" in
    *"$POLICY_NAME"*"denied request"*)
      echo "karpenter-guard: denied=yes claim=$claim"
      exit 0
      ;;
  esac
  sleep 5
done
echo "karpenter-guard: denied=no claim=$claim answer=$answer"
exit 1
