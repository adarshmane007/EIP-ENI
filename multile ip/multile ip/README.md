# Production-Ready Terraform: Multiple Elastic IPs on EC2 Instance

This Terraform configuration automatically manages Elastic IPs (EIPs) and Elastic Network Interfaces (ENIs) for EC2 instances. It intelligently fills existing ENIs to maximum capacity before creating new ones, ensuring optimal resource utilization.

## Features

- **Automatic ENI Discovery**: Discovers all existing ENIs and EIPs from AWS console
- **Smart Capacity Management**: Fills existing ENIs to max capacity before creating new ones
- **Automatic Routing Configuration**: Sets up policy-based routing for all secondary IPs on all ENIs
- **Connectivity Verification**: Provides commands to verify all IPs are working correctly
- **Instance Type Awareness**: Automatically determines ENI capacity limits based on instance type
- **Production Ready**: Robust error handling and dependency management

## How It Works

1. **Discovery**: Reads all existing ENIs and EIPs from AWS
2. **Fill Existing ENIs**: Calculates and fills all existing ENIs to their maximum capacity
3. **Create New ENIs**: Creates the specified number of new ENIs
4. **Fill New ENIs**: Fills each new ENI to maximum capacity
5. **Routing Setup**: Automatically configures routing for all secondary IPs
6. **Verification**: Provides connectivity check commands

## Prerequisites

- Terraform installed (>= 1.0)
- AWS CLI configured with appropriate credentials
- EC2 instance must exist in your AWS account
- PowerShell (for Windows) or Bash (for Linux/Mac) for local-exec provisioners

## Usage

### Configuration

Edit `terraform.tfvars`:

```hcl
instance_id        = "i-0a2d10c2bda6a8958"  # Your EC2 instance ID
eni_count_to_create = 1                      # Number of NEW ENIs to create
aws_region         = "ap-south-1"            # Your AWS region
```

### Example Scenario

**Current State:**
- ENI-0 (device_index 0): Has 3 IPs, max capacity = 6 → needs 3 more EIPs
- ENI-1 (device_index 1): Has 1 IP, max capacity = 6 → needs 5 more EIPs

**Input:** `eni_count_to_create = 1`

**Action:**
1. Fill ENI-0: Add 3 EIPs (total 6)
2. Fill ENI-1: Add 5 EIPs (total 6)
3. Create ENI-2: Create new ENI
4. Fill ENI-2: Add 6 EIPs (max capacity)

**Total EIPs Created:** 3 + 5 + 6 = 14 EIPs

### Apply Configuration

```bash
terraform init
terraform plan    # Review the plan
terraform apply   # Apply changes
```

## Variables

- `instance_id` (required): The EC2 instance ID to attach Elastic IPs to
- `eni_count_to_create` (optional, default: 0): Number of NEW ENIs to create after filling existing ones
- `aws_region` (optional, default: ap-south-1): AWS region where resources will be created

**Note:** The number of EIPs is automatically calculated based on:
- EIPs needed to fill existing ENIs to max capacity
- EIPs needed to fill new ENIs to max capacity

## Outputs

### Resource Information
- `instance_id`: The ID of the EC2 instance
- `instance_type`: The instance type (determines max IPs per ENI)
- `max_private_ips_per_eni`: Maximum private IPs per ENI based on instance type
- `existing_eni_ids`: List of existing ENI IDs
- `existing_eni_details`: Detailed information about existing ENIs
- `existing_eips`: List of existing EIPs already attached
- `new_elastic_ip_addresses`: List of newly created Elastic IP addresses
- `new_network_interface_ids`: List of newly created ENI IDs

### EIP Calculation Summary
- `eip_calculation_summary`: Shows how many EIPs are needed for existing vs new ENIs
- `eni_eip_distribution`: Distribution of EIPs across ENIs

### Routing Configuration
- `routing_config_script`: Bash script to configure routing for all secondary IPs
- `routing_service_script`: Systemd service file for persistent routing
- `routing_setup_instructions`: Step-by-step instructions to apply routing

### Connectivity Verification
- `connectivity_check_command`: Command to test connectivity of all IPs
- `all_private_ips`: List of all private IPs that should have EIPs
- `all_public_ips`: Mapping of private IPs to public IPs

## Post-Apply Steps

### 1. Configure Routing (Required)

After `terraform apply`, you need to configure routing on the instance:

**Option A: Using Systemd Service (Recommended - Persistent)**

```bash
# Copy routing script to instance
terraform output -raw routing_config_script > /tmp/setup-eni-routing.sh
chmod +x /tmp/setup-eni-routing.sh

# Copy to instance and setup systemd service
scp /tmp/setup-eni-routing.sh user@instance:/tmp/
ssh user@instance "sudo mv /tmp/setup-eni-routing.sh /usr/local/bin/"

# Setup systemd service
terraform output -raw routing_service_script | ssh user@instance "sudo tee /etc/systemd/system/eni-routing.service"
ssh user@instance "sudo systemctl daemon-reload && sudo systemctl enable eni-routing.service && sudo systemctl start eni-routing.service"
```

**Option B: Manual Execution**

```bash
# On the EC2 instance
terraform output -raw routing_config_script > /tmp/setup-eni-routing.sh
chmod +x /tmp/setup-eni-routing.sh
sudo bash /tmp/setup-eni-routing.sh
```

### 2. Verify Connectivity

```bash
# Get connectivity check command
terraform output -raw connectivity_check_command

# Or manually test each IP
for ip in $(terraform output -json all_private_ips | jq -r '.[]'); do
  echo -n "$ip → "
  curl --interface $ip --max-time 5 ifconfig.me 2>/dev/null && echo " ✓" || echo " ✗ Failed"
done
```

## Instance Type Limits

The script automatically determines ENI capacity based on instance type:
- **t2.*, t3.*, t4g.*** instances: 6 private IPs per ENI
- **Other instance types**: 10 private IPs per ENI (conservative default)

## Important Notes

1. **Routing is Required**: Secondary IPs require policy-based routing configuration. The script provides automation for this.
2. **Automatic Calculation**: EIP count is automatically calculated - you only specify how many NEW ENIs to create
3. **Existing Resources**: All existing ENIs and EIPs are discovered and preserved
4. **Dependencies**: Secondary IPs are assigned before EIP association to ensure proper configuration
5. **Windows Compatibility**: Uses PowerShell for local-exec provisioners on Windows

## AWS Permissions Required

Your AWS credentials need permissions to:
- `ec2:DescribeInstances`
- `ec2:DescribeNetworkInterfaces`
- `ec2:DescribeAddresses`
- `ec2:AllocateAddress`
- `ec2:AssociateAddress`
- `ec2:CreateNetworkInterface`
- `ec2:AttachNetworkInterface`
- `ec2:AssignPrivateIpAddresses`

## Destroying Resources

To remove all created resources:

```bash
terraform destroy
```

**Warning**: This will:
- Disassociate and release all Elastic IPs created by Terraform
- Delete all ENIs created by Terraform
- **NOT** affect existing ENIs and EIPs created outside Terraform
- **NOT** remove routing configuration (you may need to clean this up manually)

## Troubleshooting

### Routing Issues

If IPs are not working after apply:
1. Ensure routing script has been executed on the instance
2. Check that systemd service is running: `sudo systemctl status eni-routing`
3. Verify routing rules: `ip rule show`
4. Check interface configuration: `ip addr show`

### Connectivity Issues

If `curl` fails for specific IPs:
1. Verify EIP association: `aws ec2 describe-addresses`
2. Check private IP assignment: `ip addr show`
3. Test gateway connectivity: `ping -I <private_ip> <gateway>`
4. Review routing table: `ip route show table <table_id>`

## File Structure

```
.
├── main.tf              # Main Terraform configuration
├── variables.tf         # Variable definitions
├── outputs.tf           # Output definitions
├── terraform.tfvars     # Variable values (edit this)
└── README.md           # This file
```
