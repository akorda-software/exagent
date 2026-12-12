# Keep each filter local to the diagnostic. bin/check treats unused filters as errors.
# MapSet entries track an OTP opacity inference issue (Elixir #14576).
common = [
  # journal_matches?/5 already matched the decoded part as a ToolReturn.
  {"lib/exagent/continuation/frame/position.ex", :pattern_match, 1},
  # The only inspection of the visited set is through MapSet.member?/2.
  {"lib/exagent/continuation/frame/workflow.ex", :call_without_opaque, 163},
  # path10?/4 receives the MapSet returned by put/2 on the recursive edge.
  {"lib/exagent/continuation/frame/workflow.ex", :call_with_opaque, 170},
  # The recursive update uses the supported MapSet.put/2 API.
  {"lib/exagent/continuation/frame/workflow.ex", :call_without_opaque, 170},
  # The retry cycle check reads its visited set via MapSet.member?/2.
  {"lib/exagent/continuation/retry.ex", :call_without_opaque, 450},
  # The ledger cycle check reads its visited set via MapSet.member?/2.
  {"lib/exagent/continuation/scope_ledger.ex", :call_without_opaque, 374},
  # valid_path?/3 passes the result of MapSet.put/2 unchanged to the next step.
  {"lib/exagent/continuation/scope_ledger.ex", :call_with_opaque, 375},
  # The child visit inserts its ID via MapSet.put/2.
  {"lib/exagent/continuation/scope_ledger.ex", :call_without_opaque, 375},
  # Duplicate manifest IDs are checked via MapSet.member?/2.
  {"lib/exagent/coordination/flow/manifest.ex", :call_without_opaque, 42},
  # The next manifest item receives the MapSet returned by put/2.
  {"lib/exagent/coordination/flow/manifest.ex", :call_with_opaque, 43},
  # Preserve the recorded pause if a resume failure has no usable partial.
  {"lib/exagent/eval/scenario.ex", :guard_fail, 279},
  # Preserve the empty turn projection when the runtime has no result.
  {"lib/exagent/eval/scenario.ex", :guard_fail, 357},
  # Preserve the simulation's previous model if a result is unavailable.
  {"lib/exagent/eval/simulator.ex", :guard_fail, 181},
  # Preserve unknown usage if the simulator returns no usable result.
  {"lib/exagent/eval/simulator.ex", :guard_fail, 183},
  # Tool names across MCP pages are combined through MapSet.union/2.
  {"lib/exagent/mcp/client/catalogue.ex", :call_without_opaque, 122},
  # MCP pagination checks for repeated cursors through MapSet.member?/2.
  {"lib/exagent/mcp/client/catalogue.ex", :call_without_opaque, 139},
  # The next page gets the cursor set returned by MapSet.put/2.
  {"lib/exagent/mcp/client/catalogue.ex", :call_with_opaque, 152},
  # Header deduplication reads the set of normalized keys through MapSet.member?/2.
  {"lib/exagent/mcp/streamable_http.ex", :call_without_opaque, 182},
  # provider_headers/4 recurses with the result of MapSet.put/2.
  {"lib/exagent/mcp/streamable_http.ex", :call_with_opaque, 184},
  # The recursive header pass inserts the accepted key via MapSet.put/2.
  {"lib/exagent/mcp/streamable_http.ex", :call_without_opaque, 184},
  # compile_text_glob!/1 repeats the binary check after compile_predicate!/1.
  {"lib/exagent/permissions.ex", :pattern_match, 1},
  # The host may supply Phoenix PubSub. Broadcast checks its availability first.
  {"lib/exagent/pubsub.ex", :unknown_function, 198},
  # The host may supply Phoenix PubSub. Subscribe checks its availability first.
  {"lib/exagent/pubsub.ex", :unknown_function, 207},
  # The host may supply Phoenix PubSub. Unsubscribe checks its availability first.
  {"lib/exagent/pubsub.ex", :unknown_function, 216},
  # Preserve the defensive invalid adapter response in the request boundary.
  {"lib/exagent/run/model_request.ex", :pattern_match_cov, 527},
  # Preserve propagation of a reviewer error without a measurable partial.
  {"lib/exagent/tool/advisor.ex", :pattern_match_cov, 170},
  # The reference walk checks seen paths through MapSet.member?/2.
  {"lib/exagent/tool/schema_boundary.ex", :call_without_opaque, 34},
  # Skipping an already seen reference passes the same MapSet into walk/5.
  {"lib/exagent/tool/schema_boundary.ex", :call_with_opaque, 35},
  # Visiting a reference passes the MapSet returned by put/2 into walk/5.
  {"lib/exagent/tool/schema_boundary.ex", :call_with_opaque, 41},
  # Preserve the CLI error fallback even when the inferred stages return tagged errors.
  {"lib/mix/tasks/exagent.eval.capture.ex", :pattern_match_cov, 40}
]

# On OTP 28 the Elixir version determines which opaque types are preserved.
mapsets = [
  # The encoder's default pending tools are an empty MapSet built by MapSet.new/0.
  {"lib/exagent/chat/agui.ex", :contract_with_opaque, 102},
  # Required keys come from MapSet.new/1 or an empty MapSet.new/0.
  {"lib/exagent/output_schema/compact.ex", :call_without_opaque, 128}
]

elixir_118 = [
  # The entry to path_valid?/3 passes an empty MapSet built by MapSet.new/0.
  {"lib/exagent/continuation/retry.ex", :call_without_opaque, 424},
  # OTP 28 infers reference() in place of Task.ref() for async_nolink.
  # The reconciler and Bus pass the supervised task directly to Task.yield.
  {"lib/exagent/coordination/actors/topology/reconciler.ex", :call_without_opaque, 448},
  {"lib/exagent/coordination/bus.ex", :call_without_opaque, 546},
  # RuntimeTask forwards the same unmodified task through await/2 to Task.yield.
  {"lib/exagent/runtime_task.ex", :call_without_opaque, 18},
  {"lib/exagent/runtime_task.ex", :call_without_opaque, 24}
]

case {System.otp_release(), Version.parse!(System.version())} do
  {"28", %Version{major: 1, minor: 18}} -> common ++ mapsets ++ elixir_118
  {"28", %Version{major: 1, minor: 19}} -> common ++ mapsets
  _ -> common
end
