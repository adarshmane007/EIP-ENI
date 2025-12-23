variable "instance_id" {
  description = "The EC2 instance ID to attach Elastic IPs to"
  type        = string
}

variable "eni_count_to_create" {
  description = "Number of NEW ENIs to create (after filling existing ENIs to max capacity)"
  type        = number
  default     = 0
  
  validation {
    condition     = var.eni_count_to_create >= 0
    error_message = "ENI count to create must be 0 or greater."
  }
}

variable "aws_region" {
  description = "AWS region where resources will be created"
  type        = string
  default     = "ap-south-1"
}

