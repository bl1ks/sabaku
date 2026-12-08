# The Redmine app benchmark image. The build context is the app checkout made by
# setup.sh: it carries the pinned Gemfile, the prism-pinned lock and the SQLite
# test database config. Redmine's suite shells out to SCMs, ImageMagick and
# pandoc, so the image carries what the app's own CI action installs.
FROM ruby:3.4-slim

ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential pkg-config git sqlite3 libsqlite3-dev \
      libyaml-dev libxml2-dev libxslt1-dev zlib1g-dev libffi-dev \
      subversion mercurial cvs brz \
      imagemagick ghostscript gsfonts pandoc locales tzdata \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY Gemfile Gemfile.local Gemfile.lock /app/
COPY config/database.yml /app/config/database.yml
RUN bundle install --jobs=8 && rm -rf /usr/local/bundle/cache

CMD ["ruby", "-v"]
