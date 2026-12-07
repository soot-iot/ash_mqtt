#!/bin/sh
# Builds the integration-test broker's config from the read-only mount:
# the committed mosquitto.conf, the generated mosquitto.acl, and a
# password file for the test users (username = tenant).
set -eu

cfg=/mosquitto/config

if [ ! -f /ash_mqtt/mosquitto.acl ]; then
  echo "docker/mosquitto/mosquitto.acl is missing; render it first (see README, Integration tests)" >&2
  exit 1
fi

cp /ash_mqtt/mosquitto.conf "$cfg/mosquitto.conf"
cp /ash_mqtt/mosquitto.acl "$cfg/acl"

: > "$cfg/passwd"
for pair in backend:backend-secret acme:acme-secret globex:globex-secret +:plus-secret; do
  mosquitto_passwd -b "$cfg/passwd" "${pair%%:*}" "${pair#*:}"
done

chown mosquitto:mosquitto "$cfg/acl" "$cfg/passwd"
chmod 0600 "$cfg/acl" "$cfg/passwd"

exec mosquitto -c "$cfg/mosquitto.conf"
