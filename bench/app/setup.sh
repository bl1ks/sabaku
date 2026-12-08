#!/bin/sh
# Build one reproducible Redmine campaign workspace.
#
#   bench/app/setup.sh /tmp/redmine
#
# The checkout is pinned. The prism pin is not cosmetic: Redmine's Rails 8.1
# lock resolves prism 2.1, where the MissingNode constant sabaku's call
# operator references no longer exists. Gemfile.local keeps the app on the
# Prism 1.9 line the engine is tested against; a proper engine fix is separate
# work.
set -eu

dir=${1:?usage: setup.sh <workspace>}
repo=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
commit=47fea98be59ffc09c6edca7d6e92399929ddf71a

if [ ! -d "$dir/.git" ]; then
  git clone --quiet https://github.com/redmine/redmine.git "$dir"
fi
git -C "$dir" fetch --quiet --depth 1 origin "$commit"
git -C "$dir" checkout --quiet "$commit"

cp "$repo/bench/app/database.yml" "$dir/config/database.yml"
cp "$repo/bench/app/redmine.lock" "$dir/Gemfile.lock"
printf 'gem "prism", "~> 1.9"\n' > "$dir/Gemfile.local"

docker build -q -f "$repo/bench/app/Dockerfile" -t sabaku:redmine "$dir"

docker run --rm -v "$dir:/app" -w /app --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e RAILS_ENV=test sabaku:redmine \
  bin/rails db:prepare

docker run --rm -v "$dir:/app" -w /app --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e RAILS_ENV=test \
  -e SCMS=subversion,git,git_utf8,filesystem,bazaar,cvs,mercurial \
  sabaku:redmine bin/rake ci:setup
