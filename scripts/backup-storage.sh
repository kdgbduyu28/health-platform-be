#!/usr/bin/env bash
# Downloads every object in every Supabase Storage bucket into DEST, as
# DEST/<bucket>/<path>. Used by .github/workflows/backup.yml.
#
#   SUPABASE_URL=https://<ref>.supabase.co \
#   SUPABASE_SERVICE_ROLE_KEY=... scripts/backup-storage.sh DEST
#
# The service role key bypasses row-level security, so it can read every
# bucket, private ones included. Object names are never printed: they can
# hold patient ids.
set -euo pipefail

dest="${1:?usage: backup-storage.sh DEST}"
: "${SUPABASE_URL:?SUPABASE_URL is not set}"
: "${SUPABASE_SERVICE_ROLE_KEY:?SUPABASE_SERVICE_ROLE_KEY is not set}"

api="${SUPABASE_URL%/}/storage/v1"
auth=(-H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" -H "apikey: $SUPABASE_SERVICE_ROLE_KEY")
page_size=1000

api_get() { curl -fsS --retry 3 --retry-all-errors "${auth[@]}" "$@"; }
uri() { jq -rn --arg s "$1" '$s | split("/") | map(@uri) | join("/")'; }

# Prints the full path of every object under PREFIX in BUCKET, one per line.
# The list endpoint is one level deep: entries with a null id are folders.
list_objects() {
  local bucket="$1" prefix="$2" offset=0 page count entry
  local -a files folders
  while :; do
    page=$(api_get -X POST -H "Content-Type: application/json" \
      -d "$(jq -nc --arg p "$prefix" --argjson o "$offset" --argjson l "$page_size" \
        '{prefix: $p, limit: $l, offset: $o, sortBy: {column: "name", order: "asc"}}')" \
      "$api/object/list/$(uri "$bucket")")
    count=$(jq length <<<"$page")
    mapfile -t files < <(jq -r '.[] | select(.id != null) | .name' <<<"$page")
    mapfile -t folders < <(jq -r '.[] | select(.id == null) | .name' <<<"$page")
    for entry in "${files[@]}"; do
      printf '%s\n' "${prefix:+$prefix/}$entry"
    done
    for entry in "${folders[@]}"; do
      list_objects "$bucket" "${prefix:+$prefix/}$entry"
    done
    (( count < page_size )) && break
    offset=$(( offset + page_size ))
  done
}

mkdir -p "$dest"
listing="$(mktemp)"
trap 'rm -f "$listing"' EXIT
mapfile -t buckets < <(api_get "$api/bucket" | jq -r '.[].id')
echo "Buckets: ${#buckets[@]}"

total=0
for bucket in "${buckets[@]}"; do
  mkdir -p "$dest/$bucket"
  # Via a file, not process substitution, so a failed listing stops the run.
  list_objects "$bucket" "" > "$listing"
  mapfile -t objects < "$listing"
  for object in "${objects[@]}"; do
    api_get --create-dirs -o "$dest/$bucket/$object" \
      "$api/object/authenticated/$(uri "$bucket")/$(uri "$object")"
  done
  echo "  $bucket: ${#objects[@]} objects"
  total=$(( total + ${#objects[@]} ))
done
echo "Objects: $total, $(du -sh "$dest" | cut -f1) on disk."
