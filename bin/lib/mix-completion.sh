# The receipt is written only after Mix.CLI.main returns. A premature
# System.halt(0) would otherwise look like a successful test run.
mix_entry='
    [receipt | args] = System.argv()
    Application.put_env(:req_llm, :load_dotenv, false)
    Mix.CLI.main(args)
    File.write!(receipt, "ok\n")
'

mix_cli() {
  local receipt=$1
  shift
  elixir -e "$mix_entry" -- "$receipt" "$@" || return $?

  if [[ ! -f "$receipt" ]]; then
    printf 'Mix %s exited 0 before completing (missing %s).\n' "$1" "$receipt" >&2
    return 70
  fi
}
