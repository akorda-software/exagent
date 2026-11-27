[
  # Fork-point membership uses MapSet.member?/2 with a set built by MapSet.
  # Dialyzer loses its opacity across the reducer (Elixir #14576).
  {"lib/exagent/dashboard/inspection.ex", :call_without_opaque, 288}
]
