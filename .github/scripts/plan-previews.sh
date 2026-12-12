#!/usr/bin/env bash
# Works out which open pull requests get a preview page, and which saved build
# to publish for each. Run by the `plan` job in .github/workflows/deploy.yml.
#
# Everything here comes from GitHub's API, never from pull request code, so a
# pull request cannot talk its way into a preview.
#
# Needs: GH_TOKEN, REPO (owner/name), PREVIEW_LABEL.
# Set DRY_RUN=1 to skip removing labels (for trying it out locally).
#
# Prints a JSON list, one entry per open pull request:
#   { "number": 12, "sha": "...", "head_repo": "owner/name",
#     "allowed": true, "run_id": 123 }
# `allowed` says whether it may have a preview. `run_id` is the Preview build
# run whose artifact to publish, or null if there is no finished build yet.
set -euo pipefail

BUILD_WORKFLOW=preview-build.yml

# Preview build runs for one commit of one pull request, oldest first.
runs_for() { # sha head_repo
  gh api "repos/$REPO/actions/workflows/$BUILD_WORKFLOW/runs?head_sha=$1&event=pull_request&per_page=100" \
    | jq --arg head_repo "$2" '[.workflow_runs[] | select(.head_repository.full_name == $head_repo)] | sort_by(.created_at)'
}

result='[]'
while read -r pr; do
  number=$(jq -r '.number' <<<"$pr")
  sha=$(jq -r '.head.sha' <<<"$pr")
  head_repo=$(jq -r '.head.repo.full_name // ""' <<<"$pr")
  association=$(jq -r '.author_association' <<<"$pr")
  labelled=$(jq --arg label "$PREVIEW_LABEL" 'any(.labels[]; .name == $label)' <<<"$pr")

  runs=$(runs_for "$sha" "$head_repo")

  allowed=false
  if [ "$head_repo" = "$REPO" ]; then
    allowed=true
  else
    case "$association" in OWNER | MEMBER | COLLABORATOR) allowed=true ;; esac
  fi

  # Anyone else needs the preview label, and it only counts for the commit a
  # maintainer looked at: the label must have been added after this commit
  # arrived. GitHub starts a Preview build run the moment a commit arrives, so
  # the first run for the commit marks that time.
  if [ "$allowed" = false ] && [ "$labelled" = true ]; then
    arrived=$(jq -r '.[0].created_at // ""' <<<"$runs")
    labelled_at=$(gh api --paginate "repos/$REPO/issues/$number/events?per_page=100" \
      | jq -rs --arg label "$PREVIEW_LABEL" '[.[][] | select(.event == "labeled" and .label.name == $label) | .created_at] | max // ""')
    if [ -n "$arrived" ] && [ -n "$labelled_at" ] && [[ "$labelled_at" > "$arrived" ]]; then
      allowed=true
    elif [ -n "$arrived" ]; then
      # New commits since the label went on: take it off so a maintainer
      # looks again.
      echo "Pull request $number: new commits since the $PREVIEW_LABEL label was added. Removing the label." >&2
      if [ -z "${DRY_RUN:-}" ]; then
        gh api -X DELETE "repos/$REPO/issues/$number/labels/$PREVIEW_LABEL" >/dev/null 2>&1 || true
      fi
    fi
  fi

  # The newest finished build of this commit that still has its artifact.
  run_id=null
  if [ "$allowed" = true ]; then
    for id in $(jq -r '[.[] | select(.conclusion == "success")] | reverse | .[].id' <<<"$runs"); do
      has=$(gh api "repos/$REPO/actions/runs/$id/artifacts?per_page=100" \
        | jq --arg name "preview-pr-$number" 'any(.artifacts[]; .name == $name and (.expired | not))')
      if [ "$has" = true ]; then
        run_id=$id
        break
      fi
    done
  fi

  result=$(jq -c --argjson number "$number" --arg sha "$sha" --arg head_repo "$head_repo" \
    --argjson allowed "$allowed" --argjson run_id "$run_id" \
    '. + [{number: $number, sha: $sha, head_repo: $head_repo, allowed: $allowed, run_id: $run_id}]' <<<"$result")
done < <(gh api "repos/$REPO/pulls?state=open&per_page=100" | jq -c '.[]')

echo "$result"
