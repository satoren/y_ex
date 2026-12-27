import Config

# YEX_NATIVE_GUARD=false builds without Rust, as where it is not installed (Yex.Pure.Guard)
config :y_ex, :native_guard, System.get_env("YEX_NATIVE_GUARD") != "false"
