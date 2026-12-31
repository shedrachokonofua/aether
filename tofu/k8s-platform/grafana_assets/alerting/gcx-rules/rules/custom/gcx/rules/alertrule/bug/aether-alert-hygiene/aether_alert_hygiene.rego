# METADATA
# description: Aether v1beta1 AlertRule hygiene (summary, severity, data, state enums, no unresolved placeholders).
# custom:
#   severity: error
package custom.gcx.rules.alertrule.bug["aether-alert-hygiene"]

import data.gcx.result

valid_nodata := {"OK", "NoData", "Alerting", "KeepLast"}
valid_execerr := {"OK", "Error", "Alerting", "KeepLast"}
valid_severity := {"info", "warning", "critical"}
allowed_placeholders := {"__FLEET_SQL__", "__NODE_ROSTER_SQL__"}

is_v1beta1_alert if {
	input.apiVersion == "rules.alerting.grafana.app/v1beta1"
	input.kind == "AlertRule"
}

report contains violation if {
	is_v1beta1_alert
	not input.spec.annotations.summary
	violation := result.fail(rego.metadata.chain(), sprintf("%s is missing annotations.summary", [input.metadata.name]))
}

report contains violation if {
	is_v1beta1_alert
	trim_space(input.spec.annotations.summary) == ""
	violation := result.fail(rego.metadata.chain(), sprintf("%s has blank annotations.summary", [input.metadata.name]))
}

report contains violation if {
	is_v1beta1_alert
	input.metadata.name != "deadman-heartbeat"
	not input.spec.labels.severity
	violation := result.fail(rego.metadata.chain(), sprintf("%s is missing labels.severity", [input.metadata.name]))
}

report contains violation if {
	is_v1beta1_alert
	sev := input.spec.labels.severity
	not valid_severity[sev]
	violation := result.fail(rego.metadata.chain(), sprintf("%s has invalid severity %q", [input.metadata.name, sev]))
}

report contains violation if {
	is_v1beta1_alert
	count(object.get(input.spec, "data", [])) == 0
	violation := result.fail(rego.metadata.chain(), sprintf("%s has empty spec.data", [input.metadata.name]))
}

report contains violation if {
	is_v1beta1_alert
	nd := input.spec.noDataState
	not valid_nodata[nd]
	violation := result.fail(rego.metadata.chain(), sprintf("%s has invalid noDataState %q", [input.metadata.name, nd]))
}

report contains violation if {
	is_v1beta1_alert
	ee := input.spec.execErrState
	not valid_execerr[ee]
	violation := result.fail(rego.metadata.chain(), sprintf("%s has invalid execErrState %q", [input.metadata.name, ee]))
}

report contains violation if {
	is_v1beta1_alert
	some d in input.spec.data
	sql := d.model.rawSql
	is_string(sql)
	some match in regex.find_all_string_submatch_n(`__[A-Z0-9_]+__`, sql, -1)
	not allowed_placeholders[match[0]]
	violation := result.fail(rego.metadata.chain(), sprintf("%s has unresolved placeholder %s in rawSql", [input.metadata.name, match[0]]))
}
