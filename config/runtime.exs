import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/monolith start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :monolith, MonolithWeb.Endpoint, server: true
end

config :monolith, MonolithWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4321"))]

# Fixed local origin matches the browser session and LiveView's origin protection.
# Client credentials are resolved only at the private Google HTTP boundary.
config :monolith, :gmail,
  redirect_uri: "http://localhost:#{System.get_env("PORT", "4321")}/oauth/google/callback"

# Deployment gate only; each Google connection still needs its own explicit grant.
# Setting the switch to false blocks new write consent and dispatch without disabling reads.
if config_env() != :test do
  config :monolith,
         :gmail_writes_enabled,
         System.get_env("MONOLITH_GMAIL_WRITES_ENABLED", "true") == "true"
end

config :monolith,
       :github_callback_url,
       "http://localhost:#{System.get_env("PORT", "4321")}/auth/github/callback"

# dotenvx injects these before startup. API keys are resolved only at the HTTP boundary,
# never retained in application configuration, Ash attributes, or LiveView assigns.
config :monolith,
       :stage_designer,
       Monolith.StageDesigner.Settings.from_env(System.get_env(), config_env() == :test)

config :monolith,
       :workspace_idle_minutes,
       Monolith.StageDesigner.Settings.idle_minutes(System.get_env())

if config_env() == :dev do
  # Explicit disposable installations can be selected without replacing the normal dev vault.
  if database_path = System.get_env("DATABASE_PATH") do
    config :monolith, Monolith.Repo, database: database_path
  end

  # Reload browser tabs when matching files change.
  config :monolith, MonolithWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Gettext translations
        ~r"priv/gettext/.*\.po$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/monolith_web/router\.ex$"E,
        ~r"lib/monolith_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  database_path =
    System.get_env("DATABASE_PATH") ||
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /etc/monolith/monolith.db
      """

  config :monolith, Monolith.Repo, database: database_path

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "localhost"

  config :monolith, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :monolith, MonolithWeb.Endpoint,
    url: [host: host, port: String.to_integer(System.get_env("PORT", "4321")), scheme: "http"],
    # MONOLITH is local-only. Network exposure requires a separate security design.
    http: [ip: {127, 0, 0, 1}],
    secret_key_base: secret_key_base

  config :ash,
    keyset_signing_secret:
      :crypto.mac(
        :hmac,
        :sha256,
        System.get_env("SECRET_KEY_BASE") ||
          raise("environment variable SECRET_KEY_BASE is missing"),
        "ash keyset signing"
      )

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :monolith, MonolithWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :monolith, MonolithWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
