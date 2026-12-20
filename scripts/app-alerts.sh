#!/usr/bin/env bash
# Opens (or comments on) a GitHub issue when the apps have reported crashes
# since the last alert. Used by .github/workflows/app-alerts.yml.
#
#   DATABASE_URL=... GH_TOKEN=... GITHUB_REPOSITORY=owner/repo scripts/app-alerts.sh
#
# Prints and posts counts only: the repository and its logs are public, and a
# crash message can quote a patient's name.
set -euo pipefail

if [[ -z "${DATABASE_URL:-}" ]]; then
  echo "::warning::DATABASE_URL is not set; nobody is told about app crashes. See app-alerts.yml."
  exit 0
fi
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"

# Errors are hidden because psql can quote the connection string.
sql() { psql "$DATABASE_URL" -X -q -t -A -v ON_ERROR_STOP=1 "$@" 2>/dev/null; }

if ! ready=$(sql -c "select to_regprocedure('private.pending_error_alert()') is not null"); then
  echo "::error::Could not reach the live database."
  exit 1
fi
if [[ "$ready" != "t" ]]; then
  echo "::warning::Migration 20261220120100_owner_error_alerts is not live yet."
  exit 0
fi

pending=$(sql -c "select private.pending_error_alert()")
total=$(jq -r .total <<<"$pending")
through=$(jq -r .through <<<"$pending")
if ! [[ "$total" =~ ^[0-9]+$ && "$through" =~ ^[0-9]+$ ]]; then
  echo "::error::Unexpected answer from the database."
  exit 1
fi
if (( total == 0 )); then
  echo "No new crash reports."
  exit 0
fi

apps=$(jq -r '.apps | to_entries | sort_by(-.value) | map("\(.key): \(.value)") | join(", ")' <<<"$pending")
title="Problems reported in the apps"
body="$total new crash report(s) ($apps). Details: admin app, Settings → Reported problems."

number=$(gh issue list --repo "$GITHUB_REPOSITORY" --state open \
  --search "\"$title\" in:title" --json number,title \
  --jq "map(select(.title == \"$title\")) | first | .number // empty")
if [[ -n "$number" ]]; then
  gh issue comment "$number" --repo "$GITHUB_REPOSITORY" --body "$body"
else
  gh issue create --repo "$GITHUB_REPOSITORY" --title "$title" \
    --body "$body"$'\n\n'"Close this issue once they are dealt with; the next crash opens a new one."
fi

sql -c "select private.mark_error_alert($through)" >/dev/null
echo "Alerted: $total new."
