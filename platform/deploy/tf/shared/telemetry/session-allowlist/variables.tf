variable "agents_namespace" {
  description = "Namespace the agent session pods run in. Records whose connection comes from a pod in it pass through the allowlist."
  type        = string
  default     = "agents"
}
