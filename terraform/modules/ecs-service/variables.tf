variable "name" { type = string }
variable "cluster_id" { type = string }
variable "cluster_name" { type = string }
variable "region" { type = string }
variable "capacity_provider_name" { type = string }

variable "image" {
  type        = string
  description = "Full image URI including tag."
}

variable "cpu" {
  type        = number
  default     = 256
  description = "Task-level CPU units (soft on EC2)."
}
variable "memory" {
  type        = number
  description = "Hard memory limit (MiB)."
}
variable "memory_reservation" {
  type        = number
  description = "Soft memory reservation (MiB) used for bin-packing."
}

variable "port_mappings" {
  type        = list(number)
  default     = []
  description = "Container ports to expose (host port is dynamic in bridge mode)."
}

variable "load_balancers" {
  type = list(object({
    target_group_arn = string
    container_port   = number
  }))
  default     = []
  description = "Target groups to attach to this service."
}

variable "environment" {
  type    = map(string)
  default = {}
}
variable "secrets" {
  type        = map(string)
  default     = {}
  description = "Map of env var name => SSM parameter ARN."
}

variable "command" {
  type    = list(string)
  default = null
}
variable "entry_point" {
  type    = list(string)
  default = null
}

variable "task_role_arn" { type = string }
variable "execution_role_arn" { type = string }
variable "log_group" { type = string }

variable "desired_count" {
  type    = number
  default = 1
}
variable "min_capacity" {
  type    = number
  default = 1
}
variable "max_capacity" {
  type    = number
  default = 2
}

variable "cpu_target" {
  type    = number
  default = 60
}
variable "memory_target" {
  type    = number
  default = 75
}

variable "health_check_grace_period" {
  type    = number
  default = 90
}

variable "container_health_check" {
  type        = list(string)
  default     = null
  description = "Optional container-level healthcheck command."
}

variable "deployment_min_healthy_percent" {
  type    = number
  default = 100
}
variable "deployment_max_percent" {
  type    = number
  default = 200
}

variable "tags" {
  type    = map(string)
  default = {}
}
