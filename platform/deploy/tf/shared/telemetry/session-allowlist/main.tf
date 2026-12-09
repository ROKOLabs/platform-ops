# Collector processors that keep only allowlisted telemetry from agent session
# pods. The agent controls its pod and can send the collector anything, so the
# filter runs here and not in the session host.
#
# A record is from the agents namespace when the pod behind its connection is.
# The record's own attributes do not count: k8sattributes never overwrites an
# attribute a record already has, so a record could claim any namespace. The
# first three processors move the record's `k8s.namespace.name` aside, write
# the namespace of the pod found by connection address to `source_key`, and put
# the record's own value back. Records from other namespaces leave them as they
# came in. k8s_cluster, Postgres and the node collector's kubeletstats describe
# agent pods but do not come from them, so they pass.
#
# For a record from the agents namespace, the last two processors keep spans
# named in `span_names` without their events, metrics named roko.agent.*, and
# log records with an `event` name, whose body becomes that name. They keep
# only `allowed_attributes`, and `allowed_resource` on the resource. The
# gateway's k8sattributes then adds the Kubernetes attributes by connection,
# because the record's own pod IP and UID are gone.
#
# A span or log record whose pod is unknown has no source and is dropped: both
# reach the gateway only over OTLP from a pod. A metric without a source passes,
# because the receivers without a connection send metrics.

locals {
  source_key = "roko.collector.source_namespace"
  stash_key  = "roko.collector.client_namespace"

  from_agents = "resource.attributes[\"${local.source_key}\"] == \"${var.agents_namespace}\""
  no_source   = "resource.attributes[\"${local.source_key}\"] == nil"

  span_names         = ["agent.run", "agent.tool", "agent.checkpoint"]
  allowed_attributes = ["tool", "outcome", "trigger", "mode", "roko.agent.runtime", "roko.session.id"]
  allowed_resource   = ["service.name", "roko.agent.runtime", "roko.session.id"]

  # An event name is a short snake_case word, so it cannot carry a URL or a path.
  event_pattern = "^[a-z][a-z0-9_]{0,63}$"

  quoted_attributes = join(", ", [for a in local.allowed_attributes : "\"${a}\""])
  quoted_resource   = join(", ", [for a in local.allowed_resource : "\"${a}\""])

  source_in = [{
    context = "resource"
    statements = [
      "delete_key(resource.attributes, \"${local.source_key}\")",
      "delete_key(resource.attributes, \"${local.stash_key}\")",
      "set(resource.attributes[\"${local.stash_key}\"], resource.attributes[\"k8s.namespace.name\"])",
      "delete_key(resource.attributes, \"k8s.namespace.name\")",
    ]
  }]

  source_out = [{
    context = "resource"
    statements = [
      "set(resource.attributes[\"${local.source_key}\"], resource.attributes[\"k8s.namespace.name\"])",
      "delete_key(resource.attributes, \"k8s.namespace.name\")",
      "set(resource.attributes[\"k8s.namespace.name\"], resource.attributes[\"${local.stash_key}\"])",
      "delete_key(resource.attributes, \"${local.stash_key}\")",
    ]
  }]

  # Scope and resource come last: the resource statement removes `source_key`,
  # which every statement before it reads.
  trim_scope_and_resource = [
    {
      context    = "scope"
      statements = ["delete_matching_keys(scope.attributes, \".*\") where ${local.from_agents}"]
    },
    {
      context = "resource"
      statements = [
        "keep_keys(resource.attributes, [${local.quoted_resource}]) where ${local.from_agents}",
        "delete_key(resource.attributes, \"${local.source_key}\")",
      ]
    },
  ]

  processors = {
    "transform/session_source_in" = {
      error_mode        = "ignore"
      trace_statements  = local.source_in
      metric_statements = local.source_in
      log_statements    = local.source_in
    }

    # The record's pod, by connection address only, and nothing but its
    # namespace. The node collector's pods are not excluded: their metrics
    # then count as from the collector's namespace.
    "k8sattributes/session_source" = {
      passthrough     = false
      pod_association = [{ sources = [{ from = "connection" }] }]
      extract         = { metadata = ["k8s.namespace.name"] }
    }

    "transform/session_source_out" = {
      error_mode        = "ignore"
      trace_statements  = local.source_out
      metric_statements = local.source_out
      log_statements    = local.source_out
    }

    # `propagate`: a condition that fails drops the whole request, which before
    # batching holds one client's records.
    "filter/session_allowlist" = {
      error_mode = "propagate"
      traces = {
        span = [
          local.no_source,
          "${local.from_agents} and ${join(" and ", [for n in local.span_names : "span.name != \"${n}\""])}",
        ]
        spanevent = [local.from_agents]
      }
      metrics = {
        metric = ["${local.from_agents} and not IsMatch(metric.name, \"^roko[.]agent[.]\")"]
      }
      logs = {
        log_record = [
          local.no_source,
          "${local.from_agents} and not IsMatch(log.attributes[\"event\"], \"${local.event_pattern}\")",
        ]
      }
    }

    "transform/session_allowlist" = {
      error_mode = "propagate"
      trace_statements = concat([{
        context = "span"
        statements = [
          "keep_keys(span.attributes, [${local.quoted_attributes}]) where ${local.from_agents}",
          "set(span.status.message, \"\") where ${local.from_agents}",
          "set(span.trace_state, \"\") where ${local.from_agents}",
        ]
      }], local.trim_scope_and_resource)
      metric_statements = concat([
        {
          context = "datapoint"
          statements = [
            "keep_keys(datapoint.attributes, [${local.quoted_attributes}]) where ${local.from_agents}",
          ]
        },
        {
          context    = "metric"
          statements = ["set(metric.description, \"\") where ${local.from_agents}"]
        },
      ], local.trim_scope_and_resource)
      log_statements = concat([{
        context = "log"
        statements = [
          "set(log.body, log.attributes[\"event\"]) where ${local.from_agents}",
          "keep_keys(log.attributes, [\"event\"]) where ${local.from_agents}",
        ]
      }], local.trim_scope_and_resource)
    }
  }

  processor_names = [
    "transform/session_source_in",
    "k8sattributes/session_source",
    "transform/session_source_out",
    "filter/session_allowlist",
    "transform/session_allowlist",
  ]
}
