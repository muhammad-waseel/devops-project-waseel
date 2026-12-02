#!/usr/bin/env bash
# Deploys one release to the Auto Scaling group with a rolling instance refresh.
# The same tag is used for the frontend and backend images.
#
# Steps:
#   1. Check that both images exist in ECR.
#   2. Remember the last working release.
#   3. Copy the active launch template version with the new RELEASE_TAG.
#   4. Point the ASG at the new version and start a rolling instance refresh.
#   5. Wait for the refresh and healthy targets, then run the smoke test.
#   6. Save the new release as the last working release.
# If step 3, 4 or 5 fails, the last working release is deployed again.
# Manual rollback uses this same script with an older release tag.
#
# Usage: scripts/deploy.sh <release-tag>
# Required environment variables: AWS_REGION, ASG_NAME, APP_URL
set -Eeuo pipefail

RELEASE_TAG="${1:?Usage: deploy.sh <release-tag>}"
: "${AWS_REGION:?AWS_REGION is required}"
: "${ASG_NAME:?ASG_NAME is required}"
: "${APP_URL:?APP_URL is required}"

FRONTEND_REPOSITORY="${FRONTEND_REPOSITORY:-url-shortener-frontend}"
BACKEND_REPOSITORY="${BACKEND_REPOSITORY:-url-shortener-backend}"
RELEASE_PARAMETER="${RELEASE_PARAMETER:-/url-shortener/deployment/current-release}"
REFRESH_TIMEOUT_SECONDS="${REFRESH_TIMEOUT_SECONDS:-2400}"
POLL_SECONDS="${POLL_SECONDS:-30}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ ! "$RELEASE_TAG" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "Invalid release tag: $RELEASE_TAG" >&2
  exit 1
fi

check_images_exist() {
  local tag="$1"
  local repository
  for repository in "$FRONTEND_REPOSITORY" "$BACKEND_REPOSITORY"; do
    if ! aws ecr describe-images --repository-name "$repository" \
      --image-ids imageTag="$tag" > /dev/null; then
      echo "Image $repository:$tag was not found in ECR" >&2
      exit 1
    fi
  done
}

get_template_id() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query 'AutoScalingGroups[0].LaunchTemplate.LaunchTemplateId' --output text
}

get_template_version() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query 'AutoScalingGroups[0].LaunchTemplate.Version' --output text
}

# Prints the decoded user data of a launch template version.
get_user_data() {
  local version="$1"
  aws ec2 describe-launch-template-versions --launch-template-id "$TEMPLATE_ID" \
    --versions "$version" \
    --query 'LaunchTemplateVersions[0].LaunchTemplateData.UserData' --output text |
    base64 --decode
}

# The last release that passed the smoke test. Before the first deployment,
# this is the release the ASG is already running.
get_last_working_release() {
  local release
  if release=$(aws ssm get-parameter --name "$RELEASE_PARAMETER" \
    --query 'Parameter.Value' --output text 2> /dev/null); then
    echo "$release"
  else
    get_user_data "$(get_template_version)" | sed -n "s/^RELEASE_TAG='\(.*\)'$/\1/p"
  fi
}

get_refresh_status() {
  aws autoscaling describe-instance-refreshes --auto-scaling-group-name "$ASG_NAME" \
    --max-records 1 --query 'InstanceRefreshes[0].Status' --output text
}

# Cancels a refresh that is still running so a new one can start.
cancel_active_refresh() {
  local status
  status=$(get_refresh_status)
  if [[ "$status" == "Pending" || "$status" == "InProgress" ]]; then
    echo "Cancelling the active instance refresh"
    aws autoscaling cancel-instance-refresh --auto-scaling-group-name "$ASG_NAME" > /dev/null
  fi
  while [[ "$status" == "Pending" || "$status" == "InProgress" || "$status" == "Cancelling" ]]; do
    sleep "$POLL_SECONDS"
    status=$(get_refresh_status)
  done
}

wait_for_refresh() {
  local waited=0
  local status
  while true; do
    status=$(get_refresh_status)
    echo "Instance refresh status: $status"
    if [[ "$status" == "Successful" ]]; then
      return 0
    fi
    if [[ "$status" != "Pending" && "$status" != "InProgress" ]]; then
      echo "Instance refresh ended with status $status" >&2
      return 1
    fi
    if ((waited >= REFRESH_TIMEOUT_SECONDS)); then
      echo "Instance refresh did not finish within $REFRESH_TIMEOUT_SECONDS seconds" >&2
      cancel_active_refresh
      return 1
    fi
    sleep "$POLL_SECONDS"
    waited=$((waited + POLL_SECONDS))
  done
}

# Waits until every target in the frontend and backend target groups is healthy.
wait_for_healthy_targets() {
  local target_groups
  local target_group
  local unhealthy
  local attempt
  target_groups=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query 'AutoScalingGroups[0].TargetGroupARNs' --output text)

  for attempt in $(seq 1 20); do
    unhealthy=0
    for target_group in $target_groups; do
      unhealthy=$((unhealthy + $(aws elbv2 describe-target-health --target-group-arn "$target_group" \
        --query "length(TargetHealthDescriptions[?TargetHealth.State!='healthy'])" --output text)))
    done
    if ((unhealthy == 0)); then
      echo "All targets are healthy"
      return 0
    fi
    echo "Waiting for $unhealthy unhealthy targets (attempt $attempt)"
    sleep "$POLL_SECONDS"
  done
  echo "Targets did not become healthy" >&2
  return 1
}

# Creates a launch template version for the release and rolls it out.
release() {
  local tag="$1"
  local current_version
  local user_data
  local new_user_data
  local new_version

  current_version=$(get_template_version)
  user_data=$(get_user_data "$current_version")
  if ! grep -q "^RELEASE_TAG='" <<< "$user_data"; then
    echo "Launch template version $current_version has no RELEASE_TAG line" >&2
    return 1
  fi
  new_user_data=$(printf '%s\n' "$user_data" |
    sed "s/^RELEASE_TAG='.*'$/RELEASE_TAG='$tag'/" | base64 --wrap=0)

  new_version=$(aws ec2 create-launch-template-version --launch-template-id "$TEMPLATE_ID" \
    --source-version "$current_version" \
    --version-description "Release $tag" \
    --launch-template-data "{\"UserData\":\"$new_user_data\"}" \
    --query 'LaunchTemplateVersion.VersionNumber' --output text)
  echo "Created launch template version $new_version for release $tag"

  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG_NAME" \
    --launch-template "LaunchTemplateId=$TEMPLATE_ID,Version=$new_version"

  aws autoscaling start-instance-refresh --auto-scaling-group-name "$ASG_NAME" \
    --strategy Rolling \
    --preferences '{"MinHealthyPercentage":100,"MaxHealthyPercentage":150,"InstanceWarmup":300,"SkipMatching":true}' \
    > /dev/null
  echo "Started rolling instance refresh"

  wait_for_refresh
  wait_for_healthy_targets
  "$SCRIPT_DIR/smoke-test.sh" "$APP_URL"
}

# Runs automatically when any command after the trap fails.
roll_back() {
  trap - ERR
  echo "Deployment of release $RELEASE_TAG failed" >&2

  if [[ -z "$LAST_WORKING_RELEASE" || "$LAST_WORKING_RELEASE" == "$RELEASE_TAG" ]]; then
    echo "No different working release to restore" >&2
    exit 1
  fi

  echo "Rolling back to release $LAST_WORKING_RELEASE"
  cancel_active_refresh
  release "$LAST_WORKING_RELEASE"
  echo "Rollback to release $LAST_WORKING_RELEASE finished" >&2
  exit 1
}

check_images_exist "$RELEASE_TAG"
TEMPLATE_ID=$(get_template_id)
LAST_WORKING_RELEASE=$(get_last_working_release)
echo "Deploying release $RELEASE_TAG (last working release: ${LAST_WORKING_RELEASE:-none})"

trap roll_back ERR
release "$RELEASE_TAG"
trap - ERR

aws ssm put-parameter --name "$RELEASE_PARAMETER" --type String \
  --value "$RELEASE_TAG" --overwrite > /dev/null
echo "Release $RELEASE_TAG is live"
