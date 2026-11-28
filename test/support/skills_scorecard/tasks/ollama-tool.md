# Check stock with an Ollama agent

Implement `Example.OllamaStock.agent(base_url, lookup)`. Return an ExAgent
agent using Ollama model `llama3.3`. The host supplies the base URL of its
OpenAI-compatible Ollama endpoint, including the `/v1` suffix. The
endpoint needs no credentials.

Give the agent one tool named `lookup_stock` with required arguments
`sku` (string) and `warehouse` (integer). When the model calls the tool,
call the supplied `lookup` function with the validated string-keyed
argument map and use the string it returns as the tool result. A standard
`ExAgent.run/2` should reach the model's final text after the tool call.
