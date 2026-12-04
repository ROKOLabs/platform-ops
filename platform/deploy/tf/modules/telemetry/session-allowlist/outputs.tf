output "processors" {
  description = "Collector processors of the allowlist, as `{ name = config }`. Merge them into the gateway's `processors`."
  value       = local.processors
}

output "processor_names" {
  description = "The allowlist's processors in pipeline order. Put them right after `memory_limiter` in every pipeline that receives OTLP, before `k8sattributes`."
  value       = local.processor_names
}
