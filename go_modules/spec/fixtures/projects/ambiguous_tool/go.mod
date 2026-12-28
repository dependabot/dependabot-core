module example.com/project

go 1.24

require (
	example.com/tools v1.0.0 // indirect
	example.com/tools/cmd v1.0.0 // indirect
)

tool (
	example.com/tools/cmd/generate
	example.com/tools/cmd/missing
)
