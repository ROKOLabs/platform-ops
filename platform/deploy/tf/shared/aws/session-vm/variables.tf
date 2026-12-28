variable "cluster_name" { type = string }
variable "region" { type = string }

variable "vpc_id" {
  description = "The cluster's VPC."
  type        = string
}

variable "subnet_ids" {
  description = "The cluster's subnets, where the nodes start."
  type        = list(string)
}

variable "cluster_security_group_id" {
  description = "The group EKS puts on the control plane and on Auto Mode's nodes."
  type        = string
}

variable "network_policy_config_map" {
  description = "The id of the ConfigMap that turns NetworkPolicy on. The vpc-cni add-on is created after it."
  type        = string
}

variable "idle_timeout" {
  description = "How long an empty node stays up, as a Karpenter duration."
  type        = string
}

variable "node_cpu_limit" {
  description = "The most vCPUs the nodes may have together. Null sets no limit."
  type        = number
}

data "aws_caller_identity" "current" {}
