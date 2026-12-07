#!/bin/sh
# Compiles ash_mqtt as a dependency of a scratch project that has none
# of its optional dependencies (emqtt, igniter, cbor, arrow) and fails
# on any compiler warning. Optional dependencies are only loaded for
# the applications that add them, so code that calls into one must be
# guarded at compile time.
#
#   sh test/without_optional_deps.sh
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/lib"
cat > "$work/mix.exs" <<MIX
defmodule WithoutOptionalDeps.MixProject do
  use Mix.Project

  def project do
    [app: :without_optional_deps, version: "0.1.0", deps: [{:ash_mqtt, path: "$repo"}]]
  end
end
MIX

cat > "$work/lib/without_optional_deps.ex" <<'EX'
defmodule WithoutOptionalDeps do
  def transport, do: AshMqtt.Runtime.Transport.EMQTT
end
EX

cd "$work"
export MIX_ENV=prod
mix deps.get >/dev/null
mix deps.compile >/dev/null 2>&1
out=$(mix deps.compile ash_mqtt --force 2>&1)
echo "$out"

for dep in emqtt igniter cbor arrow; do
  if [ -d "deps/$dep" ]; then
    echo "the scratch project unexpectedly has $dep" >&2
    exit 1
  fi
done

if echo "$out" | grep -q "warning:"; then
  echo "ash_mqtt compiles with warnings when its optional dependencies are absent" >&2
  exit 1
fi

mix compile --warnings-as-errors

# Selecting the transport anyway has to say what is missing.
mix run --no-start -e '
  try do
    AshMqtt.Runtime.Transport.EMQTT.connect([], self())
    System.halt(1)
  rescue
    error in RuntimeError ->
      if Exception.message(error) =~ ":emqtt", do: :ok, else: System.halt(1)
  end
'
echo "ok: no warnings without optional dependencies"
