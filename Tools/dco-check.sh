#!/usr/bin/env bash
# Sign-off check: every commit in a range must carry a "Signed-off-by:" line with the commit
# author's email (the Developer Certificate of Origin, see "Sign-off" in CONTRIBUTING.md).
#
#   Tools/dco-check.sh                 check the commits on this branch that are not on main
#   Tools/dco-check.sh BASE HEAD       check the commits in BASE..HEAD (what CI does)
#
# Merge commits are skipped.

set -euo pipefail

base="${1:-main}"
head="${2:-HEAD}"

missing=0
checked=0
while IFS= read -r sha; do
    checked=$((checked + 1))
    author_email="$(git log -1 --format='%ae' "$sha")"
    subject="$(git log -1 --format='%s' "$sha")"
    # The sign-off trailers' email addresses, one per line, lower-cased.
    signoffs="$(git log -1 --format='%(trailers:key=Signed-off-by,valueonly)' "$sha" \
        | sed -n 's/.*<\(.*\)>.*/\1/p' | tr '[:upper:]' '[:lower:]')"
    want="$(printf '%s' "$author_email" | tr '[:upper:]' '[:lower:]')"
    if ! printf '%s\n' "$signoffs" | grep -Fqx -- "$want"; then
        missing=$((missing + 1))
        echo "Missing sign-off: ${sha:0:10} \"$subject\""
        echo "    The author is <$author_email>, so it needs a line: Signed-off-by: Your Name <$author_email>"
    fi
done < <(git rev-list --no-merges "$base..$head")

if [ "$missing" -gt 0 ]; then
    cat <<MSG

$missing of $checked commit(s) are not signed off. Every commit needs a "Signed-off-by:" line
with the same email address as the commit's author. To fix it:

  If it is only your last commit:
      git commit --amend --no-edit -s
      git push --force-with-lease

  If it is several commits:
      git fetch origin
      git rebase --signoff origin/main
      git push --force-with-lease

  Edited on GitHub's website? Your sign-off uses your GitHub email; make sure the commit was
  made after the sign-off setting was switched on, or redo it locally as above.

To sign off automatically from now on, see "Sign-off" in CONTRIBUTING.md.
MSG
    exit 1
fi
echo "Sign-off check: all $checked commit(s) are signed off."
