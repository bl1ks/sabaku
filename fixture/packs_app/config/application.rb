require_relative "boot"

require "rails"
require "action_controller/railtie"
require "rails/test_unit/railtie"

Bundler.require(*Rails.groups)

module PacksDemo
  class Application < Rails::Application
    config.load_defaults 8.1

    # Packwerk's convention is a package per directory under packs/, with the
    # package's own app/ tree laid out like the application's. Each of those
    # leaves becomes a Zeitwerk root, which is what makes `eager_load!` below
    # load the packages before the first fork. packs-rails does the same thing;
    # a project that uses it can drop these two lines.
    config.autoload_paths += Dir[Rails.root.join("packs", "*", "app", "*")]
    config.eager_load_paths += Dir[Rails.root.join("packs", "*", "app", "*")]
  end
end
