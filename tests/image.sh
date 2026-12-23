#!/usr/bin/env bash
# Runs against an already loaded image. Only the CLI is used to create fixtures.
set -euo pipefail
image=${1:-radicle-httpd:local}
suite=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
container=
cleanup() {
  if [[ -n "$container" ]]; then
    docker logs "$container" >&2 || true
    docker rm -f "$container" >/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT
cd "$work"
export HOME="$work" RAD_HOME="$work/data" NO_COLOR=1
umask 077
if [[ -n ${RAD_ARCHIVE:-} ]]; then
  cp "$RAD_ARCHIVE" cli.tar.xz
else
  curl -fsSL https://files.radicle.dev/releases/1.10.3/radicle-1.10.3-x86_64-unknown-linux-musl.tar.xz -o cli.tar.xz
fi
echo '3d78e3ffc17f9e6eca7fcd3acc439f2252060532eb457cf17f2747fed4cc6751  cli.tar.xz' | sha256sum -c -
tar -xJf cli.tar.xz --strip-components=2 --wildcards '*/bin/rad' '*/bin/git-remote-rad'
export PATH="$work:$PATH"
git config --global user.name fixture
git config --global user.email test@example.invalid
echo | rad auth --alias fixture --stdin
for repo in visible hidden; do
  git init -q -b main "$repo"
  (
    cd "$repo"
    echo "$repo" > marker
    git add marker
    git commit -qm initial
    rad init --private --name "$repo" --description fixture --no-confirm
    rad . > "../$repo.rid"
  )
done
rid=$(cat visible.rid)
hidden=$(cat hidden.rid)
openssl rand -hex 32 > token
args=(--user "$(id -u):$(id -g)" -v "$RAD_HOME:/data" -v "$work/token:/token:ro")
if timeout 10 docker run --rm "${args[@]}" "$image" > startup.log 2>&1; then
  echo 'Missing configuration was accepted' >&2
  exit 1
fi
grep -q FORGE_RIDS startup.log || { cat startup.log; exit 1; }
container=$(docker run -d "${args[@]}" -p 127.0.0.1::8080 -e FORGE_RIDS="$rid" -e FORGE_TOKEN_FILE=/token \
  "$image" --listen 0.0.0.0:8080 --alias project "$rid")
url=http://$(docker port "$container" 8080/tcp)
auth=(-u "forge:$(cat token)")
check() {
  local expected=$1 path=$2 status
  shift 2
  status=$(curl --retry 5 --retry-connrefused --retry-delay 1 -sS -o body -w '%{http_code}' "$@" "$url/$path")
  echo "$status $path"
  [[ $status == "$expected" ]]
}
for path in "api/v1/repos/$rid" "raw/$rid/head/marker" 'project.git/info/refs?service=git-upload-pack'; do
  check 401 "$path"
  check 401 "$path" -u forge:wrong
  check 200 "$path" "${auth[@]}"
done
check 200 'api/v1/repos?show=all' "${auth[@]}"
grep -q "$rid" body
if grep -q "$hidden" body; then exit 1; fi
for path in "api/v1/repos/$hidden" "raw/$hidden/head/marker" "$hidden.git/info/refs?service=git-upload-pack"; do
  check 404 "$path" "${auth[@]}"
done
check 404 project.git/git-receive-pack -X POST "${auth[@]}"
# Git executes the helper later with the temporary HOME.
# shellcheck disable=SC2016
git -c credential.helper='!f() { echo username=forge; echo password=$(cat "$HOME/token"); }; f' clone -q "$url/project.git" fetched
cmp visible/marker fetched/marker
echo "Authenticated clone matched the fixture"

docker rm -f "$container" >/dev/null
container=
delegate=$(rad self --did)
for user in allowed other; do
  echo | RAD_HOME="$work/$user" rad auth --alias "$user" --stdin
  RAD_HOME="$work/$user" rad self --did > "$user.did"
done
allowed=$(cat allowed.did)
other=$(cat other.did)
(cd visible && rad id update --allow "$allowed" --title Allow --description fixture --no-confirm)
sha=$(git -C visible rev-parse HEAD)
"${PYTHON:-python3}" "$suite/tokens.py" "$delegate" "$allowed" "$other"

for mode in proxy oidc; do
  echo "Testing $mode"
  options=(-e FORGE_AUTH_MODE="$mode")
  if [[ $mode == proxy ]]; then
    options+=(-e FORGE_PROXY_TOKEN_FILE=/token)
    proxy=(-H "Authorization: Bearer $(cat token)")
    reader=("${proxy[@]}" -H "X-Radicle-Did: $allowed")
    owner=("${proxy[@]}" -H "X-Radicle-Did: $delegate")
    denied=("${proxy[@]}" -H "X-Radicle-Did: $other")
  else
    options+=(-v "$work/jwks:/jwks:ro" -e FORGE_ISSUER=https://issuer.invalid
      -e FORGE_AUDIENCE=forge -e FORGE_JWKS_FILE=/jwks -e FORGE_DID_CLAIM=radicle_did)
    reader=(-H "Authorization: Bearer $(cat allowed.jwt)")
    owner=(-H "Authorization: Bearer $(cat delegate.jwt)")
    denied=(-H "Authorization: Bearer $(cat other.jwt)")
  fi
  container=$(docker run -d "${args[@]}" -p 127.0.0.1::8080 "${options[@]}" \
    "$image" --listen 0.0.0.0:8080 --alias project "$rid")
  url=http://$(docker port "$container" 8080/tcp)
  check 401 api/v1/repos -H "X-Radicle-Did: $delegate"
  check 401 api/v1/repos "${auth[@]}"
  check 401 api/v1/repos "${reader[@]}" -H "X-Radicle-Did: $delegate"
  if [[ $mode == oidc ]]; then
    for bad in expired later issuer audience signature invalid missing id; do
      check 401 api/v1/repos -H "Authorization: Bearer $(cat "$bad.jwt")"
    done
  else
    check 401 api/v1/repos "${proxy[@]}"
    check 401 api/v1/repos -H 'Authorization: Bearer bad' -H "X-Radicle-Did: $delegate"
  fi
  check 200 "api/v1/repos/$hidden" "${owner[@]}"
  check 404 "api/v1/repos/$hidden" "${reader[@]}"
  check 404 api/v1/node/policies/repos "${reader[@]}"
  for path in "api/v1/repos/$rid" "api/v1/repos/$rid/tree/$sha/" "raw/$rid/head/marker" 'project.git/info/refs?service=git-upload-pack'; do
    check 200 "$path" "${reader[@]}"
    check 404 "$path" "${denied[@]}"
  done
  check 200 'api/v1/repos?show=all' "${reader[@]}"
  grep -q "$rid" body
  if grep -q "$hidden" body; then exit 1; fi
  check 200 'api/v1/repos?show=all' "${denied[@]}"
  jq -e 'length == 0' body
  tree="$url/api/v1/repos/$rid/tree/$sha/"
  for _ in {1..5}; do
    curl -sS -o /dev/null -w '%{http_code}' "${reader[@]}" "$tree" > granted &
    granted_pid=$!
    curl -sS -o /dev/null -w '%{http_code}' "${denied[@]}" "$tree" > refused &
    refused_pid=$!
    wait "$granted_pid"
    wait "$refused_pid"
    [[ $(cat granted) == 200 && $(cat refused) == 404 ]]
  done
  git_headers=()
  for ((i=1; i<${#reader[@]}; i+=2)); do
    git_headers+=(-c "http.extraHeader=${reader[i]}")
  done
  git "${git_headers[@]}" clone -q "$url/project.git" "checkout-$mode"
  cmp visible/marker "checkout-$mode/marker"
  docker rm -f "$container" >/dev/null
  container=
  echo "PASS $mode"
done
