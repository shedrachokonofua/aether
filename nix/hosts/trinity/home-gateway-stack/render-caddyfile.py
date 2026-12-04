# Render the home gateway's Caddyfile template the way Ansible does
# (trim_blocks, trailing newline kept, every variable must be defined).
# Usage: python3 render-caddyfile.py <template> <vars.json> <out>
import json
import sys

import jinja2

template, variables, out = sys.argv[1:4]
env = jinja2.Environment(
    trim_blocks=True,
    keep_trailing_newline=True,
    undefined=jinja2.StrictUndefined,
)
with open(template) as f, open(variables) as v:
    rendered = env.from_string(f.read()).render(**json.load(v))
with open(out, "w") as f:
    f.write(rendered)
