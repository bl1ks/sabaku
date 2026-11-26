# frozen_string_literal: true

# `sabaku run packs --setup=sabaku.rb`. The app has no database, so the only
# hooks a campaign needs are the boot and the eager load.
env "RAILS_ENV" => "test"
require_path "./config/environment"

after_boot do
  Rails.application.eager_load!
end
