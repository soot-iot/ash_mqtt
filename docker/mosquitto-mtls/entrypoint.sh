#!/bin/sh
# Builds the mTLS integration-test broker's config from the read-only
# mounts: the committed mosquitto.conf, the generated mosquitto.acl,
# the test PKI in /pki, and a password file for the backend user.
set -eu

cfg=/mosquitto/config

if [ ! -f /ash_mqtt/mosquitto.acl ]; then
  echo "docker/mosquitto-mtls/mosquitto.acl is missing; render it first (see README, Integration tests)" >&2
  exit 1
fi

if [ ! -f /pki/server.pem ]; then
  echo "docker/pki is empty; create the test PKI first (see README, Integration tests)" >&2
  exit 1
fi

cp /ash_mqtt/mosquitto.conf "$cfg/mosquitto.conf"
cp /ash_mqtt/mosquitto.acl "$cfg/acl"

: > "$cfg/passwd"
mosquitto_passwd -b "$cfg/passwd" backend backend-secret

chown mosquitto:mosquitto "$cfg/acl" "$cfg/passwd"
chmod 0600 "$cfg/acl" "$cfg/passwd"

exec mosquitto -c "$cfg/mosquitto.conf"
