output "instance_id" {
  description = "The ID of the EC2 instance"
  value       = data.aws_instance.target.id
}

output "instance_type" {
  description = "The instance type (determines max IPs per ENI)"
  value       = local.instance_type
}

output "max_private_ips_per_eni" {
  description = "Maximum private IPs per ENI based on instance type"
  value       = local.max_private_ips_per_eni
}

# Discovered existing resources
output "existing_eni_ids" {
  description = "List of existing ENI IDs attached to the instance"
  value       = data.aws_network_interfaces.instance_enis.ids
}

output "existing_eni_details" {
  description = "Details of existing ENIs including private IPs and capacity"
  value = {
    for eni_id, eni_data in local.eni_info : eni_id => {
      eni_id            = eni_id
      device_index      = eni_data.device_index
      mac_address       = eni_data.mac_address
      private_ips       = eni_data.private_ips
      private_ip_count  = eni_data.private_ip_count
      available_capacity = eni_data.available_capacity
      subnet_id         = eni_data.subnet_id
      security_groups   = eni_data.security_groups
      associated_eips   = eni_data.associated_eips
    }
  }
}

output "existing_eips" {
  description = "List of existing EIPs already attached to the instance's ENIs"
  value = [
    for eip in local.existing_eips : {
      allocation_id = eip.eip_allocation_id
      public_ip     = eip.eip_public_ip
      private_ip    = eip.private_ip
      eni_id        = eip.eni_id
      device_index  = eip.device_index
    }
  ]
}

output "eni_capacity" {
  description = "Available capacity (number of additional private IPs) per ENI"
  value       = local.eni_capacity_map
}

# EIP calculation summary
output "eip_calculation_summary" {
  description = "Summary of EIP calculations"
  value = {
    eips_needed_for_existing_enis = local.eips_needed_for_existing_enis
    eips_needed_for_new_enis      = local.eips_needed_for_new_enis
    total_eips_to_create          = local.total_eips_to_create
    eni_count_to_create           = var.eni_count_to_create
  }
}

# New resources created by Terraform
output "new_elastic_ip_addresses" {
  description = "List of newly created Elastic IP addresses"
  value       = aws_eip.new_elastic_ips[*].public_ip
}

output "new_elastic_ip_allocation_ids" {
  description = "List of newly created Elastic IP allocation IDs"
  value       = aws_eip.new_elastic_ips[*].id
}

output "new_network_interface_ids" {
  description = "List of newly created network interface IDs"
  value       = aws_network_interface.new_enis[*].id
}

output "all_network_interface_ids" {
  description = "List of all network interface IDs (existing + newly created)"
  value       = concat(data.aws_network_interfaces.instance_enis.ids, aws_network_interface.new_enis[*].id)
}

output "eni_eip_distribution" {
  description = "Distribution of EIPs across ENIs"
  value = {
    existing_enis_count = length(local.eni_info)
    new_enis_count      = var.eni_count_to_create
    eips_per_existing_eni = [
      for eni_id, eni_data in local.eni_info : {
        eni_id = eni_id
        eips_assigned = local.eni_info[eni_id].available_capacity
      }
    ]
    eips_per_new_eni = local.max_private_ips_per_eni
  }
}

# Routing configuration outputs
output "routing_config_script" {
  description = "Script to configure routing for all secondary IPs on all ENIs"
  value       = local.routing_config_script
}

output "routing_service_script" {
  description = "Systemd service file for persistent routing configuration"
  value       = local.routing_service_script
}

output "routing_setup_instructions" {
  description = "Instructions to apply routing configuration"
  value = <<-EOT
To configure routing for secondary IPs on all ENIs:

1. Copy the routing_config_script output to the instance:
   terraform output -raw routing_config_script > /tmp/setup-eni-routing.sh
   chmod +x /tmp/setup-eni-routing.sh

2. Copy the routing_service_script to make it persistent:
   terraform output -raw routing_service_script | sudo tee /etc/systemd/system/eni-routing.service
   sudo systemctl daemon-reload
   sudo systemctl enable eni-routing.service
   sudo systemctl start eni-routing.service

3. Or run manually:
   sudo bash /tmp/setup-eni-routing.sh

4. Verify all IPs work:
   terraform output -raw connectivity_check_command
EOT
}

# Connectivity verification outputs
output "connectivity_check_command" {
  description = "Command to check connectivity of all IPs"
  value       = local.connectivity_check_command
}

output "all_private_ips" {
  description = "List of all private IPs that should have EIPs associated"
  value       = local.all_private_ips_with_eips
}

output "all_public_ips" {
  description = "List of all public IPs mapped to private IPs"
  value = concat(
    [for eip in local.existing_eips : "${eip.private_ip} → ${eip.eip_public_ip}"],
    [for idx in range(local.total_eips_to_create) : "${try(aws_eip_association.eip_associations[idx].private_ip_address, "pending")} → ${aws_eip.new_elastic_ips[idx].public_ip}"]
  )
}
