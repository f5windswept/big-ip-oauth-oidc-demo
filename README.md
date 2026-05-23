# BIG-IP Zert Trust/APM OAuth with OIDC Demo

This repo deploys:
* a standalone F5 BIG-IP VE in Azure
* publishes two HTTPS VIPs
* automates DNS in Cloudflare
* uses `kojot-acme` to acquire and renew Let's Encrypt certificates
* configures OAuth and OIDC parameters to log into a webtop via Google

## Layout

- `terraform/azure-bigip/` - Azure infrastructure, BIG-IP onboarding, Cloudflare A records, kojot-acme bootstrap
- `acme/kojot-acme/` - vendored upstream kojot-acme repo used for certificate automation on BIG-IP
- `scripts/` - local helper scripts, including Cloudflare DNS record management and a Cloudflare DNS API hook for kojot-acme

Each deployment creates:

- listen on `443`
- serve static HTML from `iRules`
- Let's Encrypt certificates
- renew through scheduled `kojot-acme` jobs on BIG-IP

## Required inputs

Set these environment variables before running Terraform:

- `CF_API_TOKEN` - Cloudflare API token with permission to read the account and edit DNS records in your zone
- `CF_ACCOUNT_ID` - Cloudflare account id used to look up the zone automatically

Set these Terraform variables in `terraform/azure-bigip/terraform.tfvars` or via environment variables:

- `zone_name` - your DNS zone, for example `example.com`
- `acme_contact_email` - contact email for ACME account registration
- `bigip_license_key` - BIG-IP evaluation or BYOL registration key

The VIP FQDNs are built from:

- `vip1_hostname` + `zone_name`
- `vip2_hostname` + `zone_name`

## Quick CLI Helpers

Deploy
```
terraform -chdir="terraform/azure-bigip" init
terraform -chdir="terraform/azure-bigip" plan
terraform -chdir="terraform/azure-bigip" apply -input=false -auto-approve

```

Get the big-ip username and password
- `terraform -chdir=terraform/azure-bigip output -raw bigip_admin_username` - prints the BIG-IP username
- `terraform -chdir=terraform/azure-bigip output -raw bigip_admin_password` - prints the BIG-IP password

import the marketplace image
```
terraform -chdir="terraform/azure-bigip" import azurerm_marketplace_agreement.bigip "/subscriptions/4bd08e66-f1da-40f0-9de0-237567f7e61b/providers/Microsoft.MarketplaceOrdering/agreements/f5-networks/offers/f5-big-ip-byol/plans/f5-big-all-2slot-byol"
```

