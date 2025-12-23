
terraform {
  required_version = ">= 1.0"
  
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    null = {
      source  = "hashicorp/null"
      version = "~> 3.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.9"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# ============================================================================
# STEP 1: DISCOVER THE INSTANCE
# ============================================================================
data "aws_instance" "target" {
  instance_id = var.instance_id
}

# ============================================================================
# STEP 2: DISCOVER ALL ENIs ATTACHED TO THE INSTANCE
# ============================================================================
data "aws_network_interfaces" "instance_enis" {
  filter {
    name   = "attachment.instance-id"
    values = [var.instance_id]
  }
}

# Get detailed information about each ENI
data "aws_network_interface" "all_enis" {
  count = length(data.aws_network_interfaces.instance_enis.ids)
  id    = data.aws_network_interfaces.instance_enis.ids[count.index]
}

# Query all EIPs associated with each ENI
data "aws_eips" "eni_eips" {
  count = length(data.aws_network_interfaces.instance_enis.ids)
  filter {
    name   = "network-interface-id"
    values = [data.aws_network_interfaces.instance_enis.ids[count.index]]
  }
}

# Get detailed information for each EIP to access private IP addresses
data "aws_eip" "eip_details" {
  count    = length(flatten([for eips in data.aws_eips.eni_eips : eips.allocation_ids]))
  id       = flatten([for eips in data.aws_eips.eni_eips : eips.allocation_ids])[count.index]
}

# ============================================================================
# STEP 3: CALCULATE CAPACITY AND EIP REQUIREMENTS
# ============================================================================
locals {
  # Get instance type to determine ENI limits
  instance_type = data.aws_instance.target.instance_type
  
  # Determine max private IPs per ENI based on instance type
  max_private_ips_per_eni = startswith(local.instance_type, "t4g.") ? 6 : (
    startswith(local.instance_type, "t3.") ? 6 : (
      startswith(local.instance_type, "t2.") ? 6 : 10
    )
  )
  
  # Build a map of EIP details by allocation ID
  eip_details_map = {
    for eip in data.aws_eip.eip_details : eip.id => {
      allocation_id        = eip.id
      public_ip            = eip.public_ip
      private_ip           = eip.private_ip
      network_interface_id = eip.network_interface_id
    }
  }
  
  # Build comprehensive ENI information
  eni_info = {
    for idx, eni in data.aws_network_interface.all_enis : eni.id => {
      eni_id            = eni.id
      device_index      = length(eni.attachment) > 0 ? eni.attachment[0].device_index : null
      mac_address       = eni.mac_address
      private_ips       = eni.private_ips
      private_ip_count  = length(eni.private_ips)
      available_capacity = max(0, local.max_private_ips_per_eni - length(eni.private_ips))
      subnet_id         = eni.subnet_id
      security_groups   = eni.security_groups
      associated_eips = [
        for eip_alloc_id in data.aws_eips.eni_eips[idx].allocation_ids : {
          allocation_id = eip_alloc_id
          public_ip     = local.eip_details_map[eip_alloc_id].public_ip
          private_ip    = local.eip_details_map[eip_alloc_id].private_ip
        }
      ]
    }
  }
  
  # Calculate EIPs needed to fill existing ENIs to max capacity
  eips_needed_for_existing_enis = sum([
    for eni_data in local.eni_info : eni_data.available_capacity
  ])
  
  # Calculate EIPs needed for new ENIs (each new ENI will be filled to max capacity)
  eips_needed_for_new_enis = var.eni_count_to_create * local.max_private_ips_per_eni
  
  # Total EIPs to create
  total_eips_to_create = local.eips_needed_for_existing_enis + local.eips_needed_for_new_enis
  
  # Find primary ENI (device_index = 0) for reference
  primary_eni_id = try([
    for eni_id, eni_data in local.eni_info : eni_id
    if eni_data.device_index == 0
  ][0], keys(local.eni_info)[0])
  
  primary_eni = local.eni_info[local.primary_eni_id]
  
  # Build existing EIPs list for outputs
  existing_eips = flatten([
    for eni_id, eni_data in local.eni_info : [
      for eip in eni_data.associated_eips : {
        eni_id            = eni_id
        private_ip        = eip.private_ip != "" ? eip.private_ip : (length(eni_data.private_ips) > 0 ? eni_data.private_ips[0] : null)
        eip_allocation_id = eip.allocation_id
        eip_public_ip     = eip.public_ip
        device_index      = eni_data.device_index
      }
    ]
  ])
  
  # Build capacity map for outputs
  eni_capacity_map = {
    for eni_id, eni_data in local.eni_info : eni_id => eni_data.available_capacity
  }
}

# ============================================================================
# STEP 4: CREATE ALL REQUIRED EIPs
# ============================================================================
resource "aws_eip" "new_elastic_ips" {
  count  = local.total_eips_to_create
  domain = "vpc"
  
  tags = {
    Name = "EIP-${count.index + 1}-for-${var.instance_id}"
  }
  
  lifecycle {
    create_before_destroy = false
  }
}

# ============================================================================
# STEP 5: BUILD EIP-TO-ENI ASSIGNMENT PLAN
# ============================================================================
locals {
  # Sort existing ENIs by device_index for consistent assignment
  sorted_existing_eni_list = sort([
    for eni_id, eni_data in local.eni_info : eni_id
  ])
  
  # Step 1: Assign EIPs to fill existing ENIs to max capacity
  # Fill each ENI sequentially to its max capacity
  existing_eni_assignments = flatten([
    for eni_idx, eni_id in local.sorted_existing_eni_list : [
      for slot_idx in range(local.eni_info[eni_id].available_capacity) : {
        eni_id           = eni_id
        slot_index       = slot_idx
        is_existing_eni  = true
      }
    ]
  ])
  
  # Step 2: Assign EIPs for new ENIs (each new ENI gets max capacity)
  new_eni_assignments = flatten([
    for new_eni_idx in range(var.eni_count_to_create) : [
      for slot_idx in range(local.max_private_ips_per_eni) : {
        eni_id           = aws_network_interface.new_enis[new_eni_idx].id
        slot_index       = slot_idx
        is_existing_eni  = false
        new_eni_index    = new_eni_idx
      }
    ]
  ])
  
  # Combine all assignments
  all_eip_assignments = concat(
    local.existing_eni_assignments,
    local.new_eni_assignments
  )
}

# ============================================================================
# STEP 6: CREATE NEW ENIs
# ============================================================================
resource "aws_network_interface" "new_enis" {
  count = var.eni_count_to_create
  
  subnet_id       = local.primary_eni.subnet_id
  security_groups = local.primary_eni.security_groups
  
  attachment {
    instance     = var.instance_id
    device_index = count.index + length(data.aws_network_interfaces.instance_enis.ids)
  }
  
  tags = {
    Name = "ENI-${count.index + length(data.aws_network_interfaces.instance_enis.ids)}-for-${var.instance_id}"
  }
}

# ============================================================================
# STEP 7: ASSIGN SECONDARY PRIVATE IPs TO ENIs
# ============================================================================
locals {
  # Group assignments by ENI to calculate secondary IPs needed
  # Separate existing ENIs (known) from new ENIs (unknown until apply)
  existing_eni_ids = keys(local.eni_info)
  new_eni_ids = [for i in range(var.eni_count_to_create) : aws_network_interface.new_enis[i].id]
  
  # Calculate requirements for existing ENIs (known at plan time)
  # Use only existing_eni_assignments to avoid dependency on unknown new ENI values
  existing_eni_secondary_ip_requirements = {
    for eni_id in local.existing_eni_ids : eni_id => {
      eips_assigned = length([for a in local.existing_eni_assignments : a if a.eni_id == eni_id])
      current_ip_count = length(local.eni_info[eni_id].private_ips)
      # Add secondary IPs to fill to max capacity if we're assigning EIPs
      ips_to_add = length([for a in local.existing_eni_assignments : a if a.eni_id == eni_id]) > 0 ? max(0, local.max_private_ips_per_eni - length(local.eni_info[eni_id].private_ips)) : 0
    }
  }
  
  # For new ENIs, we'll handle them separately after they're created
  # This avoids the for_each dependency issue
}

# Assign secondary private IPs to existing ENIs via AWS CLI
resource "null_resource" "assign_secondary_ips_existing" {
  for_each = {
    for eni_id, req in local.existing_eni_secondary_ip_requirements : eni_id => req
    if req.ips_to_add > 0
  }
  
  triggers = {
    eni_id      = each.key
    ips_to_add  = each.value.ips_to_add
    instance_id = var.instance_id
    region      = var.aws_region
  }
  
  provisioner "local-exec" {
    interpreter = ["PowerShell", "-Command"]
    command     = "$ErrorActionPreference = 'Stop'; aws ec2 assign-private-ip-addresses --network-interface-id ${each.key} --secondary-private-ip-address-count ${each.value.ips_to_add} --region ${var.aws_region}; if ($LASTEXITCODE -ne 0) { Write-Error 'Failed to assign secondary IPs' }"
  }
}

# Assign secondary private IPs to new ENIs via AWS CLI
# New ENIs need max_capacity - 1 secondary IPs (1 is primary)
resource "null_resource" "assign_secondary_ips_new" {
  count = var.eni_count_to_create
  
  triggers = {
    eni_id      = aws_network_interface.new_enis[count.index].id
    ips_to_add  = local.max_private_ips_per_eni - 1
    instance_id = var.instance_id
    region      = var.aws_region
  }
  
  provisioner "local-exec" {
    interpreter = ["PowerShell", "-Command"]
    command     = "$ErrorActionPreference = 'Stop'; aws ec2 assign-private-ip-addresses --network-interface-id ${aws_network_interface.new_enis[count.index].id} --secondary-private-ip-address-count ${local.max_private_ips_per_eni - 1} --region ${var.aws_region}; if ($LASTEXITCODE -ne 0) { Write-Error 'Failed to assign secondary IPs' }"
  }
  
  depends_on = [
    aws_network_interface.new_enis
  ]
}

# Wait for secondary IPs to be fully available before proceeding
resource "time_sleep" "wait_for_secondary_ips" {
  depends_on = [
    null_resource.assign_secondary_ips_existing,
    null_resource.assign_secondary_ips_new
  ]
  
  create_duration = "15s"
}

# ============================================================================
# STEP 8: GET UPDATED ENI INFORMATION AFTER SECONDARY IP ASSIGNMENT
# ============================================================================
# Query ENIs again after secondary IPs are assigned to get all available private IPs
data "aws_network_interface" "updated_existing_enis" {
  for_each = toset(local.existing_eni_ids)
  id       = each.value
  
  depends_on = [
    null_resource.assign_secondary_ips_existing,
    time_sleep.wait_for_secondary_ips
  ]
}

data "aws_network_interface" "updated_new_enis" {
  count = var.eni_count_to_create
  id    = aws_network_interface.new_enis[count.index].id
  
  depends_on = [
    null_resource.assign_secondary_ips_new,
    time_sleep.wait_for_secondary_ips
  ]
}

# ============================================================================
# STEP 9: ASSOCIATE EIPs WITH ENIs USING EXPLICIT PRIVATE IPs
# ============================================================================
locals {
  # Build map of all available private IPs per ENI after secondary IP assignment
  updated_eni_ips = merge(
    {
      for eni_id, eni_data in data.aws_network_interface.updated_existing_enis : eni_id => [
        for ip in eni_data.private_ips : ip
      ]
    },
    {
      for idx, eni_data in data.aws_network_interface.updated_new_enis : eni_data.id => [
        for ip in eni_data.private_ips : ip
      ]
    }
  )
  
  # Map each EIP assignment to a specific private IP from the updated ENI data
  eip_private_ip_assignments = {
    for idx, assignment in local.all_eip_assignments : idx => {
      eni_id    = assignment.eni_id
      private_ip = try(local.updated_eni_ips[assignment.eni_id][assignment.slot_index], null)
    }
  }
}

resource "aws_eip_association" "eip_associations" {
  count = local.total_eips_to_create
  
  network_interface_id = local.all_eip_assignments[count.index].eni_id
  allocation_id        = aws_eip.new_elastic_ips[count.index].id
  
  # Use explicit private IP address - critical for reliable association
  private_ip_address = local.eip_private_ip_assignments[count.index].private_ip
  
  depends_on = [
    time_sleep.wait_for_secondary_ips,
    data.aws_network_interface.updated_existing_enis,
    data.aws_network_interface.updated_new_enis
  ]
  
  lifecycle {
    create_before_destroy = true
  }
}

# ============================================================================
# STEP 10: AUTOMATE ROUTING CONFIGURATION FOR ALL ENIs
# ============================================================================
# Generate routing script that configures policy-based routing for ALL ENIs
# This script will be applied via user-data or SSM

locals {
  # Build routing script for all ENIs dynamically
  # This script discovers all ENIs at runtime and configures routing for each
  routing_config_script = <<-EOF
#!/bin/bash
set -e

# Function to setup routing for an ENI interface
setup_routing_for_eni() {
    local MAC_ADDRESS=$$1
    local TABLE_ID=$$2
    
    # Find interface by MAC address
    local INTERFACE=$$(ip -o link show | grep -i "$$MAC_ADDRESS" | awk -F': ' '{print $$2}' | head -1)
    
    if [ -z "$$INTERFACE" ]; then
        echo "Warning: Interface with MAC $$MAC_ADDRESS not found, skipping"
        return
    fi
    
    echo "Configuring routing for interface: $$INTERFACE (MAC: $$MAC_ADDRESS)"
    
    # Create custom routing table entry if it doesn't exist
    if ! grep -q "^$$TABLE_ID" /etc/iproute2/rt_tables 2>/dev/null; then
        echo "$$TABLE_ID eni_$${TABLE_ID}_table" | sudo tee -a /etc/iproute2/rt_tables
    fi
    
    # Get gateway from existing routes
    local GATEWAY=$$(ip route | grep default | grep "$$INTERFACE" | awk '{print $$3}' | head -1)
    
    if [ -z "$$GATEWAY" ]; then
        echo "ERROR: Could not find gateway for $$INTERFACE"
        return 1
    fi
    
    echo "Using gateway: $$GATEWAY for $$INTERFACE"
    
    # Add routes to custom table if they don't exist
    if ! ip route show table $$TABLE_ID 2>/dev/null | grep -q "default via $$GATEWAY"; then
        sudo ip route add default via "$$GATEWAY" dev "$$INTERFACE" table $$TABLE_ID 2>/dev/null || true
        sudo ip route add 10.0.0.0/24 dev "$$INTERFACE" table $$TABLE_ID 2>/dev/null || true
        echo "Added routes to table $$TABLE_ID for $$INTERFACE"
    fi
    
    # Function to setup routing rule for a secondary IP
    setup_routing_for_ip() {
        local IP=$$1
        if [ -z "$$IP" ]; then
            return
        fi
        
        # Check if IP exists on interface
        if ! ip addr show "$$INTERFACE" | grep -q "$$IP"; then
            echo "IP $$IP not found on $$INTERFACE, skipping"
            return
        fi
        
        # Skip primary IP (it already has routes)
        local PRIMARY_IP=$$(ip addr show "$$INTERFACE" | grep "inet " | grep -v secondary | awk '{print $$2}' | cut -d/ -f1)
        if [ "$$IP" = "$$PRIMARY_IP" ]; then
            echo "Skipping primary IP: $$IP"
            return
        fi
        
        # Add routing rule for this IP if it doesn't exist
        if ! ip rule show | grep -q "from $$IP"; then
            sudo ip rule add from "$$IP" table $$TABLE_ID 2>/dev/null && echo "Added routing rule for $$IP" || echo "Rule for $$IP may already exist"
        else
            echo "Routing rule for $$IP already exists"
        fi
    }
    
    # Get all secondary IPs on the interface
    local SECONDARY_IPS=$$(ip addr show "$$INTERFACE" | grep "inet " | grep secondary | awk '{print $$2}' | cut -d/ -f1)
    
    if [ -n "$$SECONDARY_IPS" ]; then
        echo "Found secondary IPs on $$INTERFACE: $$SECONDARY_IPS"
        for IP in $$SECONDARY_IPS; do
            setup_routing_for_ip "$$IP"
        done
    else
        echo "No secondary IPs found on $$INTERFACE"
    fi
    
    echo "Routing configuration completed for $$INTERFACE"
}

# Setup routing for known existing ENIs
TABLE_ID=100
${join("\n", [
  for idx, eni_data in local.eni_info : "setup_routing_for_eni \"${eni_data.mac_address}\" $$((100 + idx))"
])}

# Discover and setup routing for any additional ENIs (newly created ones)
# Get all network interfaces and their MAC addresses
ALL_INTERFACES=$$(ip -o link show | grep -v lo | awk -F': ' '{print $$2}')
TABLE_ID=$$((100 + ${length(local.eni_info)}))
for INTERFACE in $$ALL_INTERFACES; do
    MAC=$$(ip -o link show "$$INTERFACE" | awk '{print $$17}')
    # Check if we already processed this MAC
    if ! echo "${join(" ", [for eni_data in local.eni_info : eni_data.mac_address])}" | grep -q "$$MAC"; then
        echo "Found new interface: $$INTERFACE (MAC: $$MAC)"
        setup_routing_for_eni "$$MAC" $$TABLE_ID
        TABLE_ID=$$((TABLE_ID + 1))
    fi
done

echo "All routing configurations completed"
EOF

  # Create systemd service for persistent routing
  routing_service_script = <<-EOF
[Unit]
Description=Configure routing for secondary IPs on all ENIs
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/setup-eni-routing.sh
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
}

# ============================================================================
# STEP 11: CONNECTIVITY VERIFICATION DATA
# ============================================================================
locals {
  # Collect all private IPs that should have EIPs (for connectivity check)
  all_private_ips_with_eips = concat(
    [for eip in local.existing_eips : eip.private_ip],
    [for assoc in aws_eip_association.eip_associations : try(assoc.private_ip_address, "pending")]
  )
  
  # Generate connectivity check command
  connectivity_check_command = <<-EOT
# Test connectivity for all IPs
for ip in $$(terraform output -json all_private_ips | jq -r '.[]'); do
  echo -n "$$ip → "
  curl --interface $$ip --max-time 5 ifconfig.me 2>/dev/null && echo " ✓" || echo " ✗ Failed"
done
EOT
}
