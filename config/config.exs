import Config

# Whether the application starts its HTTP listener. Tests drive the router
# directly instead.
config :actor_box, serve: config_env() != :test
