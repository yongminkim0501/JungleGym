#!/usr/bin/env bash
# CloudBlocks shared deployment script
# Used identically by GitHub Actions, Jenkins, or any CI runner.
#
# Required environment variables:
#   AWS_REGION           AWS region (e.g. ap-northeast-2)
#   ECR_REPOSITORY       Full ECR repository URI (e.g. 123456789012.dkr.ecr.ap-northeast-2.amazonaws.com/cloudblocks-xxxx-app)
#   COMPUTE_TARGET       "ecs" or "ec2"
#
# Optional / mode-specific environment variables:
#   IMAGE_TAG            Image tag (defaults to GITHUB_SHA, GIT_COMMIT, or timestamp)
#   ECS_CLUSTER          Required when COMPUTE_TARGET=ecs
#   ECS_SERVICE          Required when COMPUTE_TARGET=ecs
#   ECS_CONTAINER_NAME   Container name in task definition (default: app)
#   EC2_DEPLOY_TAG       Required when COMPUTE_TARGET=ec2 (CloudBlocksDeployTarget tag value)
#   CONTAINER_PORT       App port when COMPUTE_TARGET=ec2 (default: 80)

set -euo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
: "${ECR_REPOSITORY:?ECR_REPOSITORY is required}"
: "${COMPUTE_TARGET:?COMPUTE_TARGET must be ecs or ec2}"

RAW_TAG="${IMAGE_TAG:-${GITHUB_SHA:-${GIT_COMMIT:-$(date +%Y%m%d%H%M%S)}}}"
SHORT_TAG="${RAW_TAG:0:12}"
ECR_REGISTRY="${ECR_REPOSITORY%%/*}"
IMAGE_URI="${ECR_REPOSITORY}:${SHORT_TAG}"

echo "[cloudblocks] target=${COMPUTE_TARGET} region=${AWS_REGION} image=${IMAGE_URI}"

# 1. Authenticate Docker to Amazon ECR
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$ECR_REGISTRY"

# 2. Build & push container image (linux/amd64 for Fargate & x86_64 EC2)
docker build \
  --platform linux/amd64 \
  --build-arg COMMIT_SHA="$SHORT_TAG" \
  -t "$IMAGE_URI" \
  -t "${ECR_REPOSITORY}:latest" \
  .

docker push "$IMAGE_URI"
docker push "${ECR_REPOSITORY}:latest"

# 3. Roll out to the selected compute target
case "$COMPUTE_TARGET" in
  ecs)
    : "${ECS_CLUSTER:?ECS_CLUSTER is required for COMPUTE_TARGET=ecs}"
    : "${ECS_SERVICE:?ECS_SERVICE is required for COMPUTE_TARGET=ecs}"
    ECS_CONTAINER_NAME="${ECS_CONTAINER_NAME:-app}"

    echo "[cloudblocks] Fetching active task definition for ${ECS_CLUSTER}/${ECS_SERVICE}..."
    CURRENT_TD_ARN="$(aws ecs describe-services \
      --region "$AWS_REGION" \
      --cluster "$ECS_CLUSTER" \
      --services "$ECS_SERVICE" \
      --query 'services[0].taskDefinition' \
      --output text)"

    aws ecs describe-task-definition \
      --region "$AWS_REGION" \
      --task-definition "$CURRENT_TD_ARN" \
      --query 'taskDefinition' \
      --output json > /tmp/cb-td.json

    if command -v jq >/dev/null 2>&1; then
      jq --arg img "$IMAGE_URI" --arg cname "$ECS_CONTAINER_NAME" '
        del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities, .registeredAt, .registeredBy, .deregisteredAt)
        | .containerDefinitions = (.containerDefinitions | map(if .name == $cname then .image = $img else . end))
      ' /tmp/cb-td.json > /tmp/cb-td-new.json
    else
      python3 - "$IMAGE_URI" "$ECS_CONTAINER_NAME" <<'PY'
import json, sys
img, cname = sys.argv[1], sys.argv[2]
with open('/tmp/cb-td.json', 'r', encoding='utf-8') as f:
    td = json.load(f)
for k in ['taskDefinitionArn', 'revision', 'status', 'requiresAttributes', 'compatibilities', 'registeredAt', 'registeredBy', 'deregisteredAt']:
    td.pop(k, None)
for c in td.get('containerDefinitions', []):
    if c.get('name') == cname:
        c['image'] = img
with open('/tmp/cb-td-new.json', 'w', encoding='utf-8') as f:
    json.dump(td, f)
PY
    fi

    NEW_TD_ARN="$(aws ecs register-task-definition \
      --region "$AWS_REGION" \
      --cli-input-json file:///tmp/cb-td-new.json \
      --query 'taskDefinition.taskDefinitionArn' \
      --output text)"

    echo "[cloudblocks] Updating ECS service to ${NEW_TD_ARN} (rolling 100%~200%, circuit breaker enabled)..."
    aws ecs update-service \
      --region "$AWS_REGION" \
      --cluster "$ECS_CLUSTER" \
      --service "$ECS_SERVICE" \
      --task-definition "$NEW_TD_ARN" \
      --force-new-deployment > /dev/null

    echo "[cloudblocks] Waiting for ECS service to stabilize..."
    aws ecs wait services-stable \
      --region "$AWS_REGION" \
      --cluster "$ECS_CLUSTER" \
      --service "$ECS_SERVICE"

    ACTIVE_TD="$(aws ecs describe-services \
      --region "$AWS_REGION" \
      --cluster "$ECS_CLUSTER" \
      --services "$ECS_SERVICE" \
      --query 'services[0].taskDefinition' \
      --output text)"
    ROLLOUT_STATE="$(aws ecs describe-services \
      --region "$AWS_REGION" \
      --cluster "$ECS_CLUSTER" \
      --services "$ECS_SERVICE" \
      --query 'services[0].deployments[?status==`PRIMARY`].rolloutState | [0]' \
      --output text)"

    if [ "$ACTIVE_TD" != "$NEW_TD_ARN" ] || [ "$ROLLOUT_STATE" != "COMPLETED" ]; then
      echo "[cloudblocks] ERROR: ECS deployment did not finish on ${NEW_TD_ARN} (active=${ACTIVE_TD}, rolloutState=${ROLLOUT_STATE}). Circuit breaker may have rolled back." >&2
      exit 1
    fi

    echo "[cloudblocks] ECS deployment succeeded: ${NEW_TD_ARN}"
    ;;

  ec2)
    : "${EC2_DEPLOY_TAG:?EC2_DEPLOY_TAG is required for COMPUTE_TARGET=ec2}"
    CONTAINER_PORT="${CONTAINER_PORT:-80}"

    echo "[cloudblocks] Finding running EC2 instance tagged CloudBlocksDeployTarget=${EC2_DEPLOY_TAG}..."
    INSTANCE_ID="$(aws ec2 describe-instances \
      --region "$AWS_REGION" \
      --filters "Name=tag:CloudBlocksDeployTarget,Values=${EC2_DEPLOY_TAG}" "Name=instance-state-name,Values=running" \
      --query 'Reservations[0].Instances[0].InstanceId' \
      --output text)"

    if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "None" ]; then
      echo "[cloudblocks] ERROR: No running EC2 instance found with tag CloudBlocksDeployTarget=${EC2_DEPLOY_TAG}" >&2
      exit 1
    fi

    echo "[cloudblocks] Waiting for SSM agent on ${INSTANCE_ID} to become Online..."
    SSM_ONLINE="false"
    for _ in $(seq 1 36); do
      PING="$(aws ssm describe-instance-information \
        --region "$AWS_REGION" \
        --filters "Key=InstanceIds,Values=${INSTANCE_ID}" \
        --query 'InstanceInformationList[0].PingStatus' \
        --output text 2>/dev/null || echo 'Unknown')"
      if [ "$PING" = "Online" ]; then
        SSM_ONLINE="true"
        break
      fi
      sleep 5
    done
    if [ "$SSM_ONLINE" != "true" ]; then
      echo "[cloudblocks] ERROR: EC2 instance ${INSTANCE_ID} SSM agent did not come Online within 3 minutes." >&2
      exit 1
    fi

    REMOTE_SCRIPT="set -euo pipefail
for _ in {1..24}; do
  if docker info >/dev/null 2>&1; then break; fi
  sleep 5
done
docker info >/dev/null 2>&1
aws ecr get-login-password --region ${AWS_REGION} | docker login --username AWS --password-stdin ${ECR_REGISTRY}
docker pull ${IMAGE_URI}
docker rm -f cloudblocks-app || true
docker run -d --name cloudblocks-app --restart unless-stopped -p ${CONTAINER_PORT}:${CONTAINER_PORT} ${IMAGE_URI}
docker image prune -f >/dev/null 2>&1 || true"

    if command -v jq >/dev/null 2>&1; then
      jq -n --arg cmd "$REMOTE_SCRIPT" '{commands: [$cmd]}' > /tmp/cb-ssm-params.json
    else
      python3 - "$REMOTE_SCRIPT" <<'PY'
import json, sys
with open('/tmp/cb-ssm-params.json', 'w', encoding='utf-8') as f:
    json.dump({'commands': [sys.argv[1]]}, f)
PY
    fi

    echo "[cloudblocks] Sending SSM Run Command to ${INSTANCE_ID} (no SSH key required)..."
    COMMAND_ID="$(aws ssm send-command \
      --region "$AWS_REGION" \
      --document-name AWS-RunShellScript \
      --instance-ids "$INSTANCE_ID" \
      --comment "CloudBlocks deploy ${SHORT_TAG}" \
      --parameters file:///tmp/cb-ssm-params.json \
      --query 'Command.CommandId' \
      --output text)"

    echo "[cloudblocks] Waiting for SSM command ${COMMAND_ID}..."
    for _ in $(seq 1 60); do
      STATUS="$(aws ssm get-command-invocation \
        --region "$AWS_REGION" \
        --command-id "$COMMAND_ID" \
        --instance-id "$INSTANCE_ID" \
        --query 'Status' \
        --output text 2>/dev/null || echo 'Pending')"

      case "$STATUS" in
        Success)
          echo "[cloudblocks] SSM deploy output:"
          aws ssm get-command-invocation \
            --region "$AWS_REGION" \
            --command-id "$COMMAND_ID" \
            --instance-id "$INSTANCE_ID" \
            --query 'StandardOutputContent' \
            --output text
          echo "[cloudblocks] EC2 deployment succeeded on ${INSTANCE_ID}"
          exit 0
          ;;
        Failed|TimedOut|Cancelled|Undeliverable|Terminated)
          echo "[cloudblocks] ERROR: SSM command failed with status=${STATUS}" >&2
          aws ssm get-command-invocation \
            --region "$AWS_REGION" \
            --command-id "$COMMAND_ID" \
            --instance-id "$INSTANCE_ID" \
            --query 'StandardErrorContent' \
            --output text >&2 || true
          exit 1
          ;;
        *)
          sleep 5
          ;;
      esac
    done

    echo "[cloudblocks] ERROR: Timed out waiting for SSM command ${COMMAND_ID}" >&2
    exit 1
    ;;

  *)
    echo "[cloudblocks] ERROR: Unsupported COMPUTE_TARGET=${COMPUTE_TARGET} (expected ecs or ec2)" >&2
    exit 1
    ;;
esac
