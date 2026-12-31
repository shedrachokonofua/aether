package custom.gcx.rules.alertrule.bug["aether-alert-hygiene_test"]

import data.custom.gcx.rules.alertrule.bug["aether-alert-hygiene"] as rule

base_rule := {
	"apiVersion": "rules.alerting.grafana.app/v1beta1",
	"kind": "AlertRule",
	"metadata": {"name": "sample-alert"},
	"spec": {
		"title": "Sample",
		"condition": "C",
		"noDataState": "OK",
		"execErrState": "Error",
		"labels": {"severity": "warning"},
		"annotations": {"summary": "Sample fired"},
		"data": [{"refId": "A", "model": {"rawSql": "SELECT 1 AS value"}}],
	},
}

test_valid_rule_passes if {
	report := rule.report with input as base_rule
	count(report) == 0
}

test_missing_summary_fails if {
	bad := json.patch(base_rule, [{"op": "remove", "path": "/spec/annotations/summary"}])
	report := rule.report with input as bad
	count(report) == 1
}

test_invalid_severity_fails if {
	bad := json.patch(base_rule, [{"op": "replace", "path": "/spec/labels/severity", "value": "urgent"}])
	report := rule.report with input as bad
	count(report) == 1
}

test_deadman_allows_missing_severity if {
	dm := json.patch(base_rule, [
		{"op": "replace", "path": "/metadata/name", "value": "deadman-heartbeat"},
		{"op": "remove", "path": "/spec/labels/severity"},
	])
	report := rule.report with input as dm
	count(report) == 0
}

test_unresolved_placeholder_fails if {
	bad := json.patch(base_rule, [{"op": "replace", "path": "/spec/data/0/model/rawSql", "value": "SELECT __BAD_VAR__"}])
	report := rule.report with input as bad
	count(report) == 1
}
