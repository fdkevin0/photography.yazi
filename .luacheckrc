std = "lua54"

read_globals = {
	"ya",
	"cx",
	rt = {
		other_fields = true,
		fields = {
			mgr = {
				other_fields = true,
				fields = {
					ratio = { read_only = false, other_fields = true },
				},
			},
		},
	},
	"th",
	"ui",
	"fs",
	"ps",
	"Url",
	"Cha",
	"Err",
	"Command",
}

max_line_length = 120
max_cyclomatic_complexity = 25
ignore = { "212/self" } -- Yazi plugin methods use `function M:hook(job)` where `self` is implicit

-- Test harness intentionally installs Yazi global mocks and long assertion lines.
files["tests/run.lua"] = {
	ignore = { "122", "631" },
	max_cyclomatic_complexity = false,
}
