import Config

config :logger, level: :warning

# Only the test fixtures define Ash resources; the library itself has none.
config :ash, default_string_length_count: :codepoints
