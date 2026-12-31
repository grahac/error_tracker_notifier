import Config

# Hackney is not a dependency here, and Swoosh refuses to boot without an API client.
# This file is not shipped in the Hex package.
config :swoosh, :api_client, false
