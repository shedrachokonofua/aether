#!/usr/bin/env python3
"""Validate USD pricing for Claude subscription deployments offline."""

from pathlib import Path

import yaml


TEMPLATE = Path(__file__).resolve().parents[1] / "tofu/k8s-apps/litellm_config.yaml.tftpl"
RATES = (
    "input_cost_per_token",
    "output_cost_per_token",
    "cache_read_input_token_cost",
    "cache_creation_input_token_cost",
    "cache_creation_input_token_cost_above_1hr",
)


def main():
    models = yaml.safe_load(TEMPLATE.read_text())["model_list"]
    subscription = [
        model for model in models
        if model["litellm_params"].get("litellm_credential_name") == "claude_bridge_credential"
    ]
    if not subscription:
        raise SystemExit("No Claude subscription models found")
    errors = []
    for model in subscription:
        for rate in RATES:
            value = model.get("model_info", {}).get(rate)
            if isinstance(value, bool) or value != 0:
                errors.append(f"{model['model_name']} needs an explicit zero for {rate}")
    if errors:
        raise SystemExit("\n".join(errors))
    print(f"Verified all five rates for {len(subscription)} Claude subscription models")


if __name__ == "__main__":
    main()
