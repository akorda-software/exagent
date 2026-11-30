# Changelog

## 0.2.0 (unreleased)

- Add candidate `KinoExAgent.playground/2` for comparing request projections,
  inspecting raw and validated outputs, and exporting evaluation cases with an
  optional cassette recording.
- Compare JSON Schema and compact previews for prompted unions and schemas
  built with `ExAgent.OutputSchema.Builder`, toggle `:tool` repair and
  `output_strict` with `wire_schema` previews, run non-blocking `:stream`
  previews in a background `Task` (when `:cassette_path` is unset), and show
  the selected output branch and the status and message of each output check.
- The Hex release requires `exagent ~> 3.1`.

## 0.1.0

- Render results, model responses and content-free events with Kino.
- Add a chat widget for an authorized Server PID. It uses ExAgent's chat
  reducer and bounded demand delivery for recent history and eligible drafts.
- Show input and output token counts, estimated cost and known subtotals.
- Prepare the Hex package with an ExAgent 3.0 dependency. The TAR consumer
  check runs the offline crash and approval notebook against both packages.
