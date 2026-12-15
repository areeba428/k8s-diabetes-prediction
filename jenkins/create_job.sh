#!/usr/bin/env bash
# Create or update the Jenkins job "k8s-diabetes-prediction" from jenkins/k8s-diabetes-prediction.xml.
# (Not "Diabetes-MLOps": that is a different, older job on this Jenkins.)
# Needs a Jenkins user and API token for this Jenkins (People > your user >
# Security > API Token), passed as JENKINS_AUTH=user:token. The token is not
# stored or printed.
set -euo pipefail
cd "$(dirname "$0")"
: "${JENKINS_AUTH:?set JENKINS_AUTH=user:token}"
URL=${JENKINS_URL:-http://localhost:8080}
JOB=k8s-diabetes-prediction

if curl -sf -o /dev/null -u "$JENKINS_AUTH" "$URL/job/$JOB/config.xml"; then
  curl -sf -u "$JENKINS_AUTH" -X POST -H 'Content-Type: application/xml' \
    --data-binary @k8s-diabetes-prediction.xml "$URL/job/$JOB/config.xml"
  echo "updated $URL/job/$JOB/"
else
  curl -sf -u "$JENKINS_AUTH" -X POST -H 'Content-Type: application/xml' \
    --data-binary @k8s-diabetes-prediction.xml "$URL/createItem?name=$JOB"
  echo "created $URL/job/$JOB/"
fi
