# Prism Central connection (one endpoint for all 3 clusters)
nutanix_endpoint = "prism-central.bep.gov"   # or IP

# Pick ONE cluster per environment — just use its name as it appears in Prism Central
cluster_name       = "CLUSTER-DEV"            # e.g. the name shown in Prism Central UI
subnet_name        = "VLAN-DEV-100"
windows_image_name = "WIN2022-TEMPLATE"
linux_image_name   = "RHEL9-TEMPLATE"
ssh_public_key     = "ssh-rsa AAAA..."
environments/prod/terraform.tfvars
hcl
nutanix_endpoint   = "prism-central.bep.gov"  # same PC, different cluster
cluster_name       = "CLUSTER-PROD"
subnet_name        = "VLAN-PROD-200"
windows_image_name = "WIN2022-TEMPLATE"
linux_image_name   = "RHEL9-TEMPLATE"
ssh_public_key     = "ssh-rsa AAAA..."
The data "nutanix_cluster" block in the module does the UUID lookup automatically from the name — you never need to hard-code UUIDs:
hcl
data "nutanix_cluster" "cluster" {
  name = var.cluster_name   # Terraform calls PC API and gets the UUID for you
}
If you want to deploy across multiple clusters in one run (e.g. spread VMs across all 3), you use multiple module calls:
hcl
# environments/dev/main.tf — multi-cluster example
module "linux_vms_cluster1" {
  source       = "../../modules/vm_linux"
  vm_name      = "linux-dev-c1"
  cluster_name = "CLUSTER-A"
  subnet_name  = "VLAN-100"
  # ...
}

module "linux_vms_cluster2" {
  source       = "../../modules/vm_linux"
  vm_name      = "linux-dev-c2"
  cluster_name = "CLUSTER-B"
  subnet_name  = "VLAN-200"
  # ...
}
2. How to list all 3 clusters and their UUIDs (verification)
Run this once to see all clusters visible from your Prism Central — useful for confirming exact names before putting them in tfvars:
hcl
# tools/list_clusters/main.tf  — throwaway file, run locally, never commit
terraform {
  required_providers {
    nutanix = { source = "nutanix/nutanix" version = "~> 1.9" }
  }
}

provider "nutanix" {
  username = "admin"
  password = "YOUR_PASSWORD"
  endpoint = "prism-central.bep.gov"
  port     = 9440
  insecure = true
}

data "nutanix_clusters" "all" {}

output "all_clusters" {
  value = [
    for c in data.nutanix_clusters.all.entities : {
      name = c.name
      uuid = c.metadata.uuid
    }
  ]
}
bash
cd tools/list_clusters
terraform init
terraform apply   # outputs name + UUID of all 3 clusters
terraform destroy # clean up, nothing was created
3. How to create your SSH public key
Run this on your local machine or WSL (one time):
bash
# Generate the key pair — press Enter to accept default path, set a passphrase or leave blank
ssh-keygen -t rsa -b 4096 -C "remy.mbouyom@bep.gov" -f ~/.ssh/nutanix_terraform

# This creates two files:
#   ~/.ssh/nutanix_terraform      ← PRIVATE key — never share, never commit
#   ~/.ssh/nutanix_terraform.pub  ← PUBLIC key  — this goes into terraform.tfvars

# Show the public key to copy it:
cat ~/.ssh/nutanix_terraform.pub
Output looks like:
ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQ... remy.mbouyom@bep.gov
Copy that entire line into your terraform.tfvars:
hcl
ssh_public_key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQ... remy.mbouyom@bep.gov"
To SSH into a Linux VM after deployment:
bash
ssh -i ~/.ssh/nutanix_terraform svcansible@<VM_IP>
Store the private key path as a GitHub Secret too if you want the pipeline to later run remote commands:
Secret
Value
SSH_PRIVATE_KEY
contents of ~/.ssh/nutanix_terraform
4. How the VM IP retrieval actually works — explained
This line in outputs.tf is the key:
hcl
output "vm_ips" {
  value = [
    for vm in nutanix_virtual_machine.linux_vm :
    try(vm.nic_list_status[0].ip_endpoint_list[0].ip, "pending")
  ]
}
Here is what each piece means:
nutanix_virtual_machine.linux_vm
│
│  This is the resource block. Because count = 2,
│  Terraform creates a list: [linux_vm[0], linux_vm[1]]
│
for vm in ...
│
│  Loop over each VM object in that list
│
vm.nic_list_status
│
│  Nutanix returns TWO nic attributes:
│  • nic_list        = what YOU configured (input)
│  • nic_list_status = what NUTANIX reports back (runtime status)
│  Always use nic_list_status to get the actual assigned IP
│
[0]
│
│  First network card (index 0). If your VM has 2 NICs, use [1] for the second
│
.ip_endpoint_list[0].ip
│
│  A NIC can have multiple IPs (e.g. IPv4 + IPv6).
│  [0].ip gives the first one — normally the IPv4 address
│
try(..., "pending")
│
│  Nutanix assigns IPs via DHCP after the VM boots.
│  During terraform apply the VM may not have an IP yet.
│  try() catches that null/error and returns "pending" instead of crashing.
│  Re-run  terraform output  after a minute and it will show the real IP.
If your IPs still show "pending" after the VM is up
This happens when Nutanix guest tools (NGT) are not installed on the template. Add a depends_on or use a time_sleep workaround:
hcl
resource "time_sleep" "wait_for_ip" {
  depends_on      = [nutanix_virtual_machine.linux_vm]
  create_duration = "90s"
}

output "vm_ips" {
  depends_on = [time_sleep.wait_for_ip]
  value = [
    for vm in nutanix_virtual_machine.linux_vm :
    try(vm.nic_list_status[0].ip_endpoint_list[0].ip, "pending")
  ]
}
Add time to your providers:
hcl
terraform {
  required_providers {
    nutanix = { source = "nutanix/nutanix" version = "~> 1.9" }
    time    = { source = "hashicorp/time"   version = "~> 0.9" }
  }
}
Complete updated modules/vm_linux/outputs.tf
hcl
output "vm_names" {
  description = "Names of the created Linux VMs"
  value       = nutanix_virtual_machine.linux_vm[*].name
}

output "vm_uuids" {
  description = "Nutanix UUIDs of the Linux VMs"
  value       = nutanix_virtual_machine.linux_vm[*].id
}

output "vm_ips" {
  description = "IP addresses — shows 'pending' if DHCP not yet assigned"
  value = {
    for idx, vm in nutanix_virtual_machine.linux_vm :
    vm.name => try(
      vm.nic_list_status[0].ip_endpoint_list[0].ip,
      "pending — rerun: terraform output"
    )
  }
}

output "ssh_commands" {
  description = "Ready-to-use SSH commands for each Linux VM"
  value = {
    for idx, vm in nutanix_virtual_machine.linux_vm :
    vm.name => "ssh -i ~/.ssh/nutanix_terraform svcansible@${
      try(vm.nic_list_status[0].ip_endpoint_list[0].ip, "PENDING")
    }"
  }
}
This gives you a much friendlier output after terraform apply:
dev_linux_vms = {
  "linux-dev-01" = "10.10.100.45"
  "linux-dev-02" = "10.10.100.46"
}

ssh_commands = {
  "linux-dev-01" = "ssh -i ~/.ssh/nutanix_terraform svcansible@10.10.100.45"
  "linux-dev-02" = "ssh -i ~/.ssh/nutanix_terraform svcansible@10.10.100.46"
}
Quick summary
Question
Answer
Specify all 3 cluster UUIDs?
No — reference by name, data "nutanix_cluster" fetches UUID automatically
One tfvars per cluster?
git Yes — each environment picks one cluster by name
Multi-cluster in one run?
Use multiple module calls, each with a different cluster_name
SSH key command
ssh-keygen -t rsa -b 4096 -C "remy.mbouyom@bep.gov" -f ~/.ssh/nutanix_terraform
Why nic_list_status not nic_list?
status = Nutanix runtime report with actual IP; nic_list = your config input only
Why try(..., "pending")?
IP may not be assigned yet at apply time — try() prevents a crash

