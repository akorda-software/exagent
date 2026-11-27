# Typed tool and answer

Implement `Example.Distance.agent(model)`. Give it a pure tool named
`convert` that accepts a required integer argument `kilometres` and returns
the distance in metres as an integer. Configure prompted final output.
The final answer is a JSON object with exactly one required integer
`metres` field. Make it possible to pass in a scripted TestModel.
